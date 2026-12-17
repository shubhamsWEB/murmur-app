// Port of starling/audio/stt.py (Starling @ e369e3e, MIT; scripts/licenses/screen-agent-LICENSE.txt): pluggable
// speech-to-text. Specs: `openai:<model>`, `groq:<model>`, `gemini:<model>`, `whisper-local[:<model>]` (a Whisper server
// on this computer, loopback only), `openai-compatible:<model>`, `deepseek:asr`, the on-device models (`parakeet:v3`,
// `canary:180m-flash`, `whisper:small`, `whisper:turbo`: LocalSpeech.swift, run by Murmur's own engine) and
// `fake:<text>`. HTTP goes through the providers' `HTTPTransport` (tests and the app can give their own:
// `STAudioSTT.transport`, or an engine's `transport`).

import Foundation

/// `audio.stt.STT`: `name` and `async transcribe(pcm, rate) -> str`. `pcm` is 16-bit little-endian mono PCM.
public protocol STT: AnyObject, Sendable {
    var name: String { get }
    func transcribe(_ pcm: [UInt8], _ rate: Int) async throws -> String
    /// `getattr(stt, "key_missing", False)`: it would refuse every utterance for want of a key.
    var keyMissing: Bool { get }
}

extension STT {
    public var keyMissing: Bool { false }
}

/// An STT failure named as Python names its exception (`RuntimeError`, `ValueError`, `MissingSTTKey`, ...), for an
/// engine with no error type of its own; `STAudioVoice.sttFailureReason` reads its text and name.
public struct STTFailure: Error, STPyError, Equatable, CustomStringConvertible, Sendable {
    public var typeName: String
    public var message: String

    public init(_ typeName: String, _ message: String) {
        self.typeName = typeName
        self.message = message
    }

    /// `RuntimeError(message)`.
    public static func runtime(_ message: String) -> STTFailure { STTFailure("RuntimeError", message) }

    public var pyTypeName: String { typeName }
    public var pyMessage: String { message }
    public var description: String { message }
}

public enum STAudioSTT {
    /// `LOCAL_VENDOR`: the Whisper server on this computer (loopback only).
    public static let localVendor = "whisper-local"
    /// The keys of local_speech.py's `MODELS`: speech models the brain runs on this computer.
    public static let localModels = ["parakeet:v3", "canary:180m-flash", "whisper:small", "whisper:turbo"]

    /// local_speech.py's `is_local(spec)`: `spec in MODELS` (code points, exactly).
    public static func isLocal(_ spec: String) -> Bool {
        localModels.contains { STPy.eq($0, spec) }
    }

    /// `voice_stays_local(config)`: speech-to-text is the loopback Whisper server or a speech model run on this
    /// computer.
    public static func voiceStaysLocal(_ config: Config) -> Bool {
        STPy.eq(STConfig.splitSpec(config.stt).0, localVendor) || isLocal(config.stt)
    }
}

extension STAudioSTT {
    /// `LOCAL_RATE`: what Whisper models take; resampling here keeps the server simple.
    public static let localRate = 16000
    /// `LOCAL_DEFAULT_MODEL`: whisper.cpp ignores the name; faster-whisper servers want a real one.
    public static let localDefaultModel = "whisper-1"

    /// `LANGUAGES`, in order.
    public static let languages: [(String, String)] = [
        ("en", "English"), ("es", "Spanish"), ("fr", "French"), ("de", "German"), ("pt", "Portuguese"),
        ("ar", "Arabic"), ("hi", "Hindi"), ("zh", "Chinese"), ("ja", "Japanese"), ("ko", "Korean"), ("ru", "Russian"),
        ("it", "Italian"), ("nl", "Dutch"), ("pl", "Polish"), ("tr", "Turkish"), ("uk", "Ukrainian"),
    ]

    /// `normalize_language(code)`: "es", "ES", "pt-BR", "pt_BR" -> "es", "es", "pt", "pt"; "", "auto", "detect" -> "".
    public static func normalizeLanguage(_ code: String?) throws -> String {
        let raw = STPy.replace(STPy.lower(STPy.strip(code ?? "")), "_", "-")
        if raw.isEmpty || raw == "auto" || raw == "detect" { return "" }
        let base = STPy.split(raw, "-", maxsplit: 1)[0]
        let scalars = Array(base.unicodeScalars)
        let lettersOnly = scalars.allSatisfy { (c: Unicode.Scalar) -> Bool in c.value >= 0x61 && c.value <= 0x7A }
        let ok = scalars.count >= 2 && scalars.count <= 3 && lettersOnly
        if !ok {
            throw STPyValueError("unknown language \(code.map { STPy.repr($0) } ?? "None"): use an ISO 639-1 code such as es, fr or pt-BR, or auto")
        }
        return base
    }

    /// `language_name(code)`.
    public static func languageName(_ code: String?) throws -> String {
        let base = try normalizeLanguage(code)
        return languages.first { $0.0 == base }?.1 ?? base
    }

    /// `VENDOR_LABELS`.
    public static let vendorLabels = ["openai": "OpenAI", "groq": "Groq", "deepseek": "DeepSeek", "gemini": "Gemini"]

    /// `MissingSTTKey(name)`.
    public static func missingSTTKey(_ name: String) -> STTFailure { STTFailure("MissingSTTKey", "no API key for STT \(name)") }

    /// `MissingSTTKey(name).vendor_label`.
    public static func missingKeyVendorLabel(_ name: String) -> String {
        let v = STConfig.splitSpec(name).0
        return vendorLabels[v] ?? v
    }

    /// `AudioTooLong(vendor_label, seconds, limit_s)`: nothing was sent.
    public static func audioTooLong(_ label: String, _ seconds: Double, _ limitS: Double) -> STTFailure {
        STTFailure("AudioTooLong", "\(label) speech-to-text takes at most \(Int(limitS.rounded(.toNearestOrEven))) s at a time; "
            + "this was \(Int(seconds.rounded(.up))) s, so nothing was sent")
    }

    /// `pcm_seconds(pcm, rate)`.
    public static func pcmSeconds(_ count: Int, _ rate: Int) -> Double { rate > 0 ? Double(count) / Double(2 * rate) : 0 }

    /// `pcm_to_wav(pcm, rate)`: Python's `wave` writer's bytes (the header carries the bytes written, an odd count too).
    public static func pcmToWav(_ pcm: [UInt8], _ rate: Int) throws -> [UInt8] {
        if rate <= 0 { throw STTFailure("Error", "sampling rate not specified") }
        let limit = Int(UInt32.max)
        if rate > limit || rate * 2 > limit || pcm.count + 36 > limit {
            throw STTFailure("error", "'L' format requires 0 <= number <= 4294967295")
        }
        func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) } }
        var out: [UInt8] = Array("RIFF".utf8)
        out += le32(pcm.count + 36)
        out += Array("WAVEfmt ".utf8)
        out += le32(16)
        out += [1, 0, 1, 0]
        out += le32(rate)
        out += le32(rate * 2)
        out += [2, 0, 16, 0]
        out += Array("data".utf8)
        out += le32(pcm.count)
        out += pcm
        return out
    }

    /// `KEYLESS_VENDORS`.
    public static let keylessVendors: Set<String> = ["openai-compatible"]

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _transport: HTTPTransport?

    /// Send every speech-to-text request through this transport (nil: the providers' transport, else URLSession).
    public static var transport: HTTPTransport? {
        get { lock.withLock { _transport } }
        set { lock.withLock { _transport = newValue } }
    }

    static func transportFor(_ own: HTTPTransport?, trustEnv: Bool) -> HTTPTransport {
        own ?? transport ?? STProvidersHTTP.transport ?? URLSessionTransport(trustEnv: trustEnv)
    }

    /// A multipart/form-data body: the fields, then the WAV file (as httpx encodes `data=..., files=...`).
    static func multipart(_ fields: [(String, String)], _ wav: [UInt8]) -> (String, Data) {
        let boundary = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        var body = Data()
        for (k, v) in fields {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(Data(wav))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return ("multipart/form-data; boundary=\(boundary)", body)
    }

    static func send(_ t: HTTPTransport, _ url: String, _ headers: [(String, String)], _ contentType: String, _ body: Data,
                     _ timeout: HTTPTimeout, trustEnv: Bool) async throws -> HTTPFullResponse
    {
        let all = [("user-agent", STProvidersHTTP.userAgent)] + headers + [("content-type", contentType)]
        let req = HTTPRequest(method: "POST", url: url, headers: all, body: body, timeout: timeout, trustEnv: trustEnv)
        let resp = try await t.send(req)
        let content = try await resp.aread()
        return HTTPFullResponse(statusCode: resp.statusCode, headers: resp.headers, url: resp.url, content: content)
    }

    static func all(_ t: Double) -> HTTPTimeout { HTTPTimeout(connect: t, read: t, write: t, pool: t) }

    static func trustEnv(_ base: String) -> Bool { !STConfig._isLoopback(STProvidersHTTP.host(base)) }

    /// `(resp.json().get("text") or "").strip()`, with Python's errors.
    static func textField(_ content: Data) throws -> String {
        let data = try STProvidersPyjson.loads(bytes: content)
        guard let v = try data.get("text") else { return "" }
        if case .str(let s) = v { return STPy.strip(s) }
        if !v.truthy { return "" }
        throw PyException.noAttribute(v, "strip")
    }

    static func statusError(_ prefix: String, _ r: HTTPFullResponse) -> STTFailure {
        STTFailure.runtime("\(prefix) HTTP \(r.statusCode): \(STProvidersHTTP.safeErrorText(r.content, limit: 200))")
    }

    /// `LocalURLError(message)`.
    public static func localURLError(_ m: String) -> STTFailure { STTFailure("LocalURLError", m) }

    /// httpx.URL's reading of a URL, as far as `loopbackUrl` needs it: (scheme, userinfo, host, port, rest).
    static func httpxURL(_ url: String) -> (String, String, String, String?, String)? {
        func quote(_ s: Substring) -> String {
            var out = ""
            for c in s.unicodeScalars {
                if c.isASCII && (CharacterSet.alphanumerics.contains(c) || "-._~!$&'()*+,;=:@/%?#[]".unicodeScalars.contains(c)) {
                    out.unicodeScalars.append(c)
                } else {
                    for b in String(c).utf8 { out += String(format: "%%%02X", b) }
                }
            }
            return out
        }
        var scheme = "", rest = Substring(url)
        if let i = url.firstIndex(of: ":") {
            let cand = url[..<i]
            if let f = cand.unicodeScalars.first, f.isASCII, CharacterSet.letters.contains(f),
               cand.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "+.-".unicodeScalars.contains($0)) })
            {
                scheme = cand.lowercased()
                rest = url[url.index(after: i)...]
            }
        }
        guard rest.hasPrefix("//") else { return (scheme, "", "", nil, quote(rest)) }
        let after = rest.dropFirst(2)
        let end = after.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? after.endIndex
        let authority = after[..<end], tail = after[end...]
        var userinfo = Substring(""), hostport = authority
        if let at = authority.lastIndex(of: "@") {
            userinfo = authority[..<at]
            hostport = authority[authority.index(after: at)...]
        }
        var host: String, port: String?
        if hostport.hasPrefix("[") {
            guard let close = hostport.firstIndex(of: "]") else { return nil }
            let inner = hostport[hostport.index(after: hostport.startIndex)..<close]
            guard (try? STPy.ipAddress(String(inner))) != nil, inner.contains(":") else { return nil }
            let after = hostport[hostport.index(after: close)...]
            if after.hasPrefix(":") { port = String(after.dropFirst()) } else if !after.isEmpty { return nil }
            host = "[" + inner.lowercased() + "]"
        } else if let c = hostport.lastIndex(of: ":") {
            host = hostport[..<c].lowercased()
            port = String(hostport[hostport.index(after: c)...])
        } else {
            host = hostport.lowercased()
        }
        if let p = port, !p.isEmpty, !p.allSatisfy({ $0.isASCII && $0.isNumber }) { return nil }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4, parts.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy { $0.isASCII && $0.isNumber } }) {
            for p in parts where (p.count > 1 && p.hasPrefix("0")) || Int(p)! > 255 { return nil }
        }
        let def = scheme == "http" ? "80" : scheme == "https" ? "443" : nil
        var pt = port.flatMap { $0.isEmpty ? nil : $0 }
        if let x = pt {
            let t = String(x.drop { $0 == "0" })
            pt = t.isEmpty ? "0" : t
        }
        if pt == def { pt = nil }
        return (scheme, String(userinfo), host, pt, quote(tail))
    }

    /// `loopback_url(url)`: the base URL if it points at this computer's loopback interface, else LocalURLError.
    public static func loopbackUrl(_ url: String) throws -> String {
        guard let (scheme, userinfo, host, port, rest) = httpxURL(url) else {
            throw localURLError("bad local speech-to-text URL \(STPy.repr(url))")
        }
        if !(scheme == "http" || scheme == "https") || host.isEmpty {
            throw localURLError("local speech-to-text URL must be http://127.0.0.1:PORT/v1, got \(STPy.repr(url))")
        }
        let bare = host.hasPrefix("[") ? String(host.dropFirst().dropLast()) : host
        let ok = (try? STPy.ipAddress(bare))?.isLoopback ?? false
        if !ok { throw localURLError("local speech-to-text must listen on 127.0.0.1 (this Mac only), got host \(STPy.repr(bare))") }
        if !userinfo.isEmpty { throw localURLError("local speech-to-text URL must not carry a user name or password") }
        var out = "\(scheme)://\(host)\(port.map { ":" + $0 } ?? "")\(rest)"
        while out.hasSuffix("/") { out.removeLast() }
        return out
    }

    /// `probe_local(base_url)`: does a local Whisper server answer? Plain words, never throws.
    public static func probeLocal(_ baseUrl: String, timeoutS: Double = 1.0, transport own: HTTPTransport? = nil) async -> String {
        let base: String
        do { base = try loopbackUrl(baseUrl) } catch { return "REFUSED: \(error)" }
        let (scheme, _, host, port, _) = httpxURL(base)!
        let origin = "\(scheme)://\(host)\(port.map { ":" + $0 } ?? "")/"
        let t = transportFor(own, trustEnv: false)
        var last = 0
        for url in [base + "/models", origin] {
            let req = HTTPRequest(method: "GET", url: url, headers: [], body: Data(), timeout: all(timeoutS), trustEnv: false)
            guard let resp = try? await t.send(req) else { return "not running (\(base))" }
            _ = try? await resp.aread()
            // httpx's `is_redirect` (this version: the status alone).
            if [301, 302, 303, 307, 308].contains(resp.statusCode) { return "REFUSED: \(url) redirects elsewhere" }
            if resp.statusCode < 400 { return "answers at \(base)" }
            last = resp.statusCode
        }
        return "answers at \(base) (HTTP \(last) on GET; transcription not checked)"
    }

    /// `missing_key(stt)`.
    public static func missingKey(_ stt: any STT) -> Bool { stt.keyMissing }

    /// `make_stt(spec, config)`.
    public static func makeSTT(_ spec: String, _ config: Config) throws -> any STT {
        let (vendor, model) = STConfig.splitSpec(spec)
        let language = config.sttLanguage
        if vendor == "fake" { return FakeSTT(model) }
        if vendor == localVendor { return try LocalWhisper(model, config.baseUrlUnchecked(localVendor), language) }
        if ["openai", "groq", "openai-compatible"].contains(vendor) {
            return try OpenAITranscription(model, config.apiKey(vendor), try config.baseUrl(vendor), vendor, language)
        }
        if vendor == "deepseek" { return DeepSeekTranscription(config.apiKey("deepseek"), try config.baseUrl("deepseek")) }
        if isLocal(spec) { return LocalTranscription(spec, try normalizeLanguage(language)) }
        if vendor == "gemini" {
            return try GeminiTranscription(model, config.apiKey("gemini"), try config.baseUrl("gemini"), language)
        }
        throw STPyValueError("unknown STT \(STPy.repr(spec))")
    }
}

/// `OpenAITranscription`: OpenAI's (or a compatible server's) /audio/transcriptions.
public final class OpenAITranscription: STT, @unchecked Sendable {
    public let model: String, vendor: String, name: String, baseUrl: String, language: String
    let key: String?
    public var transport: HTTPTransport?
    private let lock = NSLock()
    private var _lastMs = 0.0
    private var _lastRequest: [(String, String)] = []

    public init(_ model: String, _ apiKey: String?, _ baseUrl: String, _ vendor: String = "openai", _ language: String = "") throws {
        self.model = model
        self.vendor = vendor
        name = "\(vendor):\(model)"
        key = apiKey
        self.baseUrl = baseUrl
        self.language = try STAudioSTT.normalizeLanguage(language)
    }

    public var lastMs: Double { lock.withLock { _lastMs } }
    /// The form fields of the last call (tests, logs); never the key.
    public var lastRequest: [(String, String)] { lock.withLock { _lastRequest } }

    /// `form()`.
    public func form() -> [(String, String)] {
        var d = [("model", model), ("response_format", "json")]
        if !language.isEmpty { d.append(("language", language)) }
        return d
    }

    public var keyMissing: Bool { (key ?? "").isEmpty && !STAudioSTT.keylessVendors.contains(vendor) }

    func post(_ pcm: [UInt8], _ rate: Int, url: String, headers: [(String, String)], timeout: HTTPTimeout, trustEnv: Bool,
              transport t: HTTPTransport) async throws -> HTTPFullResponse
    {
        let data = form()
        lock.withLock { _lastRequest = data }
        let (ctype, body) = STAudioSTT.multipart(data, try STAudioSTT.pcmToWav(pcm, rate))
        return try await STAudioSTT.send(t, url, headers, ctype, body, timeout, trustEnv: trustEnv)
    }

    func setLastMs(_ v: Double) { lock.withLock { _lastMs = v } }

    public func transcribe(_ pcm: [UInt8], _ rate: Int) async throws -> String {
        if keyMissing { throw STAudioSTT.missingSTTKey(name) }
        let t0 = STAudioEarly.perfCounter()
        let trust = STAudioSTT.trustEnv(baseUrl)
        let k = key ?? ""
        let resp = try await post(pcm, rate, url: "\(baseUrl)/audio/transcriptions",
                                  headers: k.isEmpty ? [] : [("authorization", "Bearer \(k)")], timeout: STAudioSTT.all(30),
                                  trustEnv: trust, transport: STAudioSTT.transportFor(transport, trustEnv: trust))
        setLastMs((STAudioEarly.perfCounter() - t0) * 1000)
        if resp.statusCode >= 400 { throw STAudioSTT.statusError("STT", resp) }
        return try STAudioSTT.textField(resp.content)
    }
}

/// `GeminiTranscription`: Gemini generateContent with the audio inline.
public final class GeminiTranscription: STT, @unchecked Sendable {
    /// `_PROMPT`.
    public static let promptText =
        "Transcribe this audio verbatim. Return only the spoken words, or an empty string if there is no speech."
    public let model: String, name: String, baseUrl: String, language: String
    let key: String?
    public var transport: HTTPTransport?
    public private(set) var lastMs = 0.0

    public init(_ model: String, _ apiKey: String?, _ baseUrl: String, _ language: String = "") throws {
        let m = model.isEmpty ? "gemini-3.5-flash-lite" : model
        self.model = STPy.removePrefix(m, "models/")
        name = "gemini:\(self.model)"
        key = apiKey
        self.baseUrl = baseUrl
        self.language = try STAudioSTT.normalizeLanguage(language)
    }

    public var prompt: String {
        language.isEmpty ? Self.promptText : "The speaker uses \((try? STAudioSTT.languageName(language)) ?? language). \(Self.promptText)"
    }

    public var keyMissing: Bool { (key ?? "").isEmpty }

    public func transcribe(_ pcm: [UInt8], _ rate: Int) async throws -> String {
        if keyMissing { throw STAudioSTT.missingSTTKey(name) }
        let audio = Data(try STAudioSTT.pcmToWav(pcm, rate)).base64EncodedString()
        let payload = STPyJSON.object(STPyDict([
            ("contents", .array([.object(STPyDict([("role", .string("user")), ("parts", .array([
                .object(STPyDict([("inline_data", .object(STPyDict([("mime_type", .string("audio/wav")), ("data", .string(audio))])))])),
                .object(STPyDict([("text", .string(prompt))])),
            ]))]))])),
            ("generationConfig", .object(STPyDict([("temperature", .float(0.0)), ("maxOutputTokens", .int(256))]))),
        ]))
        let t0 = STAudioEarly.perfCounter()
        let trust = STAudioSTT.trustEnv(baseUrl)
        let resp = try await STAudioSTT.send(
            STAudioSTT.transportFor(transport, trustEnv: trust), "\(baseUrl)/models/\(model):generateContent",
            [("x-goog-api-key", key ?? "")], "application/json", Data(STPy.jsonDumps(payload).utf8), STAudioSTT.all(30),
            trustEnv: trust)
        lastMs = (STAudioEarly.perfCounter() - t0) * 1000
        if resp.statusCode >= 400 { throw STAudioSTT.statusError("STT", resp) }
        let data = try STProvidersPyjson.loads(bytes: resp.content)
        var out = ""
        for cand in try (try data.get("candidates") ?? .list([])).iter() {
            let content = try cand.get("content") ?? .dict(PyValueDict())
            for part in try (try content.get("parts") ?? .list([])).iter() {
                let text = try part.get("text"), thought = try part.get("thought")
                if (text?.truthy ?? false) && !(thought?.truthy ?? false) {
                    guard case .str(let s) = text! else {
                        throw PyException("TypeError", "sequence item 0: expected str instance, \(text!.typeName) found")
                    }
                    out += s
                }
            }
        }
        return STPy.strip(out)
    }
}

/// `LocalWhisper`: OpenAI-compatible transcription on a Whisper server bound to loopback. Audio stays on this
/// computer: the URL must be 127.0.0.1 or ::1, redirects are refused (never followed), proxy settings are ignored and
/// no key is sent.
public final class LocalWhisper: STT, @unchecked Sendable {
    public let inner: OpenAITranscription
    public var timeoutS = 60.0

    public init(_ model: String, _ baseUrl: String, _ language: String = "") throws {
        inner = try OpenAITranscription(model.isEmpty ? STAudioSTT.localDefaultModel : model, nil,
                                        try STAudioSTT.loopbackUrl(baseUrl), STAudioSTT.localVendor, language)
    }

    public var name: String { inner.name }

    public func transcribe(_ pcm: [UInt8], _ rate: Int) async throws -> String {
        let t0 = STAudioEarly.perfCounter()
        let timeout = HTTPTimeout(connect: 2.0, read: timeoutS, write: timeoutS, pool: timeoutS)
        let resp: HTTPFullResponse
        do {
            resp = try await inner.post(STAudioSources.resample(pcm, rate, STAudioSTT.localRate), STAudioSTT.localRate,
                                        url: "\(inner.baseUrl)/audio/transcriptions", headers: [], timeout: timeout,
                                        trustEnv: false, transport: STAudioSTT.transportFor(inner.transport, trustEnv: false))
        } catch let e as HTTPError where e.kind != .httpStatusError {
            throw STTFailure.runtime("no local speech-to-text server answers at \(inner.baseUrl) (\(e.kind.rawValue)). "
                + "Start it as in the README section Voice that stays on your Mac, or run: starling doctor")
        }
        inner.setLastMs((STAudioEarly.perfCounter() - t0) * 1000)
        if (300..<400).contains(resp.statusCode) {
            throw STTFailure.runtime("local speech-to-text answered with a redirect (HTTP \(resp.statusCode)); refused")
        }
        if resp.statusCode >= 400 { throw STAudioSTT.statusError("local STT", resp) }
        return try STAudioSTT.textField(resp.content)
    }
}

/// `DeepSeekTranscription`: the endpoint has no model field and detects the language itself.
public final class DeepSeekTranscription: STT, @unchecked Sendable {
    /// `MAX_SECONDS`: DeepSeek's per-request audio cap.
    public static let maxSeconds = 120.0
    public let name = "deepseek:asr", baseUrl: String
    let key: String?
    public var transport: HTTPTransport?
    public private(set) var lastMs = 0.0

    public init(_ apiKey: String?, _ baseUrl: String) {
        key = apiKey
        self.baseUrl = baseUrl
    }

    public var keyMissing: Bool { (key ?? "").isEmpty }

    public func transcribe(_ pcm: [UInt8], _ rate: Int) async throws -> String {
        if keyMissing { throw STAudioSTT.missingSTTKey(name) }
        // Checked before upload: a longer recording would only come back as an error after leaving the machine.
        let seconds = STAudioSTT.pcmSeconds(pcm.count, rate)
        if seconds > Self.maxSeconds { throw STAudioSTT.audioTooLong("DeepSeek", seconds, Self.maxSeconds) }
        let t0 = STAudioEarly.perfCounter()
        let (ctype, body) = STAudioSTT.multipart([], try STAudioSTT.pcmToWav(pcm, rate))
        let trust = STAudioSTT.trustEnv(baseUrl)
        let resp = try await STAudioSTT.send(STAudioSTT.transportFor(transport, trustEnv: trust), "\(baseUrl)/v1/tools/asr",
                                             [("authorization", "Bearer \(key ?? "")")], ctype, body, STAudioSTT.all(30),
                                             trustEnv: trust)
        lastMs = (STAudioEarly.perfCounter() - t0) * 1000
        if resp.statusCode >= 400 { throw STAudioSTT.statusError("STT", resp) }
        return try STAudioSTT.textField(resp.content)
    }
}

/// `FakeSTT(text)`: partial transcripts grow with audio length, like a real recognizer.
public final class FakeSTT: STT, @unchecked Sendable {
    public let name = "fake"
    public let text: String
    private let lock = NSLock()
    private var _calls = 0

    public init(_ text: String = "") { self.text = text }

    public var calls: Int { lock.withLock { _calls } }

    public func transcribe(_ pcm: [UInt8], _ rate: Int) async throws -> String {
        lock.withLock { _calls += 1 }
        let words = STPy.split(text)
        let n = max(1, min(words.count, Int(Double(pcm.count) / 2 / Double(rate) * 3)))
        return words.prefix(n).joined(separator: " ")
    }
}
