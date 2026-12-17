// Port of starling/providers/gemini_live.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): Google Gemini Live API provider (bidirectional WebSocket).
//
// Streams raw 16 kHz mono PCM16LE mic audio chunks and change-gated JPEG screen frames (strictly capped at <= 1 fps)
// over `BidiGenerateContent`, yields text deltas as they arrive (via `outputAudioTranscription` for native-audio models
// like `gemini-4-live`, plus any non-thought text parts), supports VAD and explicit client barge-in cancellation, and
// configures both `contextWindowCompression` and `sessionResumption` so audio+video sessions survive past the 2-minute
// uncompressed limit and 10-minute socket lifetime.
//
// Port notes: the socket is a `LiveWsConnection` opened by the session's `connector` (default: `STLiveOpenAI.connector`,
// URLSession's WebSocket task). The clock and the sleep are properties (the Python tests pass a clock and patch
// `asyncio.sleep`); the timeouts on the socket are real time, as asyncio's. Messages are written as `json.dumps` writes
// them. `GeminiLiveSession` adopts `GeminiLiveSessionAPI`, so `STLiveGemini`'s backend uses it by default.

import Foundation
import StarlingCore

/// Configuration for a Gemini Live API session.
public struct LiveSessionConfig: Equatable, Sendable {
    public var responseModalities: [String] = ["AUDIO"]
    public var outputAudioTranscription = true
    public var inputAudioTranscription = false
    public var audioSampleRate = STGeminiLive.defaultAudioSampleRate
    public var maxFps = STGeminiLive.maxVideoFps
    /// Context window compression keeps audio+video sessions running past 2 min.
    public var enableContextCompression = true
    public var compressionTriggerTokens: Int?
    public var compressionTargetTokens: Int?
    /// Session resumption carries state across ~10 min WebSocket rotations.
    public var enableSessionResumption = true
    /// Barge-in: START_OF_ACTIVITY_INTERRUPTS cancels generation when user speaks.
    public var activityHandling = "START_OF_ACTIVITY_INTERRUPTS"
    public var disableAutomaticVad = false
    public var silenceDurationMs: Int?
    public var prefixPaddingMs: Int?
    public var turnCoverage: String?
    public var mediaResolution: String?
    public var thinkingLevel: String?
    public var proactiveVideo = false
    public var maxReconnects = 3
    public var recvTimeoutS = STGeminiLive.defaultRecvTimeoutS

    public init() {}

    public var clampedMinFrameInterval: Double {
        let fps = min(max(maxFps, 0.05), STGeminiLive.maxVideoFps)
        return 1.0 / fps
    }
}

/// Observable session state for resumption, GoAway, and barge-in tracking.
public struct LiveSessionState: Equatable, Sendable {
    public var resumptionHandle: String?
    public var resumptionHandleAt: Double?
    public var resumable = false
    public var goAwayReceived = false
    public var goAwayTimeLeft: String?
    public var reconnectCount = 0
    public var interruptedCount = 0
    public var framesSent = 0
    public var framesDroppedRateLimit = 0
    public var audioBytesSent = 0
    public var cancelledToolIds: [String] = []

    public init() {}

    public func validHandle(_ now: Double) -> String? {
        guard let h = resumptionHandle, !h.isEmpty, let at = resumptionHandleAt else { return nil }
        if now - at >= STGeminiLive.resumptionHandleTtlS { return nil }
        return h
    }

    /// `dataclasses.asdict(state)`
    public var value: PyValue {
        [
            "resumption_handle": resumptionHandle.map { .str($0) } ?? .none,
            "resumption_handle_at": resumptionHandleAt.map { .float($0) } ?? .none,
            "resumable": .bool(resumable), "go_away_received": .bool(goAwayReceived),
            "go_away_time_left": goAwayTimeLeft.map { .str($0) } ?? .none, "reconnect_count": .int(reconnectCount),
            "interrupted_count": .int(interruptedCount), "frames_sent": .int(framesSent),
            "frames_dropped_rate_limit": .int(framesDroppedRateLimit), "audio_bytes_sent": .int(audioBytesSent),
            "cancelled_tool_ids": .list(cancelledToolIds.map { .str($0) }),
        ]
    }
}

/// A `LiveSessionState` shared by a provider and the sessions it opens (`persist_resumption`).
public final class LiveSessionStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var state = LiveSessionState()

    public init() {}

    public var value: LiveSessionState { lock.lock(); defer { lock.unlock() }; return state }

    @discardableResult
    public func update<T>(_ f: (inout LiveSessionState) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return f(&state)
    }
}

/// Module-level names of starling/providers/gemini_live.py.
public enum STGeminiLive {
    public static let defaultModel = "gemini-4-live"
    public static let defaultBaseUrl = "https://generativelanguage.googleapis.com/v1beta"
    public static let defaultAudioSampleRate = 16_000
    public static let maxVideoFps = 1.0
    /// 2 hours per Gemini Live API docs
    public static let resumptionHandleTtlS = 2.0 * 60 * 60
    public static let defaultRecvTimeoutS = 60.0
    /// websockets' default `max_size` (the Python passes none).
    public static let maxMessage = 1 << 20

    /// Build the BidiGenerateContent WebSocket URL from a Gemini REST base URL.
    public static func buildWsUrl(_ baseUrl: String = defaultBaseUrl) -> String {
        let parsed = try? STPy.urlsplit(baseUrl.isEmpty ? defaultBaseUrl : baseUrl)
        let scheme = parsed?.scheme ?? "", netloc = parsed?.netloc ?? "", path = parsed?.path ?? ""
        if (scheme == "ws" || scheme == "wss") && path.contains("BidiGenerateContent") { return baseUrl }
        let wsScheme = (scheme == "http" || scheme == "ws") ? "ws" : "wss"
        let host = netloc.isEmpty ? "generativelanguage.googleapis.com" : netloc
        let segments = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let version = segments.first.flatMap { $0.hasPrefix("v") ? $0 : nil } ?? "v1beta"
        return "\(wsScheme)://\(host)/ws/google.ai.generativelanguage.\(version).GenerativeService.BidiGenerateContent"
    }

    /// `_decode_ws_message(raw)` for a text frame (a binary one is decoded as UTF-8 by the socket first).
    public static func decodeWsMessage(_ raw: String) throws -> PyValueDict {
        guard case .dict(let d) = try STProvidersPyjson.loads(raw) else {
            throw ProviderError("Gemini Live sent a non-object WebSocket payload")
        }
        return d
    }

    /// Construct the initial `BidiGenerateContentSetup` client message.
    public static func buildSetupMessage(_ model: String, _ cfg: LiveSessionConfig, systemInstruction: String = "",
                                         tools: [ToolSpec] = [], maxTokens: Int? = nil,
                                         resumptionHandle: String? = nil) -> PyValue {
        let modelResource = model.hasPrefix("models/") ? model : "models/\(model)"
        var gen: PyValueDict = ["responseModalities": .list(cfg.responseModalities.map { .str($0) })]
        if let n = maxTokens, n > 0 { gen["maxOutputTokens"] = .int(n) }
        if let r = cfg.mediaResolution, !r.isEmpty { gen["mediaResolution"] = .str(r) }
        if let t = cfg.thinkingLevel, !t.isEmpty { gen["thinkingConfig"] = ["thinkingLevel": .str(t)] }
        var setup: PyValueDict = ["model": .str(modelResource), "generationConfig": .dict(gen)]
        if !systemInstruction.isEmpty { setup["systemInstruction"] = ["parts": [["text": .str(systemInstruction)]]] }
        if !tools.isEmpty {
            // Deeper thinking on gemini-4-live (LOW/MEDIUM/HIGH) requires NON_BLOCKING declarations.
            let level = cfg.thinkingLevel.map { STPy.strip($0).uppercased() } ?? ""
            let nonBlocking = ["LOW", "MEDIUM", "HIGH"].contains(level)
            let decls: [PyValue] = tools.map { t in
                var d: PyValueDict = ["name": .str(t.name), "description": .str(t.description)]
                let params = STProvidersPyjson.from(.object(t.parameters))
                if params.truthy { d["parameters"] = params }
                if nonBlocking { d["behavior"] = "NON_BLOCKING" }
                return .dict(d)
            }
            setup["tools"] = [["functionDeclarations": .list(decls)]]
        }
        if cfg.outputAudioTranscription { setup["outputAudioTranscription"] = .dict(PyValueDict()) }
        if cfg.inputAudioTranscription { setup["inputAudioTranscription"] = .dict(PyValueDict()) }
        // Realtime input & barge-in configuration.
        var rt: PyValueDict = ["activityHandling": .str(cfg.activityHandling)]
        var aad = PyValueDict()
        if cfg.disableAutomaticVad { aad["disabled"] = true }
        if let ms = cfg.silenceDurationMs { aad["silenceDurationMs"] = .int(ms) }
        if let ms = cfg.prefixPaddingMs { aad["prefixPaddingMs"] = .int(ms) }
        if !aad.isEmpty { rt["automaticActivityDetection"] = .dict(aad) }
        if let t = cfg.turnCoverage, !t.isEmpty { rt["turnCoverage"] = .str(t) }
        setup["realtimeInputConfig"] = .dict(rt)
        if cfg.enableContextCompression {
            var sliding = PyValueDict()
            if let n = cfg.compressionTargetTokens { sliding["targetTokens"] = .str(String(n)) }
            var comp: PyValueDict = ["slidingWindow": .dict(sliding)]
            if let n = cfg.compressionTriggerTokens { comp["triggerTokens"] = .str(String(n)) }
            setup["contextWindowCompression"] = .dict(comp)
        }
        if cfg.enableSessionResumption {
            var resumption = PyValueDict()
            if let h = resumptionHandle, !h.isEmpty { resumption["handle"] = .str(h) }
            setup["sessionResumption"] = .dict(resumption)
        }
        if cfg.proactiveVideo { setup["proactivity"] = ["proactiveAudio": true, "proactiveVideo": true] }
        return ["setup": .dict(setup)]
    }

    /// How `GeminiLiveBackend` makes its session when the app sets no factory: a `GeminiLiveSession` with the
    /// backend's options.
    public static func makeSession(_ p: GeminiSessionParams) -> GeminiLiveSessionAPI {
        var cfg = LiveSessionConfig()
        cfg.inputAudioTranscription = p.config.inputAudioTranscription
        cfg.silenceDurationMs = p.config.silenceDurationMs
        cfg.proactiveVideo = p.config.proactiveVideo
        cfg.thinkingLevel = p.config.thinkingLevel
        cfg.mediaResolution = p.config.mediaResolution
        cfg.maxReconnects = p.config.maxReconnects
        return GeminiLiveSession(model: p.model, apiKey: p.apiKey, baseUrl: p.baseUrl, config: cfg,
                                 systemInstruction: p.systemInstruction, tools: p.tools)
    }

    /// `x or y` of two dict lookups.
    static func either(_ d: PyValueDict, _ a: String, _ b: String) -> PyValue? {
        if let v = d[a], v.truthy { return v }
        return d[b]
    }

    /// `err.get("status") or err.get("code") or "unknown"`, as str.
    static func status(_ err: PyValue) throws -> String {
        guard case .dict(let e) = err else { throw PyException.noAttribute(err, "get") }
        if let v = e["status"], v.truthy { return v.pyStr }
        if let v = e["code"], v.truthy { return v.pyStr }
        return "unknown"
    }
}

/// `asyncio.Event`
final class GeminiLiveEvent: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    private var waiters: [Int: @Sendable () -> Void] = [:]
    private var next = 0

    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return flag }

    func set() {
        lock.lock()
        flag = true
        let w = waiters
        waiters = [:]
        lock.unlock()
        for f in w.values { f() }
    }

    func clear() { lock.lock(); flag = false; lock.unlock() }

    /// Run `f` when the event is set (now, if it is); the id removes it.
    func onSet(_ f: @escaping @Sendable () -> Void) -> Int? {
        lock.lock()
        if flag { lock.unlock(); f(); return nil }
        next += 1
        let id = next
        waiters[id] = f
        lock.unlock()
        return id
    }

    func remove(_ id: Int?) {
        guard let id else { return }
        lock.lock(); waiters[id] = nil; lock.unlock()
    }
}

/// Managed persistent Gemini Live WebSocket session with 1 fps cap, barge-in cancel, context compression, and
/// automatic session resumption.
public final class GeminiLiveSession: GeminiLiveSessionAPI, @unchecked Sendable {
    public typealias Clock = @Sendable () -> Double
    public typealias Sleep = @Sendable (Double) async -> Void

    public let model: String
    private let key: String
    public let baseUrl: String
    public let config: LiveSessionConfig
    public let systemInstruction: String
    public let tools: [ToolSpec]
    public let maxTokens: Int?
    public let stateBox: LiveSessionStateBox
    let onAudio: (@Sendable ([UInt8]) -> Void)?
    let onInputTranscription: (@Sendable (String) -> Void)?
    let onInterrupt: (@Sendable () -> Void)?
    let clockFn: Clock
    let sleep: Sleep
    let connector: LiveWsConnector?

    private let lock = NSLock()
    private var ws: LiveWsConnection?
    private var lastFrameAt: Double?
    private var closed = false
    private var lastSend: Double?
    private let sendLock = STLiveAsyncLock()
    let cancelEvent = GeminiLiveEvent()

    public init(model: String, apiKey: String, baseUrl: String = STGeminiLive.defaultBaseUrl,
                config: LiveSessionConfig = LiveSessionConfig(), systemInstruction: String = "", tools: [ToolSpec] = [],
                maxTokens: Int? = nil, state: LiveSessionStateBox? = nil,
                onAudio: (@Sendable ([UInt8]) -> Void)? = nil,
                onInputTranscription: (@Sendable (String) -> Void)? = nil,
                onInterrupt: (@Sendable () -> Void)? = nil, clock: Clock? = nil, sleep: Sleep? = nil,
                connector: LiveWsConnector? = nil) {
        self.model = model.hasPrefix("models/") ? String(model.dropFirst(7)) : model
        key = apiKey
        let base = baseUrl.isEmpty ? STGeminiLive.defaultBaseUrl : baseUrl
        self.baseUrl = STPy.rstrip(base, "/")
        self.config = config
        self.systemInstruction = systemInstruction
        self.tools = tools
        self.maxTokens = maxTokens
        stateBox = state ?? LiveSessionStateBox()
        self.onAudio = onAudio
        self.onInputTranscription = onInputTranscription
        self.onInterrupt = onInterrupt
        clockFn = clock ?? { STClock.monotonic() }
        self.sleep = sleep ?? { s in await STLiveAsync.sleep(s) }
        self.connector = connector
    }

    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    public var state: LiveSessionState { stateBox.value }
    public func clock() -> Double { clockFn() }
    public var lastSendAt: Double? { locked { lastSend } }
    public var reconnectCount: Int { state.reconnectCount }
    /// Whether a socket is open (`session._ws is not None`).
    public var connected: Bool { locked { ws != nil } }
    var isClosed: Bool { locked { closed } }

    private func validHandle() -> String? { state.validHandle(clock()) }

    public func connect() async throws { try await connect(timing: nil) }

    /// Open the WebSocket, send `setup`, and wait for `setupComplete`.
    public func connect(timing: TimingCell?) async throws {
        locked { closed = false }
        let url = STGeminiLive.buildWsUrl(baseUrl)
        let req = LiveWsRequest(url: url, headers: [("x-goog-api-key", key)], maxSize: STGeminiLive.maxMessage,
                                proxy: STConfig.wsProxy(url))
        let socket = try await (connector ?? STLiveOpenAI.connector)(req)
        locked { ws = socket }
        do {
            timing?.markHeaders()
            let setup = STGeminiLive.buildSetupMessage(model, config, systemInstruction: systemInstruction,
                                                       tools: tools, maxTokens: maxTokens,
                                                       resumptionHandle: validHandle())
            try await sendJson(setup)
            try await awaitSetupComplete()
        } catch {
            // A socket that never finished setup is closed, not left in self._ws.
            await close()
            throw error
        }
    }

    func wsClosedError(_ c: LiveWsClosed) -> ProviderError {
        let reason = STRedact.redact(STPy.strip(c.reason), extra: [key])
        let detail = reason.isEmpty ? "code=\(c.code)" : "code=\(c.code), reason=\(reason)"
        return ProviderError("Gemini Live WebSocket closed (\(detail))")
    }

    private enum Received: @unchecked Sendable {
        case msg(String), closed(LiveWsClosed), failed(Error), timeout, cancelled
    }

    /// `ws.recv()` raced against a timeout and (in a turn) the cancel event.
    private func receive(_ socket: LiveWsConnection, timeout: Double, cancellable: Bool) async -> Received {
        let once = STLiveOnce<Received>()
        let work = Task {
            do { once.resume(.msg(try await socket.recv())) } catch let c as LiveWsClosed {
                once.resume(.closed(c))
            } catch { once.resume(.failed(error)) }
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1e9))
            if !Task.isCancelled { once.resume(.timeout) }
        }
        let id = cancellable ? cancelEvent.onSet { once.resume(.cancelled) } : nil
        let r = await withTaskCancellationHandler { await once.wait() } onCancel: { once.resume(.cancelled) }
        timer.cancel()
        cancelEvent.remove(id)
        if case .msg = r {} else { work.cancel() }
        return r
    }

    private func awaitSetupComplete() async throws {
        let deadline = clock() + config.recvTimeoutS
        while true {
            let remaining = deadline - clock()
            if remaining <= 0 { throw ProviderError("Gemini Live setup timed out") }
            guard let socket = locked({ ws }) else {
                throw PyException("AttributeError", "'NoneType' object has no attribute 'recv'")
            }
            let raw: String
            switch await receive(socket, timeout: remaining, cancellable: false) {
            case .msg(let m): raw = m
            case .timeout, .cancelled: throw ProviderError("Gemini Live setup timed out")
            case .closed(let c): throw wsClosedError(c)
            case .failed(let e): throw e
            }
            let msg = try STGeminiLive.decodeWsMessage(raw)
            handleControlFields(msg)
            if let err = msg["error"] {
                throw ProviderError("Gemini Live setup error: \(STRedact.redact(try STGeminiLive.status(err), extra: [key]))")
            }
            if msg["setupComplete"] != nil || msg["setup_complete"] != nil { return }
        }
    }

    public func close() async {
        let socket: LiveWsConnection? = locked {
            closed = true
            defer { ws = nil }
            return ws
        }
        await socket?.close()
    }

    /// Reconnect using the latest valid session resumption handle.
    public func reconnect(timing: TimingCell? = nil) async throws -> Bool {
        if !config.enableSessionResumption { return false }
        if state.reconnectCount >= config.maxReconnects { return false }
        if validHandle() == nil { return false }
        await close()
        stateBox.update { $0.reconnectCount += 1; $0.goAwayReceived = false }
        try await connect(timing: timing)
        return true
    }

    private func sendJson(_ payload: PyValue) async throws {
        if locked({ ws == nil && !closed }) {
            // A socket rotation (goAway or drop) is in progress: wait for it.
            for _ in 0..<50 {
                await sleep(0.1)
                if locked({ ws != nil || closed }) { break }
            }
        }
        guard let socket = locked({ ws }) else { throw ProviderError("Gemini Live WebSocket is not connected") }
        let text = STDecideStructured.dumps(payload)
        await sendLock.lock()
        do { try await socket.send(text) } catch { sendLock.unlock(); throw error }
        sendLock.unlock()
        let now = clock()
        locked { lastSend = now }
    }

    /// Answer `toolCall.functionCalls` (each: id, name, response).
    public func sendToolResponse(_ responses: [PyValue]) async throws {
        try await sendJson(["toolResponse": ["functionResponses": .list(responses)]])
    }

    /// Next server message for an always-on session (no turn boundaries). Reconnects with the saved resumption handle
    /// when the socket drops, and rotates proactively after `goAway` so the 10-minute socket cap never ends the
    /// session.
    public func recvMessage() async throws -> PyValue {
        while true {
            if state.goAwayReceived, validHandle() != nil, !(await rotate()) {
                throw ProviderError("Gemini Live WebSocket rotation failed")
            }
            guard let socket = locked({ ws }) else { throw ProviderError("Gemini Live WebSocket is not connected") }
            let raw: String
            do {
                raw = try await socket.recv()
            } catch let c as LiveWsClosed {
                if !isClosed, validHandle() != nil, await rotate() { continue }
                throw wsClosedError(c)
            }
            let msg = try STGeminiLive.decodeWsMessage(raw)
            handleControlFields(msg)
            return .dict(msg)
        }
    }

    /// Open a new socket with the resumption handle (no reconnect budget).
    private func rotate() async -> Bool {
        let socket: LiveWsConnection? = locked { defer { ws = nil }; return ws }
        await socket?.close()
        stateBox.update { $0.reconnectCount += 1; $0.goAwayReceived = false }
        do { try await connect(timing: nil); return true } catch { return false }
    }

    public func sendAudio(_ pcm: [UInt8], sampleRate: Int) async throws { try await sendAudio(pcm, rate: sampleRate) }

    /// Send one raw 16-bit little-endian mono PCM audio chunk (`sample_rate` nil or 0: the config's).
    public func sendAudio(_ pcm: [UInt8], rate: Int?) async throws {
        if pcm.isEmpty { return }
        let r = (rate ?? 0) != 0 ? rate! : config.audioSampleRate
        stateBox.update { $0.audioBytesSent += pcm.count }
        try await sendJson(["realtimeInput": ["audio": ["mimeType": .str("audio/pcm;rate=\(r)"),
                                                         "data": .str(Data(pcm).base64EncodedString())]]])
    }

    /// Flush cached server audio at end of utterance or mic pause.
    public func sendAudioEnd() async throws {
        try await sendJson(["realtimeInput": ["audioStreamEnd": true]])
    }

    /// Send a JPEG screen frame, enforcing Gemini Live's <= 1 fps cap: true if sent, false if dropped by the cap.
    /// With `wait`, sleeps until the next slot instead of dropping.
    public func sendFrame(_ frame: Frame, wait: Bool) async throws -> Bool {
        let minInterval = config.clampedMinFrameInterval
        var now = clock()
        if let last = locked({ lastFrameAt }) {
            let elapsed = now - last
            if elapsed < minInterval {
                if !wait {
                    stateBox.update { $0.framesDroppedRateLimit += 1 }
                    return false
                }
                await sleep(minInterval - elapsed)
                now = clock()
            }
        }
        let at = now
        locked { lastFrameAt = at }
        stateBox.update { $0.framesSent += 1 }
        try await sendJson(["realtimeInput": ["video": ["mimeType": .str(frame.mime), "data": .str(frame.b64())]]])
        return true
    }

    /// Send realtime text input.
    public func sendText(_ text: String) async throws {
        if text.isEmpty { return }
        try await sendJson(["realtimeInput": ["text": .str(text)]])
    }

    /// Send structured conversation turns via `clientContent`.
    public func sendClientContent(_ messages: [Message], turnComplete: Bool = true) async throws {
        let turns: [PyValue] = messages.filter { $0.role != "system" }.map { m in
            ["role": .str(m.role == "assistant" ? "model" : "user"), "parts": [["text": .str(m.content)]]]
        }
        if turns.isEmpty && !turnComplete { return }
        try await sendJson(["clientContent": ["turns": .list(turns), "turnComplete": .bool(turnComplete)]])
    }

    /// Barge-in cancel: stop yielding the active turn and interrupt server generation.
    public func cancel() async {
        cancelEvent.set()
        onInterrupt?()
        if locked({ ws != nil && !closed }) {
            // Per BidiGenerateContentClientContent docs, a clientContent message interrupts any in-flight model
            // generation.
            let msg: PyValue = config.disableAutomaticVad
                ? ["realtimeInput": ["activityStart": .dict(PyValueDict())]]
                : ["clientContent": ["turns": .list([]), "turnComplete": false]]
            try? await sendJson(msg)
        }
    }

    public func resetCancel() { cancelEvent.clear() }

    func handleControlFields(_ msg: PyValueDict) {
        let now = clock()
        stateBox.update { st in
            if case .dict(let update)? = STGeminiLive.either(msg, "sessionResumptionUpdate", "session_resumption_update") {
                st.resumable = update["resumable"]?.truthy ?? false
                if case .str(let h)? = STGeminiLive.either(update, "newHandle", "new_handle"), !h.isEmpty {
                    st.resumptionHandle = h
                    st.resumptionHandleAt = now
                }
            }
            if case .dict(let goAway)? = STGeminiLive.either(msg, "goAway", "go_away") {
                st.goAwayReceived = true
                if let tl = STGeminiLive.either(goAway, "timeLeft", "time_left"), tl != .none {
                    st.goAwayTimeLeft = tl.pyStr
                }
            }
            if case .dict(let cancel)? = STGeminiLive.either(msg, "toolCallCancellation", "tool_call_cancellation"),
               case .list(let ids)? = cancel["ids"]
            {
                st.cancelledToolIds += ids.map(\.pyStr)
            }
        }
    }

    /// What a turn has made and not yet handed over.
    private final class Turn: @unchecked Sendable {
        var pending: [String] = []
        var finished = false
        var started = false
        var error: Error?
    }

    /// Yield text deltas for the active model turn until complete or cancelled. Automatically reconnects with the
    /// saved session resumption handle if the server rotates the WebSocket (`goAway` or connection drop).
    public func receiveTurn(timing: TimingCell? = nil) -> AsyncThrowingStream<String, Error> {
        let turn = Turn()
        return AsyncThrowingStream(unfolding: { [self] in
            while true {
                if !turn.pending.isEmpty { return turn.pending.removeFirst() }
                if let e = turn.error { turn.error = nil; turn.finished = true; throw e }
                if turn.finished { return nil }
                if !turn.started {
                    turn.started = true
                    cancelEvent.clear()
                }
                do { try await turnStep(timing, turn) } catch { turn.error = error }
            }
        })
    }

    /// One pass of the Python's `while True` in receive_turn.
    private func turnStep(_ timing: TimingCell?, _ turn: Turn) async throws {
        if cancelEvent.isSet { turn.finished = true; return }
        guard let socket = locked({ ws }) else {
            throw PyException("AttributeError", "'NoneType' object has no attribute 'recv'")
        }
        let raw: String
        switch await receive(socket, timeout: config.recvTimeoutS, cancellable: true) {
        case .cancelled: turn.finished = true; return
        case .timeout: throw ProviderError("Gemini Live receive timed out")
        case .closed(let c):
            if try await reconnect(timing: timing) { return }
            throw wsClosedError(c)
        case .failed(let e): throw e
        case .msg(let m): raw = m
        }
        let msg = try STGeminiLive.decodeWsMessage(raw)
        handleControlFields(msg)
        if let err = msg["error"] { throw ProviderError("Gemini Live error: \(try STGeminiLive.status(err))") }
        if case .dict(let usage)? = STGeminiLive.either(msg, "usageMetadata", "usage_metadata"), let timing {
            if let v = usage["promptTokenCount"], v != .none { timing.setInputTokens(STProvidersBase.tokens(v)) }
            if let v = usage["responseTokenCount"], v != .none { timing.setOutputTokens(STProvidersBase.tokens(v)) }
        }
        guard case .dict(let sc)? = STGeminiLive.either(msg, "serverContent", "server_content") else {
            // Reconnect proactively on GoAway if we are between turns and have a handle.
            let st = state
            if st.goAwayReceived && st.resumable && validHandle() != nil { _ = try await reconnect(timing: timing) }
            return
        }
        if case .dict(let tx)? = STGeminiLive.either(sc, "inputTranscription", "input_transcription"),
           case .str(let text)? = tx["text"], !text.isEmpty
        {
            onInputTranscription?(text)
        }
        if sc["interrupted"]?.truthy ?? false {
            stateBox.update { $0.interruptedCount += 1 }
            onInterrupt?()
            // Generation was cancelled by barge-in; stop yielding the interrupted turn.
            turn.finished = true
            return
        }
        if case .dict(let mt)? = STGeminiLive.either(sc, "modelTurn", "model_turn") {
            var parts: [PyValue] = []
            switch mt["parts"] {
            case nil, .str?, .dict?: parts = []
            case .list(let l)?: parts = l
            case let other?: throw PyException("TypeError", "'\(other.typeName)' object is not iterable")
            }
            for case .dict(let part) in parts {
                if part["thought"]?.truthy ?? false { continue }
                if case .dict(let inline)? = STGeminiLive.either(part, "inlineData", "inline_data"), let onAudio,
                   let data = inline["data"], case .str(let b) = data, !b.isEmpty
                {
                    onAudio(try STLiveOpenAI.b64decode(data))
                }
                if case .str(let text)? = part["text"], !text.isEmpty {
                    timing?.markToken()
                    turn.pending.append(text)
                }
            }
        }
        if case .dict(let out)? = STGeminiLive.either(sc, "outputTranscription", "output_transcription"),
           case .str(let text)? = out["text"], !text.isEmpty
        {
            timing?.markToken()
            turn.pending.append(text)
        }
        let complete = STGeminiLive.either(sc, "turnComplete", "turn_complete")?.truthy ?? false
        let inProgress = STGeminiLive.either(sc, "interactionStatus", "interaction_status") == .str("IN_PROGRESS")
        if complete && !inProgress {
            timing?.markDone()
            turn.finished = true
        }
    }
}

/// `Provider` adapter for the Gemini Live API (WebSocket).
public final class GeminiLiveProvider: Provider, @unchecked Sendable {
    public let model: String
    public let name: String
    private let key: String?
    public let baseUrl: String
    public var config = LiveSessionConfig()
    public var persistResumption = true
    public var onAudio: (@Sendable ([UInt8]) -> Void)?
    public var onInputTranscription: (@Sendable (String) -> Void)?
    public var onInterrupt: (@Sendable () -> Void)?
    public var clock: GeminiLiveSession.Clock = { STClock.monotonic() }
    public var sleep: GeminiLiveSession.Sleep = { s in await STLiveAsync.sleep(s) }
    public var connector: LiveWsConnector?
    public let stateBox = LiveSessionStateBox()
    public let timingCell = TimingCell()
    private let lock = NSLock()
    private var active: GeminiLiveSession?

    public init(model: String = STGeminiLive.defaultModel, apiKey: String?, baseUrl: String = STGeminiLive.defaultBaseUrl) {
        let m = model.isEmpty ? STGeminiLive.defaultModel : model
        self.model = m.hasPrefix("models/") ? String(m.dropFirst(7)) : m
        name = "gemini-live:\(self.model)"
        key = (apiKey?.isEmpty ?? true) ? nil : apiKey
        self.baseUrl = STPy.rstrip(baseUrl.isEmpty ? STGeminiLive.defaultBaseUrl : baseUrl, "/")
    }

    /// `create(model, config)`
    public static func create(_ model: String, _ config: Config) throws -> GeminiLiveProvider {
        GeminiLiveProvider(model: model, apiKey: STProvidersBase.apiKey(config, "gemini"), baseUrl: try config.baseUrl("gemini"))
    }

    public var supportsImages: Bool { true }
    public var supportsAudioIn: Bool { true }
    /// Gemini models point on a 0-1000 grid.
    public var coordinateSpace: String? { STCommands.NORM1000 }
    public var timing: StreamTiming? { timingCell.timing }
    public var state: LiveSessionState { stateBox.value }

    /// Create a persistent `GeminiLiveSession`.
    public func openSession(systemInstruction: String = "", tools: [ToolSpec] = [], maxTokens: Int? = nil) throws
        -> GeminiLiveSession
    {
        guard let key else { throw ProviderError("no Gemini API key (set GEMINI_API_KEY)") }
        return GeminiLiveSession(model: model, apiKey: key, baseUrl: baseUrl, config: config,
                                 systemInstruction: systemInstruction, tools: tools, maxTokens: maxTokens,
                                 state: persistResumption ? stateBox : LiveSessionStateBox(), onAudio: onAudio,
                                 onInputTranscription: onInputTranscription, onInterrupt: onInterrupt, clock: clock,
                                 sleep: sleep, connector: connector)
    }

    /// Cancel the currently active `stream()` turn (barge-in).
    public func cancel() async {
        let s = lock.withLock { active }
        await s?.cancel()
    }

    public func stream(_ messages: [Message], images: [Frame], tools: [ToolSpec], maxTokens: Int)
        -> AsyncThrowingStream<StreamChunk, Error>
    {
        streamLive(messages, images: images, tools: tools, maxTokens: maxTokens)
    }

    /// Run one Live turn: send screen frames (<= 1 fps), messages, and optional mic PCM audio chunks, yielding text
    /// deltas as soon as they arrive.
    public func streamLive(_ messages: [Message], images: [Frame] = [], tools: [ToolSpec] = [], maxTokens: Int = 800,
                           audio: AsyncStream<[UInt8]>? = nil, frames: AsyncStream<Frame>? = nil,
                           paceImages: Bool? = nil) -> AsyncThrowingStream<StreamChunk, Error>
    {
        AsyncThrowingStream { cont in
            let task = Task {
                do {
                    try await self.body(messages, images, tools, maxTokens, audio, frames, paceImages) {
                        cont.yield(.text($0))
                    }
                    cont.finish()
                } catch {
                    cont.finish(throwing: error)
                }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    private func body(_ messages: [Message], _ images: [Frame], _ tools: [ToolSpec], _ maxTokens: Int,
                      _ audio: AsyncStream<[UInt8]>?, _ frames: AsyncStream<Frame>?, _ paceImages: Bool?,
                      _ yield: (String) -> Void) async throws
    {
        guard key != nil else { throw ProviderError("no Gemini API key (set GEMINI_API_KEY)") }
        timingCell.reset()
        let system = messages.filter { $0.role == "system" && !$0.content.isEmpty }.map(\.content).joined(separator: "\n\n")
        let nonSystem = messages.filter { $0.role != "system" }
        let session = try openSession(systemInstruction: system, tools: tools, maxTokens: maxTokens)
        lock.withLock { active = session }
        var frameTask: Task<Void, Never>?
        var failure: Error?
        do {
            try await session.connect(timing: timingCell)
            // Planner prompts reference images by position. Wait for each slot unless that would delay live audio or
            // video.
            let pace = paceImages ?? (audio == nil && frames == nil)
            for frame in images { _ = try await session.sendFrame(frame, wait: pace) }
            // Stream concurrent live screen frames if caller supplied a stream.
            if let frames {
                frameTask = Task {
                    for await f in frames {
                        if Task.isCancelled { return }
                        do { _ = try await session.sendFrame(f, wait: false) } catch { return }
                    }
                }
                await Task.yield()
            }
            // Stream mic PCM audio chunks if provided.
            if let audio {
                if !nonSystem.isEmpty { try await session.sendClientContent(nonSystem, turnComplete: false) }
                var sentAudio = false
                for await chunk in audio where !chunk.isEmpty {
                    sentAudio = true
                    try await session.sendAudio(chunk, rate: nil)
                }
                if sentAudio {
                    try await session.sendAudioEnd()
                } else if !nonSystem.isEmpty {
                    try await session.sendClientContent([], turnComplete: true)
                }
            } else if !nonSystem.isEmpty {
                try await session.sendClientContent(nonSystem, turnComplete: true)
            } else {
                try await session.sendText("Describe what is on screen and suggest the next step.")
            }
            for try await delta in session.receiveTurn(timing: timingCell) { yield(delta) }
        } catch {
            failure = error
        }
        if let frameTask {
            frameTask.cancel()
            _ = await frameTask.value
        }
        lock.withLock { active = nil }
        await session.close()
        if let failure { throw failure }
    }
}
