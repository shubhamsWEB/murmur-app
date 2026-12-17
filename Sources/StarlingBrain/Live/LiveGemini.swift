// Port of starling/live/gemini.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): Gemini Live backend for the always-on session (default: gemini-4-live).
//
// Audio and video go in through `realtimeInput`, function calls come back as `toolCall` and are answered with
// `toolResponse`. Built on `providers.gemini_live.GeminiLiveSession`, which handles the 1 fps video cap, context
// window compression (past the 2-minute audio+video cap) and session resumption (past the 10-minute socket cap and the
// 120 s idle close).
//
// The session is the `GeminiLiveSessionAPI` protocol (the calls this backend makes on GeminiLiveSession). By default
// it is providers/gemini_live.py's port, `GeminiLiveSession` (`STGeminiLive.makeSession`); `STLiveGemini.sessionFactory`
// (or the backend's `factory`) puts another in its place (tests, an app's own transport).

import Foundation
import StarlingCore

/// `LiveSessionConfig(...)` as this backend fills it.
public struct GeminiLiveOptions: Equatable, Sendable {
    public var inputAudioTranscription: Bool
    public var silenceDurationMs: Int?
    public var proactiveVideo: Bool
    public var thinkingLevel: String?
    public var mediaResolution: String?
    public var maxReconnects: Int
}

/// What `GeminiLiveSession(...)` is built with.
public struct GeminiSessionParams: Sendable {
    public var model: String
    public var apiKey: String
    public var baseUrl: String
    public var config: GeminiLiveOptions
    public var systemInstruction: String
    public var tools: [ToolSpec]
}

/// The calls the backend makes on `providers.gemini_live.GeminiLiveSession`.
public protocol GeminiLiveSessionAPI: AnyObject, Sendable {
    func connect() async throws
    /// `session.state.reconnect_count`
    var reconnectCount: Int { get }
    /// `session.last_send_at`
    var lastSendAt: Double? { get }
    /// `session._clock()`
    func clock() -> Double
    func sendAudio(_ pcm: [UInt8], sampleRate: Int) async throws
    func sendFrame(_ frame: Frame, wait: Bool) async throws -> Bool
    func sendText(_ text: String) async throws
    func sendToolResponse(_ responses: [PyValue]) async throws
    /// The next server message (a dict); throws ProviderError when the session is over.
    func recvMessage() async throws -> PyValue
    func close() async throws
}

/// Module-level names of starling/live/gemini.py.
public enum STLiveGemini {
    public static let defaultBaseUrl = "https://generativelanguage.googleapis.com/v1beta"
    /// How Gemini Live sessions are made (nil: `STGeminiLive.makeSession`, providers/gemini_live.py's session).
    nonisolated(unsafe) public static var sessionFactory: (@Sendable (GeminiSessionParams) -> GeminiLiveSessionAPI)?

    /// `for x in v` for items that must be dicts: a str's characters and a dict's keys raise on `.get`.
    static func items(_ v: PyValue) throws -> [PyValue] {
        switch v {
        case .list(let l): return l
        case .str, .dict: throw PyException("AttributeError", "'str' object has no attribute 'get'")
        default: throw PyException("TypeError", "'\(v.typeName)' object is not iterable")
        }
    }

    /// `usageMetadata` -> Usage. Each turn bills the whole context window.
    public static func usageFrom(_ meta: PyValue) throws -> Usage {
        var u = Usage()
        func n(_ d: PyValue) throws -> Int { try STProvidersPyjson.int(pyOr(try d.get("tokenCount"), .int(0))) }
        for d in try items(pyOr(try meta.get("promptTokensDetails"), .list([]))) {
            let c = try n(d)
            switch (try d.get("modality"))?.string {
            case "AUDIO": u.inAudio += c
            case "IMAGE", "VIDEO": u.inImage += c
            default: u.inText += c
            }
        }
        if !((try meta.get("promptTokensDetails"))?.truthy ?? false) {
            u.inText += try STProvidersPyjson.int(pyOr(try meta.get("promptTokenCount"), .int(0)))
        }
        for d in try items(pyOr(try meta.get("responseTokensDetails"), .list([]))) {
            let c = try n(d)
            if (try d.get("modality"))?.string == "AUDIO" { u.outAudio += c } else { u.outText += c }
        }
        if !((try meta.get("responseTokensDetails"))?.truthy ?? false) {
            u.outText += try STProvidersPyjson.int(pyOr(try meta.get("responseTokenCount"), .int(0)))
        }
        u.outText += try STProvidersPyjson.int(pyOr(try meta.get("thoughtsTokenCount"), .int(0)))
        return u
    }

    /// One server message -> its events, in order; `out` keeps those made before an exception.
    public static func parse(_ msg: PyValue, into out: inout [LiveEvent]) throws {
        guard case .dict(let m) = msg else { throw PyException.noAttribute(msg, "get") }
        if let err = m["error"] {
            let status = try err.get("status")
            let pick = (status?.truthy ?? false) ? status! : pyOr(try err.get("code"), .str("error"))
            out.append(LiveEvent("error", text: pick.pyStr))
            return
        }
        if case .dict? = m["toolCall"], let call = m["toolCall"] {
            for fc in try items(pyOr(try call.get("functionCalls"), .list([]))) {
                let id = (try fc.get("id")).map(\.pyStr) ?? ""
                out.append(LiveEvent("tool_call", callId: id, name: STLiveOpenAI.text(try fc.get("name")),
                                     args: pyOr(try fc.get("args"), .dict(PyValueDict()))))
            }
        }
        var cancel = m["toolCallCancellation"]
        if !(cancel?.truthy ?? false) { cancel = m["tool_call_cancellation"] }
        if case .dict? = cancel, let c = cancel {
            let ids = try pyOr(try c.get("ids"), .list([])).iter().map(\.pyStr)
            if !ids.isEmpty { out.append(LiveEvent("tool_cancel", args: ["ids": .list(ids.map { .str($0) })])) }
        }
        if case .dict? = m["voiceActivity"], let va = m["voiceActivity"] {
            out.append(LiveEvent("activity", active: (try va.get("type"))?.string == "ACTIVITY_START"))
        }
        if case .dict? = m["serverContent"], let sc = m["serverContent"] {
            if case .dict? = try sc.get("inputTranscription"), let tx = try sc.get("inputTranscription"),
               (try tx.get("text"))?.truthy ?? false
            {
                out.append(LiveEvent("transcript_in", text: STLiveOpenAI.text(try tx.get("text")),
                                     final: (try tx.get("finished"))?.truthy ?? false))
            }
            // Text riding on the interrupted message is the tail of the reply just cut off. LiveAgent clears its reply
            // on "interrupted", so yielding that tail after it would open the next reply with it. Display only: audio
            // is left as it was.
            let interrupted = (try sc.get("interrupted"))?.truthy ?? false
            if interrupted { out.append(LiveEvent("interrupted")) }
            if case .dict? = try sc.get("modelTurn"), let turn = try sc.get("modelTurn") {
                let parts = pyOr(try turn.get("parts"), .list([]))
                var list: [PyValue] = []
                switch parts {
                case .list(let l): list = l
                case .str, .dict: list = []  // characters and keys are never dicts
                default: throw PyException("TypeError", "'\(parts.typeName)' object is not iterable")
                }
                for part in list {
                    guard case .dict = part else { continue }
                    if (try part.get("thought"))?.truthy ?? false { continue }
                    if case .dict? = try part.get("inlineData"), let inline = try part.get("inlineData"),
                       let data = try inline.get("data"), data.truthy
                    {
                        out.append(LiveEvent("audio_out", audio: try STLiveOpenAI.b64decode(data)))
                    }
                    if (try part.get("text"))?.truthy ?? false, !interrupted {
                        out.append(LiveEvent("transcript_out", text: STLiveOpenAI.text(try part.get("text"))))
                    }
                }
            }
            if case .dict? = try sc.get("outputTranscription"), let o = try sc.get("outputTranscription"),
               (try o.get("text"))?.truthy ?? false, !interrupted
            {
                out.append(LiveEvent("transcript_out", text: STLiveOpenAI.text(try o.get("text"))))
            }
            if (try sc.get("turnComplete"))?.truthy ?? false, (try sc.get("interactionStatus"))?.string != "IN_PROGRESS" {
                out.append(LiveEvent("turn_complete"))
            }
        }
        if case .dict? = m["usageMetadata"], let meta = m["usageMetadata"] {
            out.append(LiveEvent("usage", usage: try usageFrom(meta)))
        }
    }

    /// `create(model, config, **kw)`
    public static func create(_ model: String, apiKey: String?, baseUrl: String?, silenceMs: Int? = 300) throws
        -> GeminiLiveBackend
    {
        try GeminiLiveBackend(model.isEmpty ? "gemini-4-live" : model, apiKey: apiKey,
                              baseUrl: (baseUrl ?? "").isEmpty ? defaultBaseUrl : baseUrl!, silenceMs: silenceMs)
    }
}

public final class GeminiLiveBackend: LiveBackend, @unchecked Sendable {
    public let maxFps = 1.0
    /// native rate; the API also resamples other rates
    public let audioRate = 16_000
    /// frames are a video stream: keep them whole
    public let prefersCrops = false
    public let model: String
    public let name: String
    let key: String
    public let baseUrl: String
    public let config: GeminiLiveOptions
    /// This backend's factory (nil: the process's).
    public var factory: (@Sendable (GeminiSessionParams) -> GeminiLiveSessionAPI)?
    private let lock = NSLock()
    private var _session: GeminiLiveSessionAPI?
    private var _framesSent = 0

    public init(_ model: String = "gemini-4-live", apiKey: String?, baseUrl: String = STLiveGemini.defaultBaseUrl,
                silenceMs: Int? = 300, proactiveVideo: Bool = false, thinkingLevel: String? = nil,
                mediaResolution: String? = "MEDIA_RESOLUTION_LOW") throws
    {
        guard let apiKey, !apiKey.isEmpty else { throw ProviderError("no Gemini API key (set GEMINI_API_KEY)") }
        self.model = STPy.removePrefix(model, "models/")
        self.name = "gemini-live:\(self.model)"
        self.key = apiKey
        self.baseUrl = baseUrl
        self.config = GeminiLiveOptions(inputAudioTranscription: true, silenceDurationMs: silenceMs,
                                        proactiveVideo: proactiveVideo, thinkingLevel: thinkingLevel,
                                        mediaResolution: mediaResolution, maxReconnects: 1_000_000)
    }

    /// The session (the Python tests assign `backend.session`).
    public var session: GeminiLiveSessionAPI? {
        get { lock.lock(); defer { lock.unlock() }; return _session }
        set { lock.lock(); _session = newValue; lock.unlock() }
    }

    private func need(_ attr: String) throws -> GeminiLiveSessionAPI {
        guard let s = session else { throw PyException("AttributeError", "'NoneType' object has no attribute '\(attr)'") }
        return s
    }

    public var framesSent: Int { lock.lock(); defer { lock.unlock() }; return _framesSent }

    private func bumpFrames() {
        lock.lock()
        _framesSent += 1
        lock.unlock()
    }
    public var reconnects: Int { session?.reconnectCount ?? 0 }
    public var idleS: Double {
        guard let s = session, let at = s.lastSendAt else { return 0.0 }
        return s.clock() - at
    }

    public func connect(_ system: String, _ tools: [ToolSpec]) async throws {
        // The backend's factory, else the app's, else providers/gemini_live.py's session (as the Python always uses).
        let make = factory ?? STLiveGemini.sessionFactory ?? STGeminiLive.makeSession
        let s = make(GeminiSessionParams(model: model, apiKey: key, baseUrl: baseUrl, config: config,
                                         systemInstruction: system, tools: tools))
        session = s
        try await s.connect()
    }

    public func sendAudio(_ pcm: [UInt8], _ rate: Int) async throws {
        let chunk = try STLiveBase.resamplePcm16(pcm, rate, audioRate)
        try await need("send_audio").sendAudio(chunk, sampleRate: audioRate)
    }

    public func sendFrame(_ frame: Frame, _ note: String) async throws -> Bool {
        let ok = try await need("send_frame").sendFrame(frame, wait: false)
        if ok { bumpFrames() }
        return ok
    }

    public func sendText(_ text: String) async throws { try await need("send_text").sendText(text) }

    public func sendToolResult(_ callId: String, _ name: String, _ result: PyValue) async throws {
        try await need("send_tool_response").sendToolResponse([["id": .str(callId), "name": .str(name), "response": result]])
    }

    public func events() -> AsyncThrowingStream<LiveEvent, Error> {
        var pending: [LiveEvent] = []
        var failure: Error?
        var finished = false
        let s = session
        return AsyncThrowingStream(unfolding: {
            while true {
                if !pending.isEmpty { return pending.removeFirst() }
                if let f = failure { failure = nil; finished = true; throw f }
                if finished { return nil }
                guard let s else {
                    finished = true
                    throw PyException("AttributeError", "'NoneType' object has no attribute 'recv_message'")
                }
                let msg: PyValue
                do {
                    msg = try await s.recvMessage()
                } catch let e as STPyError where e.pyTypeName == "ProviderError" {
                    pending = [LiveEvent("error", text: e.pyMessage), LiveEvent("closed")]
                    finished = true
                    continue
                }
                var out: [LiveEvent] = []
                do { try STLiveGemini.parse(msg, into: &out) } catch { failure = error }
                pending = out
            }
        })
    }

    public func close() async throws {
        try await session?.close()
    }
}
