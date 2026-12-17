// Tests for Providers/GeminiLive.swift (starling/providers/gemini_live.py, Starling @ e369e3e, MIT) held to
// tests/fixtures/gemini_live.json (docs/starling-port/recorders/gemini_live.py): the WebSocket URL, every setup message,
// message decoding, GeminiLiveSession over scripted sockets (each call's result or error, every frame sent, the
// connects, the closes, the state, the timing and the callbacks) and GeminiLiveProvider.stream. Then the Gemini Live
// tests of tests/test_gemini_providers.py.

import Foundation
import XCTest
@testable import StarlingBrain

// MARK: - scripted sockets

/// The recorder's FakeWS: `{"msg"}` / `{"bytes"}` items are received, `{"close": [code, reason]}` raises
/// ConnectionClosed (no code: 1006), `{"block"}` and an empty script block until cancelled.
final class GLScriptWs: LiveWsConnection, @unchecked Sendable {
    let lock = NSLock()
    let index: Int
    var items: [PyValue]
    var sent: [String] = []
    let net: GLNet

    init(_ index: Int, _ items: [PyValue], _ net: GLNet) {
        self.index = index
        self.items = items
        self.net = net
    }

    func send(_ text: String) async throws { lock.withLock { sent.append(text) } }

    func recv() async throws -> String {
        let item: PyValue? = lock.withLock { items.isEmpty ? nil : items.removeFirst() }
        if let item {
            if let m = (try? item.get("msg")) ?? nil ?? ((try? item.get("bytes")) ?? nil) { return m.text }
            if let c = (try? item.get("close")) ?? nil {
                throw LiveWsClosed(c[0].intValue ?? 1006, reason: c[1].text)
            }
        }
        while !Task.isCancelled { try? await Task.sleep(nanoseconds: 5_000_000) }
        throw CancellationError()
    }

    func close() async { net.lock.withLock { net.log.append(["closed", .int(index)]) } }
}

final class GLNet: @unchecked Sendable {
    let lock = NSLock()
    var scripts: [PyValue]
    var sockets: [GLScriptWs] = []
    var connects: [LiveWsRequest] = []
    var log: [PyValue] = []

    init(_ scripts: PyValue) { self.scripts = scripts.list }

    var connector: LiveWsConnector {
        { [self] req in
            let script: PyValue = lock.withLock {
                connects.append(req)
                return scripts.isEmpty ? ["items": .list([])] : scripts.removeFirst()
            }
            if let e = (try? script.get("connect_error")) ?? nil { throw PyException("OSError", e.text) }
            return lock.withLock {
                let ws = GLScriptWs(sockets.count, script["items"].list, self)
                sockets.append(ws)
                return ws
            }
        }
    }

    var sent: [[String]] { lock.withLock { sockets.map { s in s.lock.withLock { s.sent } } } }
    var closes: [PyValue] { lock.withLock { log } }

    func assertConnects(_ want: PyValue, _ ctx: String, file: StaticString = #filePath, line: UInt = #line) {
        let got = lock.withLock { connects }
        XCTAssertEqual(got.count, want.list.count, "\(ctx): connects", file: file, line: line)
        for (g, w) in zip(got, want.list) {
            XCTAssertEqual(g.url, w["url"].text, ctx, file: file, line: line)
            var headers = PyValueDict()
            for (k, v) in g.headers { headers[k] = .str(v) }
            liveAssertSame(.dict(headers), w["headers"], "\(ctx): headers", file: file, line: line)
            XCTAssertEqual(g.proxy.map { PyValue.bool($0) } ?? .none, w["proxy"], "\(ctx): proxy", file: file, line: line)
            XCTAssertEqual(g.url.hasPrefix("wss://"), w["tls"].boolValue, "\(ctx): tls", file: file, line: line)
            XCTAssertEqual(g.maxSize, STGeminiLive.maxMessage, file: file, line: line)
        }
    }
}

/// A clock the sleeps move (the recorder patches `asyncio.sleep`).
final class GLClock: @unchecked Sendable {
    let lock = NSLock()
    var t: Double
    init(_ t: Double) { self.t = t }
    var now: Double { lock.withLock { t } }
    func advance(_ dt: Double) { lock.withLock { t += dt } }
    var clock: GeminiLiveSession.Clock { { [self] in now } }
    var sleep: GeminiLiveSession.Sleep { { [self] dt in advance(dt); await Task.yield() } }
}

final class GLCallbacks: @unchecked Sendable {
    let lock = NSLock()
    var log: [PyValue] = []
    var all: [PyValue] { lock.withLock { log } }
    var onAudio: @Sendable ([UInt8]) -> Void { { [self] b in lock.withLock { log.append(["audio", .str(Data(b).base64EncodedString())]) } } }
    var onText: @Sendable (String) -> Void { { [self] t in lock.withLock { log.append(["input", .str(t)]) } } }
    var onInterrupt: @Sendable () -> Void { { [self] in lock.withLock { log.append(["interrupt"]) } } }
}

func glTools(_ name: String) -> [ToolSpec] {
    func obj(_ s: String) -> STPyDict {
        if case .object(let d) = try! STPy.jsonLoads(s) { return d }
        fatalError(s)
    }
    switch name {
    case "one": return [ToolSpec(name: "act", description: "Execute an action")]
    case "params":
        return [
            ToolSpec(name: "act", description: "Run lines",
                     parameters: obj(#"{"type": "object", "properties": {"lines": {"type": "array"}}, "required": ["lines"]}"#)),
            ToolSpec(name: "find", description: "Find", parameters: obj(#"{"type": "object"}"#)),
        ]
    default: return []
    }
}

func glNumber(_ v: PyValue) -> Double? {
    switch v {
    case .int(let i): return Double(i)
    case .float(let f): return f
    default: return nil
    }
}

/// `LiveSessionConfig(**kw)`
func glConfig(_ kw: PyValue) -> LiveSessionConfig {
    var c = LiveSessionConfig()
    guard case .dict(let d) = kw else { return c }
    for (k, v) in d.items {
        switch k {
        case "response_modalities": c.responseModalities = v.list.map(\.text)
        case "output_audio_transcription": c.outputAudioTranscription = v.boolValue!
        case "input_audio_transcription": c.inputAudioTranscription = v.boolValue!
        case "audio_sample_rate": c.audioSampleRate = v.intValue!
        case "max_fps": c.maxFps = glNumber(v)!
        case "enable_context_compression": c.enableContextCompression = v.boolValue!
        case "compression_trigger_tokens": c.compressionTriggerTokens = v.intValue
        case "compression_target_tokens": c.compressionTargetTokens = v.intValue
        case "enable_session_resumption": c.enableSessionResumption = v.boolValue!
        case "activity_handling": c.activityHandling = v.text
        case "disable_automatic_vad": c.disableAutomaticVad = v.boolValue!
        case "silence_duration_ms": c.silenceDurationMs = v.intValue
        case "prefix_padding_ms": c.prefixPaddingMs = v.intValue
        case "turn_coverage": c.turnCoverage = v.string
        case "media_resolution": c.mediaResolution = v.string
        case "thinking_level": c.thinkingLevel = v.string
        case "proactive_video": c.proactiveVideo = v.boolValue!
        case "max_reconnects": c.maxReconnects = v.intValue!
        case "recv_timeout_s": c.recvTimeoutS = glNumber(v)!
        default: XCTFail("config field \(k)")
        }
    }
    return c
}

func glBytes(_ v: PyValue) -> [UInt8] { [UInt8](Data(base64Encoded: v.text) ?? Data()) }

func glTiming(_ t: TimingCell) -> PyValue {
    let v = t.timing
    return [v.inputTokens.map { .int($0) } ?? .none, v.outputTokens.map { .int($0) } ?? .none,
            .bool(v.firstTokenAt != nil), .bool(v.doneAt != nil), .bool(v.headersAt != nil)]
}

func glAssertFrames(_ got: [[String]], _ want: PyValue, _ ctx: String, file: StaticString = #filePath, line: UInt = #line) {
    let w = want.list.map { $0.list.map(\.text) }
    XCTAssertEqual(got, w, ctx, file: file, line: line)
}

final class GeminiLiveTests: XCTestCase {
    var fx: PyValue {
        if let c = Self.cached { return c }
        let f = try! ProvidersFixtures.load("gemini_live")
        Self.cached = f
        return f
    }

    nonisolated(unsafe) static var cached: PyValue?

    func testConstsAndConfigDefaults() {
        let c = fx["consts"]
        XCTAssertEqual(c["default_model"].text, STGeminiLive.defaultModel)
        XCTAssertEqual(c["default_base_url"].text, STGeminiLive.defaultBaseUrl)
        XCTAssertEqual(c["rate"].intValue, STGeminiLive.defaultAudioSampleRate)
        XCTAssertEqual(glNumber(c["max_video_fps"]), STGeminiLive.maxVideoFps)
        XCTAssertEqual(glNumber(c["ttl"]), STGeminiLive.resumptionHandleTtlS)
        XCTAssertEqual(glNumber(c["recv_timeout"]), STGeminiLive.defaultRecvTimeoutS)
        XCTAssertEqual(glConfig(c["config_defaults"]), LiveSessionConfig())
    }

    func testWsUrls() {
        let cases = fx["urls"].list
        XCTAssertEqual(cases.count, 18)
        for c in cases { XCTAssertEqual(STGeminiLive.buildWsUrl(c["base"].text), c["out"].text, c["base"].text) }
    }

    func testSetupMessages() {
        let cases = fx["setups"].list
        XCTAssertEqual(cases.count, 300)
        for c in cases {
            let msg = STGeminiLive.buildSetupMessage(c["model"].text, glConfig(c["config"]), systemInstruction: c["system"].text,
                                                     tools: glTools(c["tools"].text), maxTokens: c["max_tokens"].intValue,
                                                     resumptionHandle: c["handle"].string)
            XCTAssertEqual(STDecideStructured.dumps(msg), c["out"].text)
        }
    }

    func testDecodes() {
        for c in fx["decodes"].list {
            var got: PyValue
            do {
                let raw: String
                if case .str(let s) = c["raw"] { raw = s } else { raw = try STLiveOpenAI.utf8Decode(glBytes(c["raw"]["b64"])) }
                got = ["out": .str(STDecideStructured.dumps(.dict(try STGeminiLive.decodeWsMessage(raw))))]
            } catch {
                got = liveErrValue(error)
            }
            var want = c.dict!
            want["raw"] = nil
            liveAssertSame(got, .dict(want), STDecideStructured.dumps(c))
        }
    }

    func runOp(_ s: GeminiLiveSession, _ clock: GLClock, _ op: PyValue, _ timing: TimingCell) async -> PyValue {
        do {
            switch op[0].text {
            case "connect": try await s.connect(timing: timing)
            case "recv":
                guard let m = await STLiveAsync.race(timeout: 2, { () -> Result<PyValue, Error> in
                    do { return .success(try await s.recvMessage()) } catch { return .failure(error) }
                }) else { return ["error": "TimeoutError", "message": ""] }
                return ["out": .str(STDecideStructured.dumps(try m.get()))]
            case "audio": try await s.sendAudio(glBytes(op[1]), rate: op[2].intValue)
            case "audio_end": try await s.sendAudioEnd()
            case "frame":
                return ["out": .bool(try await s.sendFrame(Frame(Data(glBytes(op[1])), 4, 4, 0.0), wait: op[2].boolValue!))]
            case "text": try await s.sendText(op[1].text)
            case "client_content":
                try await s.sendClientContent(op[1].list.map { Message(role: $0[0].text, content: $0[1].text) },
                                              turnComplete: op[2].boolValue!)
            case "tool_response": try await s.sendToolResponse(op[1].list)
            case "cancel": await s.cancel()
            case "reset_cancel": s.resetCancel()
            case "turn":
                let cancelAfterFirst = op[1].string == "cancel_after_first"
                var out: [PyValue] = []
                for try await d in s.receiveTurn(timing: timing) {
                    out.append(.str(d))
                    if cancelAfterFirst { await s.cancel() }
                }
                return ["out": .list(out)]
            case "reconnect": return ["out": .bool(try await s.reconnect())]
            case "close": await s.close()
            case "advance": clock.advance(glNumber(op[1])!)
            default: XCTFail(op[0].text)
            }
            return ["out": .none]
        } catch {
            return liveErrValue(error)
        }
    }

    func testSessionScenarios() async {
        let scenarios = fx["sessions"].list
        XCTAssertEqual(scenarios.count, 25)
        for sc in scenarios {
            let name = sc["name"].text
            let net = GLNet(sc["sockets"])
            let clock = GLClock(glNumber(sc["clock"]) ?? 100.0)
            let cb = GLCallbacks()
            let session = GeminiLiveSession(
                model: sc["model"].string ?? "gemini-4-live", apiKey: sc["key"].string ?? "k",
                baseUrl: sc["base_url"].string ?? STGeminiLive.defaultBaseUrl, config: glConfig(sc["config"]),
                systemInstruction: sc["system"].text, tools: glTools(sc["tools"].text), maxTokens: sc["max_tokens"].intValue,
                onAudio: cb.onAudio, onInputTranscription: cb.onText, onInterrupt: cb.onInterrupt, clock: clock.clock,
                sleep: clock.sleep, connector: net.connector)
            for want in sc["steps"].list {
                let op = want["op"]
                let timing = TimingCell()
                let got = await runOp(session, clock, op, timing)
                let ctx = "\(name): \(STDecideStructured.dumps(op))"
                for key in ["out", "error", "message"] where want.has(key) {
                    liveAssertSame(got[key], want[key], "\(ctx): \(key)")
                }
                XCTAssertEqual(got.has("error"), want.has("error"), "\(ctx): \(STDecideStructured.dumps(got))")
                liveAssertSame(session.state.value, want["state"], "\(ctx): state")
                XCTAssertEqual(session.connected, want["connected"].boolValue, "\(ctx): connected")
                liveAssertSame(session.lastSendAt.map { .float($0) } ?? .none, want["last_send_at"], "\(ctx): last_send_at")
                XCTAssertEqual(clock.now, glNumber(want["clock"]), "\(ctx): clock")
                liveAssertSame(glTiming(timing), want["timing"], "\(ctx): timing")
            }
            glAssertFrames(net.sent, sc["sent"], name)
            net.assertConnects(sc["connects"], name)
            liveAssertSame(.list(cb.all), sc["callbacks"], "\(name): callbacks")
            liveAssertSame(.list(net.closes), sc["closes"], "\(name): closes")
        }
    }

    func provider(_ net: GLNet, key: String?, clock: GLClock, model: String = "gemini-4-live") -> (GeminiLiveProvider, GLCallbacks) {
        let cb = GLCallbacks()
        let p = GeminiLiveProvider(model: model, apiKey: key)
        p.clock = clock.clock
        p.sleep = clock.sleep
        p.onAudio = cb.onAudio
        p.onInterrupt = cb.onInterrupt
        p.connector = net.connector
        return (p, cb)
    }

    func testProviderScenarios() async {
        let scenarios = fx["providers"].list
        XCTAssertEqual(scenarios.count, 11)
        for pc in scenarios {
            let name = pc["name"].text
            let net = GLNet(pc["sockets"])
            let key: String? = pc.has("key") ? pc["key"].string : "k"
            let (p, cb) = provider(net, key: key, clock: GLClock(glNumber(pc["clock"]) ?? 0.0),
                                   model: pc["model"].string ?? "gemini-4-live")
            let messages = pc["messages"].list.map { Message(role: $0[0].text, content: $0[1].text) }
            let images = pc["images"].list.map { Frame(Data(glBytes($0)), 4, 4, 0.0) }
            let audio: AsyncStream<[UInt8]>? = pc.has("audio") ? AsyncStream { c in
                for chunk in pc["audio"].list { c.yield(glBytes(chunk)) }
                c.finish()
            } : nil
            let frames: AsyncStream<Frame>? = pc.has("frames") ? AsyncStream { c in
                for f in pc["frames"].list { c.yield(Frame(Data(glBytes(f)), 2, 2, 0.0)) }
                c.finish()
            } : nil
            var out: [PyValue] = []
            var err: PyValue?
            do {
                for try await c in p.streamLive(messages, images: images, tools: glTools(pc["tools"].text),
                                                maxTokens: pc["max_tokens"].intValue ?? 800, audio: audio, frames: frames,
                                                paceImages: pc["pace_images"].boolValue) {
                    out.append(.str(c.text))
                }
            } catch {
                err = liveErrValue(error)
            }
            liveAssertSame(.list(out), pc["out"], "\(name): out")
            if let err {
                liveAssertSame(err["error"], pc["error"], name)
                liveAssertSame(err["message"], pc["message"], name)
            } else {
                XCTAssertFalse(pc.has("error"), name)
            }
            glAssertFrames(net.sent, pc["sent"], name)
            net.assertConnects(pc["connects"], name)
            liveAssertSame(.list(cb.all), pc["callbacks"], "\(name): callbacks")
            liveAssertSame(p.state.value, pc["state"], "\(name): state")
            let t = p.timing!
            liveAssertSame([t.inputTokens.map { .int($0) } ?? .none, t.outputTokens.map { .int($0) } ?? .none], pc["timing"],
                           "\(name): timing")
        }
    }

    // MARK: - tests/test_gemini_providers.py

    func items(_ msgs: [PyValue]) -> PyValue {
        ["items": .list(msgs.map { ["msg": .str(STDecideStructured.dumps($0))] })]
    }

    let setupComplete: PyValue = ["setupComplete": .dict(PyValueDict())]

    func testLiveWsUrlAndSetupPayload() throws {
        XCTAssertEqual(STGeminiLive.buildWsUrl("https://generativelanguage.googleapis.com/v1beta"),
                       "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")
        let custom = "wss://proxy.example/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        XCTAssertEqual(STGeminiLive.buildWsUrl(custom), custom)
        var cfg = LiveSessionConfig()
        cfg.compressionTriggerTokens = 7000
        cfg.compressionTargetTokens = 4000
        cfg.silenceDurationMs = 400
        cfg.proactiveVideo = true
        let msg = STGeminiLive.buildSetupMessage("gemini-4-live", cfg, systemInstruction: "Be brief.",
                                                 tools: [ToolSpec(name: "act", description: "Execute an action")],
                                                 maxTokens: 400, resumptionHandle: "resume-tok-1")
        let setup = msg["setup"]
        XCTAssertEqual(setup["model"].text, "models/gemini-4-live")
        XCTAssertEqual(setup["generationConfig"]["responseModalities"], ["AUDIO"])
        XCTAssertEqual(setup["generationConfig"]["maxOutputTokens"], .int(400))
        XCTAssertEqual(setup["contextWindowCompression"], ["slidingWindow": ["targetTokens": "4000"], "triggerTokens": "7000"])
        XCTAssertEqual(setup["sessionResumption"], ["handle": "resume-tok-1"])
        XCTAssertEqual(setup["realtimeInputConfig"]["automaticActivityDetection"]["silenceDurationMs"], .int(400))
        XCTAssertEqual(setup["proactivity"], ["proactiveAudio": true, "proactiveVideo": true])
        XCTAssertEqual(setup["tools"][0]["functionDeclarations"][0]["name"].text, "act")
    }

    func testLivePacesPlannerImagesBeforeThePrompt() async throws {
        for mode in ["planner", "unpaced", "live"] {
            let net = GLNet(.list([items([setupComplete, ["serverContent": ["turnComplete": true]]])]))
            let clock = GLClock(0.0)
            let (p, _) = provider(net, key: "k", clock: clock)
            let f1280 = Frame(Data("frame-1280".utf8), 1280, 800, 0.0), zoom = Frame(Data("zoom".utf8), 64, 48, 1.0)
            let prompt = "Image 2 shows inspect (0, 0, 16, 12)."
            let frames: AsyncStream<Frame>? = mode == "live" ? AsyncStream { c in
                c.yield(Frame(Data("frame-1440".utf8), 1440, 900, 0.0))
                c.finish()
            } : nil
            // The clock at each send.
            let times = GLCallbacks()
            let inner = net.connector
            p.connector = { req in
                let ws = try await inner(req)
                return GLTimedWs(ws, clock, times)
            }
            for try await _ in p.streamLive([Message(role: "user", content: prompt)], images: [f1280, zoom], frames: frames,
                                            paceImages: mode == "unpaced" ? false : nil) {}
            let sent = times.all
            let videos: [PyValue] = sent.dropFirst().dropLast().map { (m: PyValue) -> PyValue in
                .list([m[0], .str(String(decoding: glBytes(m[1]["realtimeInput"]["video"]["data"]), as: UTF8.self))])
            }
            var expected: [PyValue] = [[.float(0), "frame-1280"]]
            if mode == "planner" { expected.append([.float(1), "zoom"]) }
            liveAssertSame(.list(videos), .list(expected), mode)
            XCTAssertEqual(sent.last![1]["clientContent"]["turns"][0]["parts"], [["text": .str(prompt)]])
        }
    }

    func testLiveFrameRateCapAllowsAfterOneSecond() async throws {
        let net = GLNet(.list([items([setupComplete])]))
        let clock = GLClock(50.0)
        let (p, _) = provider(net, key: "k", clock: clock)
        let s = try p.openSession()
        try await s.connect()
        let f1280 = Frame(Data("a".utf8), 1280, 800, 0.0), f1440 = Frame(Data("b".utf8), 1440, 900, 0.0)
        let a = try await s.sendFrame(f1280, wait: false)
        clock.advance(0.4)
        let b = try await s.sendFrame(f1280, wait: false)
        clock.advance(0.6)
        let c = try await s.sendFrame(f1440, wait: false)
        XCTAssertEqual([a, b, c], [true, false, true])
        XCTAssertEqual(s.state.framesSent, 2)
        XCTAssertEqual(s.state.framesDroppedRateLimit, 1)
        await s.close()
    }

    func testLiveClientBargeInCancel() async throws {
        let ws = GLHeldWs()
        let p = GeminiLiveProvider(apiKey: "k")
        p.connector = { _ in ws }
        var out: [String] = []
        for try await d in p.stream([Message(role: "user", content: "talk")]) {
            out.append(d.text)
            await p.cancel()
        }
        XCTAssertEqual(out, ["Part 1 "])
        let sent = ws.lock.withLock { ws.sent }.map { try! STProvidersPyjson.loads($0) }
        XCTAssertTrue(sent.contains { $0["clientContent"]["turnComplete"] == .bool(false) })
    }

    func testLiveSessionResumptionOnGoawayAndSocketDrop() async throws {
        let net = GLNet(.list([
            ["items": .list([
                ["msg": .str(STDecideStructured.dumps(setupComplete))],
                ["msg": #"{"sessionResumptionUpdate": {"newHandle": "handle-v1", "resumable": true}}"#],
                ["msg": #"{"serverContent": {"outputTranscription": {"text": "Before drop. "}}}"#],
                ["msg": #"{"goAway": {"timeLeft": "45s"}}"#],
                ["close": [1000, "rotating"]],
            ])],
            items([setupComplete, ["sessionResumptionUpdate": ["newHandle": "handle-v2", "resumable": true]],
                   ["serverContent": ["outputTranscription": ["text": "After resume."], "turnComplete": true]]]),
        ]))
        let (p, _) = provider(net, key: "k", clock: GLClock(1000.0))
        var out: [String] = []
        for try await d in p.stream([Message(role: "user", content: "keep going")]) { out.append(d.text) }
        XCTAssertEqual(out, ["Before drop. ", "After resume."])
        XCTAssertEqual(p.state.reconnectCount, 1)
        XCTAssertEqual(p.state.resumptionHandle, "handle-v2")
        let sent = net.sent
        let setup1 = try STProvidersPyjson.loads(sent[0][0])["setup"], setup2 = try STProvidersPyjson.loads(sent[1][0])["setup"]
        XCTAssertEqual(setup1["sessionResumption"], .dict(PyValueDict()))
        XCTAssertEqual(setup2["sessionResumption"], ["handle": "handle-v1"])
        XCTAssertTrue(setup1["contextWindowCompression"].has("slidingWindow"))
        // Expired handles (> 2 hours) must not be reused.
        XCTAssertNil(p.state.validHandle(1000.0 + STGeminiLive.resumptionHandleTtlS + 1.0))
    }

    func testLiveSetupNonBlockingToolsForDeeperThinking() {
        let tools = [ToolSpec(name: "act", description: "Execute an action")]
        var low = LiveSessionConfig()
        low.thinkingLevel = "LOW"
        let a = STGeminiLive.buildSetupMessage("gemini-4-live", low, tools: tools)
        XCTAssertEqual(a["setup"]["generationConfig"]["thinkingConfig"], ["thinkingLevel": "LOW"])
        XCTAssertEqual(a["setup"]["tools"][0]["functionDeclarations"][0]["behavior"], "NON_BLOCKING")
        var minimal = LiveSessionConfig()
        minimal.thinkingLevel = "MINIMAL"
        let b = STGeminiLive.buildSetupMessage("gemini-4-live", minimal, tools: tools)
        XCTAssertFalse(b["setup"]["tools"][0]["functionDeclarations"][0].has("behavior"))
    }

    func testLiveWsClosedIncludesRedactedReason() async throws {
        let key = "AIzaSySecretValue12345678901234567890"
        let net = GLNet(.list([["items": .list([["close": [1007, .str("Invalid key \(key)")]]])]]))
        let (p, _) = provider(net, key: key, clock: GLClock(0))
        do {
            try await p.openSession().connect()
            XCTFail("connected")
        } catch let e as ProviderError {
            XCTAssertTrue(e.message.contains("code=1007"))
            XCTAssertTrue(e.message.contains("Invalid key"))
            XCTAssertFalse(e.message.contains("AIzaSySecretValue"))
        }
    }

    func testLiveFailedGoawayRotationClosesSocketAndRaises() async throws {
        let net = GLNet(.list([
            items([setupComplete, ["sessionResumptionUpdate": ["newHandle": "h1", "resumable": true]],
                   ["goAway": ["timeLeft": "30s"]]]),
            items([["error": ["status": "INVALID_ARGUMENT"]]]),
        ]))
        let (p, _) = provider(net, key: "k", clock: GLClock(0))
        let s = try p.openSession()
        try await s.connect()
        _ = try await s.recvMessage()
        _ = try await s.recvMessage()
        do {
            _ = try await s.recvMessage()
            XCTFail("no error")
        } catch let e as ProviderError {
            XCTAssertTrue(e.message.contains("rotation failed"))
        }
        XCTAssertEqual(net.closes.filter { $0[1] == .int(1) }.count, 1)
        XCTAssertFalse(s.connected)
    }

    func testLiveSetupTimeoutClosesSocketAndRaisesProviderError() async throws {
        let net = GLNet(.list([["items": .list([["block": true]])]]))
        let (p, _) = provider(net, key: "k", clock: GLClock(0))
        p.clock = { STClock.monotonic() }  // the deadline is real time, as asyncio's
        p.config.recvTimeoutS = 0.05
        let s = try p.openSession()
        do {
            try await s.connect()
            XCTFail("connected")
        } catch let e as ProviderError {
            XCTAssertTrue(e.message.contains("timed out"))
        }
        XCTAssertEqual(net.closes.count, 1)
        XCTAssertFalse(s.connected)
    }

    func testLiveBackendUsesGeminiLiveSessionByDefault() async throws {
        let net = GLNet(.list([items([setupComplete])]))
        let saved = STLiveOpenAI.connector
        STLiveOpenAI.connector = net.connector
        defer { STLiveOpenAI.connector = saved }
        let backend = try GeminiLiveBackend("gemini-4-live", apiKey: "k")
        try await backend.connect("Be brief.", [])
        try await backend.close()
        let setup = try STProvidersPyjson.loads(net.sent[0][0])["setup"]
        XCTAssertEqual(setup["model"].text, "models/gemini-4-live")
        XCTAssertEqual(setup["systemInstruction"]["parts"][0]["text"].text, "Be brief.")
        XCTAssertEqual(net.connects[0].headers.map { "\($0.0)=\($0.1)" }, ["x-goog-api-key=k"])
    }

    func testUtf8DecodeMatchesPython() {
        let cases: [([UInt8], String)] = [
            ([0xFF], "'utf-8' codec can't decode byte 0xff in position 0: invalid start byte"),
            ([0x61, 0x62, 0xE2, 0x28, 0xA1], "'utf-8' codec can't decode byte 0xe2 in position 2: invalid continuation byte"),
            ([0xE2, 0x82, 0x28], "'utf-8' codec can't decode bytes in position 0-1: invalid continuation byte"),
            ([0x78, 0xE2, 0x82], "'utf-8' codec can't decode bytes in position 1-2: unexpected end of data"),
        ]
        for (raw, want) in cases {
            XCTAssertThrowsError(try STLiveOpenAI.utf8Decode(raw)) { e in
                XCTAssertEqual(e as? PyException, PyException("UnicodeDecodeError", want))
            }
        }
        XCTAssertEqual(try STLiveOpenAI.utf8Decode(Array("é".utf8)), "é")
    }
}

/// Records the clock and the message of every send.
final class GLTimedWs: LiveWsConnection, @unchecked Sendable {
    let inner: LiveWsConnection, clock: GLClock, log: GLCallbacks
    init(_ inner: LiveWsConnection, _ clock: GLClock, _ log: GLCallbacks) {
        self.inner = inner
        self.clock = clock
        self.log = log
    }

    func send(_ text: String) async throws {
        let now = clock.now
        log.lock.withLock { log.log.append([.float(now), try! STProvidersPyjson.loads(text)]) }
        try await inner.send(text)
    }

    func recv() async throws -> String { try await inner.recv() }
    func close() async { await inner.close() }
}

/// A socket whose third `recv` waits until cancelled.
final class GLHeldWs: LiveWsConnection, @unchecked Sendable {
    let lock = NSLock()
    var calls = 0
    var sent: [String] = []

    func send(_ text: String) async throws { lock.withLock { sent.append(text) } }

    func recv() async throws -> String {
        let n: Int = lock.withLock { calls += 1; return calls }
        if n == 1 { return #"{"setupComplete": {}}"# }
        if n == 2 { return #"{"serverContent": {"outputTranscription": {"text": "Part 1 "}}}"# }
        while !Task.isCancelled { try? await Task.sleep(nanoseconds: 5_000_000) }
        throw CancellationError()
    }

    func close() async {}
}
