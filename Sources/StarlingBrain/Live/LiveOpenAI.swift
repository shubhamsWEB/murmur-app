// Port of starling/live/openai.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): OpenAI Realtime backend for the always-on session (gpt-realtime-2.1).
//
// One persistent WebSocket with server VAD (barge-in cancels the reply), audio in at 24 kHz, screen frames as still
// `input_image` conversation items, and function calling. Realtime has no video input, so every frame is a separate
// image item that stays in the context: we send changed regions when they are small and delete old image items so
// the 128K context does not fill up.
//
// The socket: the Python opens it with `websockets` (certifi's roots, the system proxy unless the host is loopback).
// Here a `LiveWsConnector` opens a `LiveWsConnection`; the default is URLSession's WebSocket task
// (`URLSessionLiveWs`). Messages are written byte for byte as Python's `json.dumps` writes them.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import StarlingCore

/// Why `recv` stopped: `websockets.exceptions.ConnectionClosed` with its close code (1006 when no close frame went
/// either way) and reason.
public struct LiveWsClosed: Error, Equatable, Sendable {
    public let code: Int
    public let reason: String
    public init(_ code: Int, reason: String = "") {
        self.code = code
        self.reason = reason
    }
}

/// One open WebSocket.
public protocol LiveWsConnection: AnyObject, Sendable {
    func send(_ text: String) async throws
    /// The next text frame; throws `LiveWsClosed` when the socket closes.
    func recv() async throws -> String
    func close() async
}

/// What `websockets.connect` is called with.
public struct LiveWsRequest: Equatable, Sendable {
    public var url: String
    public var headers: [(String, String)]
    public var maxSize: Int
    /// `config.ws_proxy(url)`: nil for a direct connection (a loopback host), true for the system proxy.
    public var proxy: Bool?

    public static func == (a: LiveWsRequest, b: LiveWsRequest) -> Bool {
        a.url == b.url && a.headers.map { $0.0 + "\n" + $0.1 } == b.headers.map { $0.0 + "\n" + $0.1 }
            && a.maxSize == b.maxSize && a.proxy == b.proxy
    }
}

public typealias LiveWsConnector = @Sendable (LiveWsRequest) async throws -> LiveWsConnection

/// URLSession's WebSocket task as the realtime socket.
public final class URLSessionLiveWs: LiveWsConnection, @unchecked Sendable {
    let task: URLSessionWebSocketTask
    let session: URLSession

    public init(_ req: LiveWsRequest) throws {
        guard let url = URL(string: req.url) else { throw PyException("InvalidURI", "\(req.url) isn't a valid URI") }
        var r = URLRequest(url: url)
        for (k, v) in req.headers { r.setValue(v, forHTTPHeaderField: k) }
        let cfg = URLSessionConfiguration.ephemeral
        if req.proxy == nil { cfg.connectionProxyDictionary = [:] }
        session = URLSession(configuration: cfg)
        task = session.webSocketTask(with: r)
        task.maximumMessageSize = req.maxSize
        task.resume()
    }

    /// Murmur: wait until the server has accepted the WebSocket (its HTTP 101 is in), at most `seconds`. URLSession
    /// opens the socket in the background, and a refused handshake (a bad key, no access to the model) or a host
    /// that never answers left Live mode silent; this says which, with the HTTP status when there is one. (Not a
    /// ping: OpenAI's realtime servers don't answer pings promptly, so a working socket looked dead.)
    public func waitOpen(_ seconds: Double = 15) async throws {
        let host = task.originalRequest?.url?.host ?? "the server"
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let http = task.response as? HTTPURLResponse {
                if http.statusCode == 101 { return }
                task.cancel(with: .goingAway, reason: nil)
                throw PyException("ConnectionError", Self.refusal(host, http.statusCode, task.error))
            }
            if task.error != nil || task.state == .completed || task.state == .canceling {
                throw PyException("ConnectionError", Self.refusal(host, nil, task.error))
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        task.cancel(with: .goingAway, reason: nil)
        throw PyException("TimeoutError", "\(host) didn't answer within \(Int(seconds)) s. Check your internet "
            + "connection, or a VPN or proxy that blocks WebSockets.")
    }

    /// Why a WebSocket handshake failed, in words.
    static func refusal(_ host: String, _ status: Int?, _ error: Error?) -> String {
        switch status {
        case 401?: return "\(host) didn't accept the key (HTTP 401). Check it, or make a new one."
        case 403?: return "\(host) refused this key access to the realtime model (HTTP 403). Check the key's project "
            + "and its model permissions."
        case 404?: return "\(host) doesn't offer this realtime model to this key (HTTP 404)."
        case 429?: return "\(host) says the key is over its rate limit or out of credit (HTTP 429)."
        case let code?: return "\(host) refused the connection (HTTP \(code))."
        case nil: return "Couldn't connect to \(host): \(error?.localizedDescription ?? "the connection closed")"
        }
    }

    public func send(_ text: String) async throws { try await task.send(.string(text)) }

    public func recv() async throws -> String {
        do {
            switch try await task.receive() {
            case .string(let s): return s
            // websockets hands binary frames over as bytes, which the backends decode as UTF-8.
            case .data(let d): return try STLiveOpenAI.utf8Decode([UInt8](d))
            @unknown default: return ""
            }
        } catch let e as PyException {
            throw e
        } catch {
            let code = task.closeCode.rawValue
            let reason = task.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? ""
            throw LiveWsClosed(code == 0 ? 1006 : code, reason: reason)
        }
    }

    public func close() async {
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}

/// Module-level names of starling/live/openai.py.
public enum STLiveOpenAI {
    /// The process's connector (default: URLSession's WebSocket).
    /// Murmur: a hint for the realtime transcription's writing (nil: none, as Starling sends).
    nonisolated(unsafe) public static var transcriptionPrompt: String?
    /// Murmur: the transcription model (nil: the default, gpt-4o-mini-transcribe).
    nonisolated(unsafe) public static var transcriptionModel: String?
    /// Murmur: how the end of the user's turn is found (nil: server VAD after `silenceMs`). Semantic VAD waits for the
    /// user to finish what they're saying, so a pause mid-sentence doesn't send half of it.
    nonisolated(unsafe) public static var turnDetection: PyValue?

    nonisolated(unsafe) public static var connector: LiveWsConnector = { req in
        let ws = try URLSessionLiveWs(req)
        try await ws.waitOpen()   // Murmur: a refused or silent handshake says so instead of hanging
        return ws
    }

    /// `bytes.decode("utf-8")`, with Python's UnicodeDecodeError text.
    public static func utf8Decode(_ b: [UInt8]) throws -> String {
        var i = 0
        func cont(_ j: Int, _ lo: UInt8 = 0x80, _ hi: UInt8 = 0xBF) -> Bool { j < b.count && b[j] >= lo && b[j] <= hi }
        while i < b.count {
            let c = b[i]
            var need = 0, lo: UInt8 = 0x80, hi: UInt8 = 0xBF
            switch c {
            case 0x00...0x7F: i += 1; continue
            case 0xC2...0xDF: need = 1
            case 0xE0: need = 2; lo = 0xA0
            case 0xED: need = 2; hi = 0x9F
            case 0xE1...0xEF: need = 2
            case 0xF0: need = 3; lo = 0x90
            case 0xF4: need = 3; hi = 0x8F
            case 0xF1...0xF3: need = 3
            default:
                throw PyException("UnicodeDecodeError", String(format: "'utf-8' codec can't decode byte 0x%02x in position %d: invalid start byte", c, i))
            }
            var ok = 0
            while ok < need, cont(i + 1 + ok, ok == 0 ? lo : 0x80, ok == 0 ? hi : 0xBF) { ok += 1 }
            if ok == need { i += need + 1; continue }
            let (n, reason) = i + 1 + ok >= b.count ? (b.count - i, "unexpected end of data") : (ok + 1, "invalid continuation byte")
            let msg = n > 1
                ? "'utf-8' codec can't decode bytes in position \(i)-\(i + n - 1): \(reason)"
                : String(format: "'utf-8' codec can't decode byte 0x%02x in position %d: ", c, i) + reason
            throw PyException("UnicodeDecodeError", msg)
        }
        return String(decoding: b, as: UTF8.self)
    }

    /// `usage` of a `response.done` -> Usage.
    public static func usageFrom(_ u: PyValue) throws -> Usage {
        let empty = PyValue.dict(PyValueDict())
        let i = pyOr(try u.get("input_token_details"), empty)
        let o = pyOr(try u.get("output_token_details"), empty)
        func field(_ d: PyValue, _ k: String) throws -> Int { try STProvidersPyjson.int(pyOr(try d.get(k), .int(0))) }
        var out = Usage(try field(i, "text_tokens"), try field(i, "audio_tokens"), try field(i, "image_tokens"),
                        try field(o, "text_tokens"), try field(o, "audio_tokens"))
        if !i.truthy, let n = try u.get("input_tokens"), n.truthy { out.inText = try STProvidersPyjson.int(n) }
        if !o.truthy, let n = try u.get("output_tokens"), n.truthy { out.outText = try STProvidersPyjson.int(n) }
        return out
    }

    /// `base64.b64decode(v)` (not validating: characters outside the alphabet are skipped, padding is checked).
    public static func b64decode(_ v: PyValue) throws -> [UInt8] {
        guard case .str(let text) = v else {
            throw PyException("TypeError", "argument should be a bytes-like object or ASCII string, not '\(v.typeName)'")
        }
        guard STPy.isAscii(text) else {
            throw PyException("ValueError", "string argument should contain only ASCII characters")
        }
        func value(_ c: UInt8) -> UInt32? {
            switch c {
            case 65...90: return UInt32(c - 65)
            case 97...122: return UInt32(c - 97) + 26
            case 48...57: return UInt32(c - 48) + 52
            case 43: return 62
            case 47: return 63
            default: return nil
            }
        }
        var out: [UInt8] = []
        var quad: UInt32 = 0, left: UInt32 = 0, pads: UInt32 = 0, dataChars = 0
        for c in text.utf8 {
            if c == 61 {
                if quad >= 2 {
                    pads += 1
                    if quad + pads >= 4 { return out }
                }
                continue
            }
            guard let v = value(c) else { continue }
            dataChars += 1
            pads = 0
            switch quad {
            case 0: quad = 1; left = v
            case 1: quad = 2; out.append(UInt8((left << 2) | (v >> 4))); left = v & 0x0f
            case 2: quad = 3; out.append(UInt8(((left << 4) | (v >> 2)) & 0xff)); left = v & 0x03
            default: quad = 0; out.append(UInt8(((left << 6) | v) & 0xff)); left = 0
            }
        }
        switch quad {
        case 0: return out
        case 1:
            throw PyException("Error", "Invalid base64-encoded string: number of data characters (\(dataChars)) cannot be 1 more than a multiple of 4")
        default: throw PyException("Error", "Incorrect padding")
        }
    }

    /// `urllib.parse.quote_plus(text)`
    public static func quotePlus(_ text: String) -> String {
        var out = ""
        for b in text.utf8 {
            switch b {
            case 65...90, 97...122, 48...57, 95, 46, 45, 126: out.unicodeScalars.append(Unicode.Scalar(b))
            case 32: out += "+"
            default: out += String(format: "%%%02X", b)
            }
        }
        return out
    }

    /// A text field of an event as the LiveEvent carries it: a str as is, anything else as its `str()`.
    static func text(_ v: PyValue?, _ fallback: String = "") -> String {
        guard let v else { return fallback }
        return v.pyStr
    }

    static func toolItems(_ tools: [ToolSpec]) -> PyValue {
        .list(tools.map { t in
            ["type": "function", "name": .str(t.name), "description": .str(t.description),
             "parameters": STProvidersPyjson.from(.object(t.parameters))]
        })
    }
}

open class OpenAIRealtimeBackend: LiveBackend, @unchecked Sendable {
    open class var defaultMaxFps: Double { 0.5 }  // every image is a separate item billed on each reply
    open class var defaultAudioRate: Int { 24_000 }
    open class var defaultPrefersCrops: Bool { true }
    open class var vendor: String { "openai" }
    open class var functionCallEvent: String { "response.output_item.done" }

    public let model: String
    public let name: String
    let key: String
    public let baseUrl: String
    public let silenceMs: Int
    public let speak: Bool
    public let transcribe: String?
    /// This backend's connector (nil: the process's).
    public var connector: LiveWsConnector?

    let lock = NSLock()
    private var ws: LiveWsConnection?
    private let sendLock = STLiveAsyncLock()
    var images: [String] = []
    var cropsSinceFull = 0
    var seq = 0
    var _framesSent = 0
    var _prefersCrops: Bool
    public var keepImages = 2

    /// `OpenAIRealtimeBackend(model="gpt-realtime-2.1", api_key=, base_url="https://api.openai.com/v1", ...)`.
    /// Throws ProviderError without a key.
    public init(_ model: String = "gpt-realtime-2.1", apiKey: String?, baseUrl: String = "https://api.openai.com/v1",
                silenceMs: Int = 300, speak: Bool = false, transcribe: String? = "gpt-4o-mini-transcribe") throws
    {
        guard let apiKey, !apiKey.isEmpty else { throw ProviderError("no \(Self.vendor) API key") }
        self.model = model
        self.name = "\(Self.vendor)-realtime:\(model)"
        self.key = apiKey
        self.baseUrl = STPy.rstrip(baseUrl, "/")
        self.silenceMs = silenceMs
        self.speak = speak
        self.transcribe = transcribe.map { STLiveOpenAI.transcriptionModel ?? $0 }
        self._prefersCrops = Self.defaultPrefersCrops
    }

    func locked<T>(_ f: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return f()
    }

    public var maxFps: Double { Self.defaultMaxFps }
    public var audioRate: Int { Self.defaultAudioRate }
    public var prefersCrops: Bool { locked { _prefersCrops } }
    public var framesSent: Int { locked { _framesSent } }
    public var reconnects: Int { 0 }
    public var imageIds: [String] { locked { images } }

    /// Use this socket as the open connection (the Python tests assign `backend._ws`).
    public func setWs(_ ws: LiveWsConnection?) { locked { self.ws = ws } }

    open func url() -> String {
        STPy.replace1(baseUrl, "https://", "wss://") + "/realtime?model=" + STLiveOpenAI.quotePlus(model)
    }

    open func sessionUpdate(_ system: String, _ tools: [ToolSpec]) -> PyValue {
        var audioIn: PyValueDict = [
            "format": ["type": "audio/pcm", "rate": 24000],
            "turn_detection": STLiveOpenAI.turnDetection
                ?? ["type": "server_vad", "silence_duration_ms": .int(silenceMs), "create_response": true,
                    "interrupt_response": true],
        ]
        if let t = transcribe, !t.isEmpty {
            var tr: PyValueDict = ["model": .str(t)]
            // Murmur: how the user's words should be written (the transcript is what the user sees).
            if let hint = STLiveOpenAI.transcriptionPrompt, !hint.isEmpty { tr["prompt"] = .str(hint) }
            audioIn["transcription"] = .dict(tr)
        }
        let session: PyValue = [
            "type": "realtime", "instructions": .str(system), "output_modalities": [.str(speak ? "audio" : "text")],
            "audio": ["input": .dict(audioIn)], "tools": STLiveOpenAI.toolItems(tools), "tool_choice": "auto",
        ]
        return ["type": "session.update", "session": session]
    }

    public func connect(_ system: String, _ tools: [ToolSpec]) async throws {
        let url = url()
        let req = LiveWsRequest(url: url, headers: [("Authorization", "Bearer \(key)")], maxSize: 16 << 20,
                                proxy: STConfig.wsProxy(url))
        let ws = try await (connector ?? STLiveOpenAI.connector)(req)
        setWs(ws)
        try await send(sessionUpdate(system, tools))
        locked {
            images.removeAll()
            cropsSinceFull = 0
            _prefersCrops = false  // no full screen in the new conversation yet
        }
    }

    /// `_send(payload)`: one text frame, `json.dumps(payload)`.
    public func send(_ payload: PyValue) async throws {
        guard let ws = locked({ ws }) else { throw ProviderError("Realtime WebSocket is not connected") }
        await sendLock.lock()
        defer { sendLock.unlock() }
        try await ws.send(STDecideStructured.dumps(payload))
    }

    public func sendAudio(_ pcm: [UInt8], _ rate: Int) async throws {
        let audio = Data(try STLiveBase.resamplePcm16(pcm, rate, Self.defaultAudioRate)).base64EncodedString()
        try await send(["type": "input_audio_buffer.append", "audio": .str(audio)])
    }

    public func imageContent(_ frame: Frame) -> PyValue {
        ["type": "input_image", "image_url": .str("data:\(frame.mime);base64,\(frame.b64())")]
    }

    open func sendFrame(_ frame: Frame, _ note: String) async throws -> Bool {
        let crop = frame.meta["crop"] != nil
        let itemId: String? = locked {
            if crop && (images.isEmpty || !_prefersCrops) { return nil }
            seq += 1
            return "img_" + String(format: "%06d", seq)
        }
        guard let itemId else { return false }
        var content: [PyValue] = [imageContent(frame)]
        if !note.isEmpty { content.insert(["type": "input_text", "text": .str(note)], at: 0) }
        try await send(["type": "conversation.item.create",
                        "item": ["id": .str(itemId), "type": "message", "role": "user", "content": .list(content)]])
        // Crops are relative to the previous update. Keep the whole chain from its full screen, then replace it with
        // a fresh full screen.
        let rebase = locked { cropsSinceFull > 0 && !crop }
        while true {
            let victim: (Int, String)? = locked {
                if images.isEmpty || !(rebase || images.count >= keepImages) { return nil }
                let i = rebase ? images.count - 1 : 0  // retire dependent crops before their base
                return (i, images[i])
            }
            guard let (i, id) = victim else { break }
            try await send(["type": "conversation.item.delete", "item_id": .str(id)])
            _ = locked { images.remove(at: i) }
        }
        locked {
            images.append(itemId)
            cropsSinceFull = crop ? cropsSinceFull + 1 : 0
            _prefersCrops = cropsSinceFull + 1 < keepImages
            _framesSent += 1
        }
        return true
    }

    public func sendText(_ text: String) async throws {
        try await send(["type": "conversation.item.create",
                        "item": ["type": "message", "role": "user", "content": [["type": "input_text", "text": .str(text)]]]])
        try await send(["type": "response.create"])
    }

    public func sendToolResult(_ callId: String, _ name: String, _ result: PyValue) async throws {
        try await send(["type": "conversation.item.create",
                        "item": ["type": "function_call_output", "call_id": .str(callId),
                                 "output": .str(STDecideStructured.dumps(result))]])
        try await send(["type": "response.create"])
    }

    /// One server message -> the events it yields, in order; `out` keeps those made before an exception.
    public func parseEvent(_ ev: PyValue, into out: inout [LiveEvent]) throws {
        let empty = PyValue.dict(PyValueDict())
        let type = try ev.get("type")
        let kind = type == nil ? "" : (type?.string ?? "\u{0}not a str")
        switch kind {
        case "response.output_text.delta", "response.output_audio_transcript.delta":
            out.append(LiveEvent("transcript_out", text: STLiveOpenAI.text(try ev.get("delta"))))
        case "response.output_audio.delta":
            out.append(LiveEvent("audio_out", audio: try STLiveOpenAI.b64decode(try ev.get("delta") ?? .str(""))))
        case "conversation.item.input_audio_transcription.delta":
            out.append(LiveEvent("transcript_in", text: STLiveOpenAI.text(try ev.get("delta"))))
        case "conversation.item.input_audio_transcription.completed":
            out.append(LiveEvent("transcript_in", text: STLiveOpenAI.text(try ev.get("transcript")), final: true))
        case "input_audio_buffer.speech_started":
            out.append(LiveEvent("activity", active: true))
        case "input_audio_buffer.speech_stopped":
            out.append(LiveEvent("activity", active: false))
        case Self.functionCallEvent:
            var call = ev
            if kind == "response.output_item.done" {
                // The argument stream can end even when the call is interrupted.
                call = pyOr(try ev.get("item"), empty)
                guard (try call.get("type"))?.string == "function_call",
                      (try call.get("status"))?.string == "completed" else { return }
            }
            let raw = pyOr(try call.get("arguments"), .str("{}"))
            let args: PyValue
            guard case .str(let text) = raw else {
                throw PyException("TypeError", "the JSON object must be str, bytes or bytearray, not \(raw.typeName)")
            }
            do {
                args = try STProvidersPyjson.loads(text)
            } catch let e as PyJSONDecodeError where !e.recursion {
                args = ["_raw": (try call.get("arguments")) ?? .none]
            }
            out.append(LiveEvent("tool_call", callId: STLiveOpenAI.text(try call.get("call_id")),
                                 name: STLiveOpenAI.text(try call.get("name")), args: args))
        case "response.done":
            let resp = pyOr(try ev.get("response"), empty)
            if (try resp.get("status"))?.string == "cancelled" { out.append(LiveEvent("interrupted")) }
            if let u = try resp.get("usage"), u.truthy {
                out.append(LiveEvent("usage", usage: try STLiveOpenAI.usageFrom(u)))
            }
            out.append(LiveEvent("turn_complete"))
        case "error":
            let err = pyOr(try ev.get("error"), empty)
            let code = try err.get("code")
            let pick = (code?.truthy ?? false) ? code! : pyOr(try err.get("message"), .str("error"))
            out.append(LiveEvent("error", text: pick.pyStr))
        default:
            break
        }
    }

    public func events() -> AsyncThrowingStream<LiveEvent, Error> {
        var pending: [LiveEvent] = []
        var failure: Error?
        var finished = false
        return AsyncThrowingStream(unfolding: { [self] in
            while true {
                if !pending.isEmpty { return pending.removeFirst() }
                if let f = failure { failure = nil; finished = true; throw f }
                if finished { return nil }
                guard let ws = locked({ ws }) else {
                    finished = true
                    throw PyException("AttributeError", "'NoneType' object has no attribute 'recv'")
                }
                let text: String
                do {
                    text = try await ws.recv()
                } catch let c as LiveWsClosed {
                    pending = [LiveEvent("error", text: "closed (\(c.code))"), LiveEvent("closed")]
                    finished = true
                    continue
                }
                var out: [LiveEvent] = []
                do {
                    try parseEvent(try STProvidersPyjson.loads(text), into: &out)
                } catch {
                    failure = error
                }
                pending = out
            }
        })
    }

    public func close() async throws {
        let ws = locked { () -> LiveWsConnection? in
            let w = self.ws
            self.ws = nil
            return w
        }
        await ws?.close()
    }

    /// `create(model, config, **kw)`
    public static func create(_ model: String, apiKey: String?, baseUrl: String?, silenceMs: Int = 300)
        throws -> OpenAIRealtimeBackend
    {
        try OpenAIRealtimeBackend(model.isEmpty ? "gpt-realtime-2.1" : model, apiKey: apiKey,
                                  baseUrl: (baseUrl ?? "").isEmpty ? "https://api.openai.com/v1" : baseUrl!,
                                  silenceMs: silenceMs)
    }
}

extension STPy {
    /// `s.replace(old, new, 1)`
    static func replace1(_ s: String, _ old: String, _ new: String) -> String {
        guard let r = s.range(of: old, options: .literal) else { return s }
        return s.replacingCharacters(in: r, with: new)
    }
}
