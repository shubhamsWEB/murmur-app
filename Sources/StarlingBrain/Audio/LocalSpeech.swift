// Port of starling/audio/local_speech.py (Starling @ e369e3e, MIT; scripts/licenses/screen-agent-LICENSE.txt).
//
// Speech-to-text on this computer: a small catalog of open models (`parakeet:v3`, `canary:180m-flash`,
// `whisper:small`, `whisper:turbo`). A model is fetched once, pinned to one revision and checked against the hashes
// below; after that nothing leaves the machine to transcribe.
//
// The Python runs the models with ONNX Runtime through onnx-asr; here the app runs them (Murmur's own engine, behind
// `LocalSpeechEngine`), and downloads go through the app's `ModelFetcher`. What is ported is the catalog, where the
// files live, the install (copy or download, size and SHA-256 checked before a file appears under its name), the
// language choice, and the one-model-at-a-time runner.

import Foundation

/// `LocalModel`: files are (saved name, name in the repo, bytes, sha256).
public struct LocalModel: Equatable, Sendable {
    public var folder: String
    public var repo: String
    public var revision: String
    public var files: [(String, String, UInt64, String)]
    /// onnx-asr's model type.
    public var kind: String
    /// The file name suffix onnx-asr looks for.
    public var variant: String
    /// Must be told the language, one of these; empty detects it.
    public var languages: [String]

    public init(folder: String, repo: String, revision: String, files: [(String, String, UInt64, String)], kind: String,
                variant: String, languages: [String] = [])
    {
        self.folder = folder
        self.repo = repo
        self.revision = revision
        self.files = files
        self.kind = kind
        self.variant = variant
        self.languages = languages
    }

    public static func == (a: LocalModel, b: LocalModel) -> Bool {
        a.folder == b.folder && a.repo == b.repo && a.revision == b.revision && a.kind == b.kind && a.variant == b.variant
            && a.languages == b.languages && a.files.count == b.files.count
            && zip(a.files, b.files).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 && $0.2 == $1.2 && $0.3 == $1.3 }
    }
}

/// Downloads for `install`: `get(url)` gives the body of a GET that follows redirects and has checked the status
/// (httpx's `raise_for_status`); a thrown `STPyError` names the httpx exception class ("ConnectError",
/// "HTTPStatusError", ...).
public protocol ModelFetcher: Sendable {
    func get(_ url: String) throws -> AnyIterator<[UInt8]>
}

/// A loaded model (the Python's `Model`): `transcribe(pcm, rate, language)` on PCM16 at any rate (the engine resamples
/// to 16 kHz); `language` is the one to tell it (`languageOption`), nil to let it detect.
public protocol LoadedModel: AnyObject {
    var spec: String { get }
    func transcribe(_ pcm: [UInt8], _ rate: Int, language: String?) throws -> String
}

/// What runs local models: Murmur's engine (Parakeet and the rest). `load` reads the files in `folder`.
public protocol LocalSpeechEngine: AnyObject, Sendable {
    func load(_ spec: String, folder: URL) throws -> LoadedModel
}

public enum STAudioLocalSpeech {
    public static let rate = 16_000
    /// More is slower for Parakeet on the machines measured.
    public static let threads = 4
    public static let chunk = 1 << 20
    public static let defaultSpec = "parakeet:v3"

    /// `NO_RUNTIME`: no engine runs local models in this app.
    public static let noRuntime = "On-device speech is not part of this brain (the local-stt extra). Starling.dmg includes it; for a source install with Python 3.12 or 3.13, run in the Starling folder: make app"

    /// `LocalSpeechError(message)`: the local model cannot run. The message is for the user.
    public static func error(_ m: String) -> STTFailure { STTFailure("LocalSpeechError", m) }

    /// `MODELS`, in the Python's order.
    public static let models: [(String, LocalModel)] = [
        ("parakeet:v3", LocalModel(folder: "parakeet-tdt-0.6b-v3-int8", repo: "istupakov/parakeet-tdt-0.6b-v3-onnx", revision: "36f28a2de19134f6ff12d6fe9da639041b92ae7f", files: [("config.json", "config.json", 131, "7bca5613d27a6afbd685bc7fed04a216e75370c5e62db1d14dbd97bbdc8b29cd"), ("vocab.txt", "vocab.txt", 93939, "d58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d"), ("decoder_joint-model.int8.onnx", "decoder_joint-model.int8.onnx", 18202004, "eea7483ee3d1a30375daedc8ed83e3960c91b098812127a0d99d1c8977667a70"), ("encoder-model.int8.onnx", "encoder-model.int8.onnx", 652183999, "6139d2fa7e1b086097b277c7149725edbab89cc7c7ae64b23c741be4055aff09")], kind: "nemo-conformer-tdt", variant: "int8", languages: [])),
        ("canary:180m-flash", LocalModel(folder: "canary-180m-flash-mix", repo: "istupakov/canary-180m-flash-onnx", revision: "a9b578f6113a23995e1e75224ead44db1582e74b", files: [("config.json", "config.json", 193, "9aaa81c1b2c812b338e9ad4fbe008ce5e8f0dea54adcf7730b5409af0e494734"), ("vocab.txt", "vocab.txt", 53555, "2dae6fc7815f9640645e0c765522b278ee0cef49b482d91f6913e334628d3e77"), ("decoder-model.mix.onnx", "decoder-model.int8.onnx", 85218444, "e606b2a5560c1d6f2438c81bca47788ba2a23fa084d2175bb3671d164dc80a2a"), ("encoder-model.mix.onnx", "encoder-model.onnx", 497039619, "412ba7a5e2c8c4b925ac3a3d7c2447e631c4d19c7908311a0709c3db36eb051f")], kind: "nemo-conformer-aed", variant: "mix", languages: ["en", "de", "es", "fr"])),
        ("whisper:small", LocalModel(folder: "whisper-small-quantized", repo: "onnx-community/whisper-small", revision: "36050c46d777d46dc4b5f43f6d90574fc38f8732", files: [("config.json", "config.json", 2227, "457854d452f17661e197d74aee12b8e74fb75ba30ebfaa7426d0d61ea1e08a18"), ("vocab.json", "vocab.json", 1036584, "50d6a919f0a0601d56a04eb583c780d18553aa388254ba3158eb6a00f13e2c1a"), ("added_tokens.json", "added_tokens.json", 34604, "9715fd2243b6f06a5858b5e32950d2853f73dd5bc201aafcf76f5082a2d8acd1"), ("encoder_model_quantized.onnx", "onnx/encoder_model_quantized.onnx", 92326160, "a43a83f3c5361cd591cfa7c36f14b43cf7cb22f47a415cc14a8d557be800fa92"), ("decoder_model_merged_quantized.onnx", "onnx/decoder_model_merged_quantized.onnx", 156750845, "ec07c3cbb64172c39791e26ee870a65ac22b458c36722bfe2776b3dbf741e0c9")], kind: "whisper", variant: "quantized", languages: [])),
        ("whisper:turbo", LocalModel(folder: "whisper-large-v3-turbo-quantized", repo: "onnx-community/whisper-large-v3-turbo", revision: "360ebcde2559d60bb474678be3c1de9ef347d01a", files: [("config.json", "config.json", 1332, "35cd83669f75bc2867f3b3a4461850392d5e308cd6ea951c3700539883c28df1"), ("vocab.json", "vocab.json", 1036558, "e2aa043ef015641d363d8288e7c241c85e36a5c761fb303598e0710233344387"), ("added_tokens.json", "added_tokens.json", 34648, "3c51f66c4c21f9e126970078f11ae77a78c74aee8df606ee9daba86e467108e0"), ("encoder_model_quantized.onnx", "onnx/encoder_model_quantized.onnx", 644822195, "d2f853dc3254fdc0079f55dd4433ea716ac98ec5574d3b475f288f2a77cebba9"), ("decoder_model_merged_quantized.onnx", "onnx/decoder_model_merged_quantized.onnx", 439936716, "61481bd3be3a445d5a4b9070e8f8b2c6cc4fbbbbdc9f0e7ed048a132b8b84e0d")], kind: "whisper", variant: "quantized", languages: [])),
    ]

    public static func model(_ spec: String) -> LocalModel? { models.first { $0.0 == spec }?.1 }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _root: URL?
    nonisolated(unsafe) private static var _engine: LocalSpeechEngine?
    nonisolated(unsafe) private static var _preferred: [String] = []
    nonisolated(unsafe) private static var current: (LoadedModel, String?)?
    /// One load, and one utterance at a time (`_lock`).
    private static let runLock = NSLock()

    /// Where the app keeps the models (`models_root()` reads STARLING_MODELS_DIR, else the platform's folder).
    public static var modelsRootOverride: URL? {
        get { lock.withLock { _root } }
        set { lock.withLock { _root = newValue } }
    }

    /// The app's engine for local models (nil: `noRuntime`).
    public static var engine: LocalSpeechEngine? {
        get { lock.withLock { _engine } }
        set { lock.withLock { _engine = newValue } }
    }

    /// The system's preferred languages (macOS: NSLocale.preferredLanguages), given by the app.
    public static var preferredLanguages: [String] {
        get { lock.withLock { _preferred } }
        set { lock.withLock { _preferred = newValue } }
    }

    /// `models_root()`.
    public static func modelsRoot(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let r = modelsRootOverride { return r }
        if let r = environment["STARLING_MODELS_DIR"], !r.isEmpty {
            return URL(fileURLWithPath: STConfig.expandUser(r, environment: environment))
        }
        let home = URL(fileURLWithPath: STConfig.homeDirectory(environment))
        #if os(macOS)
        return home.appendingPathComponent("Library/Application Support/Starling/models")
        #else
        return home.appendingPathComponent(".starling/models")
        #endif
    }

    /// `model_dir(spec)`.
    public static func modelDir(_ spec: String) -> URL { modelsRoot().appendingPathComponent(model(spec)?.folder ?? "") }

    /// `other_copies()`: model folders of another app that may hold the same files (Handy).
    public static func otherCopies() -> [URL] {
        #if os(macOS)
        return [URL(fileURLWithPath: STConfig.homeDirectory()).appendingPathComponent("Library/Application Support/com.pais.handy/models")]
        #else
        return []
        #endif
    }

    static func size(_ url: URL) -> UInt64? {
        var dir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &dir), !dir.boolValue,
              let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return (a[.size] as? NSNumber)?.uint64Value
    }

    /// `installed(spec)`: sizes only (the hashes were checked when the files were written).
    public static func installed(_ spec: String) -> Bool {
        guard let m = model(spec) else { return false }
        let folder = modelDir(spec)
        return m.files.allSatisfy { size(folder.appendingPathComponent($0.0)) == $0.2 }
    }

    /// `problem(spec)`: why this model cannot run now and what to do about it, or nil.
    public static func problem(_ spec: String) -> String? {
        let fix = "Download it in Settings > Voice, or run: starling speech-model install \(spec)"
        if engine == nil { return noRuntime }
        if !installed(spec) { return "The speech model \(spec) is not downloaded. \(fix)" }
        return nil
    }

    /// `install(spec, progress, copies, http)`.
    @discardableResult
    public static func install(_ spec: String, progress: (Double) -> Void = { _ in }, copies: [URL]? = nil,
                               fetcher: ModelFetcher) throws -> URL
    {
        guard let m = model(spec) else { throw STTFailure("KeyError", STPy.repr(spec)) }
        return try installModel(m, folder: modelDir(spec), progress: progress, copies: copies, fetcher: fetcher)
    }

    private static let partLock = NSLock()
    nonisolated(unsafe) private static var parts = 0

    /// `install` for a model of the caller's: copy or download it. A file appears under its name only after its hash
    /// matched, so a stopped download never looks installed.
    @discardableResult
    public static func installModel(_ m: LocalModel, folder: URL, progress: (Double) -> Void = { _ in }, copies: [URL]? = nil,
                                    fetcher: ModelFetcher) throws -> URL
    {
        func osError(_ prefix: String, _ e: Error) -> STTFailure {
            let ns = e as NSError
            let text = (ns.userInfo[NSUnderlyingErrorKey] as? NSError).map { String(cString: strerror(Int32($0.code))) }
                ?? ns.localizedDescription
            return error("\(prefix): \(text)")
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw osError("Cannot create the speech model folder", error)
        }
        let total = m.files.reduce(UInt64(0)) { $0 + $1.2 }
        var done: UInt64 = 0
        let others = copies ?? otherCopies()
        for (name, remote, size_, sha) in m.files {
            let target = folder.appendingPathComponent(name)
            /// nil: a download error (its class name); true: verified and in place; false: not the expected file.
            func save(_ chunks: AnyIterator<[UInt8]>) throws -> (Bool, String?) {
                // tempfile.mkstemp: a part file of this writer's own, so overlapping installs keep each download intact.
                let n = partLock.withLock { () -> Int in
                    parts += 1
                    return parts
                }
                let part = folder.appendingPathComponent("\(name).\(ProcessInfo.processInfo.processIdentifier)-\(n).part")
                defer { try? FileManager.default.removeItem(at: part) }
                guard FileManager.default.createFile(atPath: part.path, contents: nil),
                      let h = FileHandle(forWritingAtPath: part.path) else {
                    throw error("Cannot save the speech model: \(String(cString: strerror(errno)))")
                }
                defer { try? h.close() }
                var digest = SHA256Digest()
                var got: UInt64 = 0
                while true {
                    let chunk: [UInt8]
                    do {
                        guard let c = try nextChunk(chunks) else { break }
                        chunk = c
                    } catch let e as STPyError {
                        return (false, e.pyTypeName)
                    }
                    got += UInt64(chunk.count)
                    if got > size_ { return (false, nil) }
                    h.write(Data(chunk))
                    digest.update(chunk)
                    progress(min(1.0, Double(done + got) / Double(total)))
                }
                if digest.hex() != sha { return (false, nil) }
                try? h.close()
                do {
                    if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
                    try FileManager.default.moveItem(at: part, to: target)
                } catch {
                    throw osError("Cannot save the speech model", error)
                }
                return (true, nil)
            }
            var ok = false
            for p in [target] + others.map({ $0.appendingPathComponent(m.folder).appendingPathComponent(remote) })
                where size(p) == size_
            {
                guard let fh = FileHandle(forReadingAtPath: p.path) else { continue }
                let it = AnyIterator<[UInt8]> {
                    let d = fh.readData(ofLength: chunk)
                    return d.isEmpty ? nil : [UInt8](d)
                }
                if try save(it).0 {
                    ok = true
                    break
                }
            }
            if !ok {
                let url = "https://huggingface.co/\(m.repo)/resolve/\(m.revision)/\(remote)"
                func failed(_ kind: String) -> STTFailure {
                    error("Download failed (\(kind)). Check your connection and try again.")
                }
                let body: AnyIterator<[UInt8]>
                do { body = try fetcher.get(url) } catch let e as STPyError { throw failed(e.pyTypeName) }
                let (saved, err) = try save(body)
                if let err { throw failed(err) }
                ok = saved
            }
            if !ok { throw error("The downloaded file \(name) is not the expected one. Try again.") }
            done += size_
        }
        return folder
    }

    /// A fetcher's iterator may fail mid-stream: it signals that by throwing from `next` through this hook.
    static func nextChunk(_ it: AnyIterator<[UInt8]>) throws -> [UInt8]? { it.next() }

    /// `remove(spec)`.
    public static func remove(_ spec: String) throws {
        let folder = modelDir(spec)
        if !FileManager.default.fileExists(atPath: folder.path) { return }
        do { try FileManager.default.removeItem(at: folder) } catch {
            throw STAudioLocalSpeech.error("Cannot remove the speech model: \(error.localizedDescription)")
        }
    }

    /// What `language()` reads, in order: STARLING_SPEECH_LANGUAGE, the preferred languages, LANG.
    public static func wantedLanguages(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        [environment["STARLING_SPEECH_LANGUAGE"] ?? ""] + preferredLanguages + [environment["LANG"] ?? ""]
    }

    /// `language(supported)`: the user's first preferred language the model knows, else its first.
    public static func language(_ supported: [String], wanted: [String]) -> String {
        for tag in wanted {
            let code = STPy.lower(STPy.split(STPy.replace(tag, "_", "-"), "-", maxsplit: 1)[0])
            if supported.contains(code) { return code }
        }
        return supported.first ?? ""
    }

    /// The language the model is told for one utterance: the request's when the model knows it, else the one chosen
    /// when it was loaded (`Model.options`); nil for a model that detects the language itself.
    public static func languageOption(_ spec: String, hint: String, default d: String?) -> String? {
        guard let m = model(spec), !m.languages.isEmpty else { return nil }
        return m.languages.contains(hint) ? hint : d
    }

    /// `_run(spec, pcm, rate, language_hint)`: loads the model if another (or none) is loaded, then transcribes; nil
    /// pcm only loads.
    public static func run(_ spec: String, _ pcm: [UInt8]?, _ rate: Int = rate, _ languageHint: String = "") throws -> String {
        runLock.lock()
        defer { runLock.unlock() }
        if current == nil || current!.0.spec != spec {
            if let why = problem(spec) { throw error(why) }
            current = nil // free the other one first
            guard let e = engine else { throw error(noRuntime) }
            let loaded = try e.load(spec, folder: modelDir(spec))
            let d = model(spec).flatMap { $0.languages.isEmpty ? nil : language($0.languages, wanted: wantedLanguages()) }
            current = (loaded, d)
        }
        guard let pcm else { return "" }
        // Under a tenth of a second at 16 kHz (after resampling): nothing to recognize.
        let n = pcm.count / 2
        let resampled = rate != Self.rate && n > 0 ? n * Self.rate / rate : n
        if resampled < Self.rate / 10 { return "" }
        let (m, d) = current!
        // The loaded model is shared: the request's language applies to this utterance only.
        return STPy.strip(try m.transcribe(pcm, rate, language: languageOption(spec, hint: languageHint, default: d)))
    }

    /// Lets go of the loaded model (tests; the app when memory is short).
    public static func unload() { runLock.withLock { current = nil } }

    /// `preload(spec)`: load the model in the background, so the first request does not wait.
    public static func preload(_ spec: String) {
        if problem(spec) == nil { Thread { _ = try? run(spec, nil) }.start() }
    }
}

/// `LocalTranscription(spec, language_hint)`.
public final class LocalTranscription: STT, @unchecked Sendable {
    public let name: String
    public let languageHint: String
    public private(set) var lastMs = 0.0

    public init(_ spec: String, _ languageHint: String = "") {
        name = spec
        self.languageHint = languageHint
    }

    /// `warm()`: load the model now (seconds), so the first request does not wait.
    public func warm() async throws {
        let spec = name
        try await Task.detached { _ = try STAudioLocalSpeech.run(spec, nil) }.value
    }

    public func transcribe(_ pcm: [UInt8], _ rate: Int) async throws -> String {
        let t0 = STAudioEarly.perfCounter()
        let (spec, hint) = (name, languageHint)
        let text = try await Task.detached { try STAudioLocalSpeech.run(spec, pcm, rate, hint) }.value
        lastMs = (STAudioEarly.perfCounter() - t0) * 1000
        return text
    }
}

/// SHA-256 (FIPS 180-4), for the install check (Python's `hashlib.sha256`); Foundation has none on Linux.
public struct SHA256Digest {
    static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98,
        0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
        0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8,
        0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
        0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819,
        0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
        0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ]
    var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
    var buf: [UInt8] = []
    var length: UInt64 = 0

    public init() {}

    mutating func block(_ b: ArraySlice<UInt8>) {
        var w = [UInt32](repeating: 0, count: 64)
        let s = b.startIndex
        for i in 0..<16 {
            w[i] = UInt32(b[s + 4 * i]) << 24 | UInt32(b[s + 4 * i + 1]) << 16 | UInt32(b[s + 4 * i + 2]) << 8 | UInt32(b[s + 4 * i + 3])
        }
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { x >> n | x << (32 - n) }
        for i in 16..<64 {
            let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
            let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
            w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
        }
        var (a, bb, c, d, e, f, g, hh) = (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7])
        for i in 0..<64 {
            let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
            let ch = (e & f) ^ (~e & g)
            let t1 = hh &+ s1 &+ ch &+ Self.k[i] &+ w[i]
            let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
            let maj = (a & bb) ^ (a & c) ^ (bb & c)
            let t2 = s0 &+ maj
            (hh, g, f, e, d, c, bb, a) = (g, f, e, d &+ t1, c, bb, a, t1 &+ t2)
        }
        for (i, v) in [a, bb, c, d, e, f, g, hh].enumerated() { h[i] = h[i] &+ v }
    }

    public mutating func update(_ data: [UInt8]) {
        length += UInt64(data.count)
        buf += data
        var i = 0
        while buf.count - i >= 64 {
            block(buf[i..<i + 64])
            i += 64
        }
        buf.removeFirst(i)
    }

    /// `hexdigest()`.
    public func hex() -> String {
        var c = self
        let bits = length &* 8
        var pad: [UInt8] = [0x80]
        while (c.buf.count + pad.count) % 64 != 56 { pad.append(0) }
        pad += (0..<8).reversed().map { UInt8((bits >> (8 * UInt64($0))) & 0xFF) }
        c.update(pad)
        return c.h.map { String(format: "%08x", $0) }.joined()
    }
}
