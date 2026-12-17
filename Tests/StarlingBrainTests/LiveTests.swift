// Tests for Live/ (starling/live/, Starling @ e369e3e, MIT) held to tests/fixtures/live.json
// (docs/starling-port/recorders/live.py): prices and usage, resampling and the energy check, the AX matcher and
// resolver tiers, the grounder's prompt and parse, the realtime backends' wire messages byte for byte and their event
// parsing (OpenAI, Qwen, Gemini), act outcomes, the frame change boxes and crops, and LiveAgent's tool calls and
// events against the recorder's stub session.

import Foundation
import XCTest
@testable import StarlingBrain

final class LiveTests: XCTestCase {
    /// The original sessions, byte for byte: Murmur's Live settings (set by its config, maybe in a test that ran
    /// before) are shared, so they're cleared first.
    override func setUp() {
        super.setUp()
        STLiveOpenAI.transcriptionPrompt = nil
        STLiveOpenAI.transcriptionModel = nil
        STLiveOpenAI.turnDetection = nil
    }

    var fx: PyValue { try! LiveFixtures.load() }

    // MARK: - base

    func testPricesAndTables() throws {
        let b = fx["base"]
        XCTAssertEqual(b["prices"].list.count, STLiveBase.prices.count)
        for (row, (model, p)) in zip(b["prices"].list, STLiveBase.prices) {
            XCTAssertEqual(row[0].text, model)
            for (i, kv) in row[1].list.enumerated() {
                XCTAssertEqual(kv[0].text, STLiveBase.priceKeys[i])
                XCTAssertEqual(STLiveResolve.number(kv[1]), p[i])
            }
        }
        XCTAssertEqual(STLiveResolve.number(b["decisions_per_m_input"]), STLiveBase.decisionsPerMInput)
        XCTAssertEqual(b["default_live"].text, STLive.defaultLive)
        XCTAssertEqual(b["live_vendors"].list.map { "\($0[0].text)=\($0[1].text)" }, STLive.liveVendors.map { "\($0.0)=\($0.1)" })
        XCTAssertEqual(b["stt_per_min"].list.map(\.[0].text), STLiveBase.sttPerMin.map(\.0))
    }

    func testUsage() {
        for c in fx["base"]["usage"].list {
            let v = c["usage"].list.map { $0.intValue! }, o = c["other"].list.map { $0.intValue! }
            var u = Usage(v[0], v[1], v[2], v[3], v[4])
            if case .dict(let costs) = c["costs"] {
                for (model, want) in costs.items { XCTAssertEqual(u.cost(model), STLiveResolve.number(want), model) }
            }
            XCTAssertEqual(u.total(), c["total"].intValue)
            u.add(Usage(o[0], o[1], o[2], o[3], o[4]))
            XCTAssertEqual(u.fields, c["added"].list.map { $0.intValue! })
        }
    }

    func testResampleAndVoiced() {
        for c in fx["base"]["resample"].list {
            do {
                let out = try STLiveBase.resamplePcm16(LiveFixtures.bytes(c["pcm"]), c["src"].intValue!, c["dst"].intValue!)
                XCTAssertEqual(out, LiveFixtures.bytes(c["out"]))
            } catch {
                liveAssertSame(liveErrValue(error), ["error": c["error"], "message": c["message"]])
            }
        }
        for c in fx["base"]["voiced"].list {
            let pcm = LiveFixtures.bytes(c["pcm"])
            for (th, want) in zip(c["thresholds"].list, c["out"].list) {
                XCTAssertEqual(STLiveAgent.voiced(pcm, threshold: STLiveResolve.number(th)!), want.boolValue)
            }
        }
    }

    // MARK: - resolve

    func testWordsAndCandidates() {
        let r = fx["resolve"]
        for c in r["words"].list { XCTAssertEqual(STLiveResolve.words(c["text"].text), c["out"].list.map(\.text), c["text"].text) }
        for c in r["candidates"].list {
            XCTAssertEqual(STLiveResolve.candidateText(c["c"]), c["text"].text)
            XCTAssertEqual(STLiveResolve.describe(c["c"]), c["describe"].text)
        }
        let k = r["constants"]
        XCTAssertEqual(STLiveResolve.textRoles.sorted(), k["text_roles"].list.map(\.text))
        XCTAssertEqual(STLiveResolve.buttonRoles.sorted(), k["button_roles"].list.map(\.text))
        XCTAssertEqual(STLiveResolve.stop.sorted(), k["stop"].list.map(\.text))
        XCTAssertEqual(STLiveResolve.interactive.sorted(), k["interactive"].list.map(\.text))
        for (w, roles) in STLiveResolve.roleWords { XCTAssertEqual(roles.sorted(), k["role_words"][w].list.map(\.text)) }
        for (w, n) in STLiveResolve.ordinals { XCTAssertEqual(k["ordinals"][w].intValue, n) }
    }

    func candidateSet(_ name: String) -> [PyValue] {
        let all = fx["resolve"]["candidates"].list
        let n = fx["match_fixture"].list.count
        switch name {
        case "fixture": return fx["match_fixture"].list
        case "mail": return all[n..<(n + 27)].map { $0["c"] }
        case "dupes": return all[(n + 27)...].map { $0["c"] }
        default: return []
        }
    }

    func testMatchAx() throws {
        var n = 0
        for c in fx["resolve"]["match"].list {
            let cands = candidateSet(c["set"].text)
            let target = c["target"].text
            let got = try STLiveResolve.matchAx(target, cands, threshold: STLiveResolve.number(c["threshold"])!)
            liveAssertSame(got.map { [.int($0.0), .float($0.1)] } ?? .none, c["out"], "\(c["set"].text) \(target)")
            if case .list(let scores) = c["scores"] {
                let toks = STLiveResolve.words(target)
                let roles = STLiveResolve.rolesOf(toks)
                let content = toks.filter {
                    !STLiveResolve.stop.contains($0) && STLiveResolve.ordinals[$0] == nil && STLiveResolve.roleWords[$0] == nil
                }
                for (cand, want) in zip(cands, scores) {
                    let score = try STLiveResolve.scoreCandidate(content, roles, cand)
                    XCTAssertEqual(score, STLiveResolve.number(want), target)
                }
            }
            n += 1
        }
        XCTAssertGreaterThan(n, 1000)
        for c in fx["resolve"]["match_errors"].list {
            do {
                let got = try STLiveResolve.matchAx(c["target"].text, c["cands"].list)
                liveAssertSame(got.map { [c["cands"].list[$0.0], .float($0.1)] } ?? .none, c["out"])
            } catch {
                liveAssertSame(liveErrValue(error), ["error": c["error"], "message": c["message"]])
            }
        }
    }

    final class StubProvider: Provider, @unchecked Sendable {
        let name = "stub"
        let supportsImages = true
        let supportsAudioIn = false
        let space: String?
        let reply: [String]
        let timingValue: StreamTiming?
        var seen: ([Message], Int, Int)?

        init(_ space: String?, _ reply: [String], _ timing: StreamTiming?) {
            self.space = space
            self.reply = reply
            self.timingValue = timing
        }

        var coordinateSpace: String? { space }
        var timing: StreamTiming? { timingValue }

        func stream(_ messages: [Message], images: [Frame], tools: [ToolSpec], maxTokens: Int)
            -> AsyncThrowingStream<StreamChunk, Error>
        {
            seen = (messages, images.count, maxTokens)
            let parts = reply
            return AsyncThrowingStream { c in
                for p in parts { c.yield(.text(p)) }
                c.finish()
            }
        }
    }

    func testGrounder() async throws {
        for c in fx["resolve"]["grounder"].list {
            let reply = c["reply"].list.map(\.text)
            var timing: StreamTiming?
            if reply == ["click 0 0"] {
                timing = StreamTiming()
                timing!.inputTokens = 11
            }
            let p = StubProvider(c["space"].string, reply, timing)
            let g = ProviderGrounder("stub", provider: p)
            let frame = Frame(Data("j".utf8), c["w"].intValue!, c["h"].intValue!, 0)
            let got = try await g.locate("the Search button", frame)
            liveAssertSame(got.map { [.int($0.0), .int($0.1)] } ?? .none, c["out"], "\(reply)")
            XCTAssertEqual(p.seen!.0.map { [$0.role, $0.content] }, c["messages"].list.map { $0.list.map(\.text) })
            XCTAssertEqual(p.seen!.1, 1)
            XCTAssertEqual(p.seen!.2, c["max_tokens"].intValue)
            XCTAssertEqual([g.calls, g.inputTokens, g.outputTokens],
                           [c["calls"].intValue!, c["input_tokens"].intValue!, c["output_tokens"].intValue!])
        }
    }

    final class ScriptedChooser: Decider, @unchecked Sendable {
        let name = "chooser"
        let answers: [Answer]?
        var questions: [PyValue] = []
        init(_ answers: [Answer]?) { self.answers = answers }

        func decide(_ qs: [Question], text: String, images: [Frame], state: STPyJSON?) async throws -> [Answer] {
            questions.append(.list(qs.map { q in
                [.str(q.name), .str(q.kind), .str(q.instructions), q.options.map { .list($0.map { .str($0) }) } ?? .none]
            }))
            guard let answers else { throw DecideError.valueError("bad") }
            return answers
        }
    }

    final class StubGrounder: Grounder, @unchecked Sendable {
        let name = "stub-g"
        let point: (Int, Int)??
        var calls: [PyValue] = []
        init(_ point: (Int, Int)??) { self.point = point }

        func locate(_ target: String, _ frame: Frame) async throws -> (Int, Int)? {
            calls.append([.str(target), .int(frame.width)])
            guard let point else { throw PyException("RuntimeError", "boom") }
            return point
        }
    }

    func testResolverFind() async throws {
        let r = fx["resolve"]
        for c in r["find"].list {
            var chooser: ScriptedChooser?
            if let label = c["chooser"].string {
                let list = r["chooser_answers"][label]
                let answers: [Answer]? = list.isNone ? nil : list.list.map { x in
                    var a = Answer(name: "target", kind: "choice")
                    a.choice = x["choice"].string
                    a.confidence = STLiveResolve.number(x["confidence"])
                    if case .list(let ps) = x["probabilities"] {
                        a.probabilities = ps.map { ($0[0].text, STLiveResolve.number($0[1])!) }
                    }
                    return a
                }
                chooser = ScriptedChooser(answers)
            }
            var grounder: StubGrounder?
            switch c["grounder"].text {
            case "none": grounder = nil
            case "error": grounder = StubGrounder(nil)
            default:
                let p = c["point"]
                grounder = StubGrounder(.some(p.isNone ? nil : (p[0].intValue!, p[1].intValue!)))
            }
            final class Script: @unchecked Sendable {
                var items: [PyValue]
                var calls = 0
                init(_ items: [PyValue]) { self.items = items }
            }
            let script = c["script"].isNone ? nil : Script(c["script"].list)
            let ax: Resolver.AxQuery? = script.map { s in
                { () async -> [PyValue]? in
                    s.calls += 1
                    let next = s.items.isEmpty ? PyValue.list([]) : s.items.removeFirst()
                    if case .list(let l) = next { return l }
                    return nil
                }
            }
            let hasFrame = c["has_frame"].boolValue!
            let res = Resolver(ax, grounder, { hasFrame ? Frame(Data("j".utf8), 640, 480, 0) : nil }, chooser: chooser)
            let found = try await res.find(c["target"].text, waitS: 0)
            let label = c["label"].text
            liveAssertSame(found.map(liveFoundValue) ?? .none, c["found"], label)
            liveAssertSame(res.stats, c["stats"], label)
            XCTAssertEqual(script?.calls ?? 0, c["ax_calls"].intValue, label)
            if let grounder { liveAssertSame(.list(grounder.calls), c["grounder_calls"], label) }
            if let chooser { liveAssertSame(.list(chooser.questions), c["questions"], label) }
        }
        for c in r["found_as_dict"].list {
            let f = c["found"]
            liveAssertSame(Found(f[0].intValue!, f[1].intValue!, f[2].text, f[3].text, STLiveResolve.number(f[4])!).asDict(),
                           c["out"])
        }
    }

    // MARK: - wire

    func realtime(_ key: String, _ kw: PyValue) throws -> OpenAIRealtimeBackend {
        let model = kw["model"].string ?? "gpt-realtime-2.1"
        let base = kw["base_url"].string ?? "https://api.openai.com/v1"
        let silence = kw["silence_ms"].intValue ?? 300
        let speak = kw["speak"].boolValue ?? false
        let transcribe: String? = kw.has("transcribe") ? kw["transcribe"].string : "gpt-4o-mini-transcribe"
        if key == "qwen" {
            return try QwenOmniBackend(model, apiKey: "k", baseUrl: base, silenceMs: silence, speak: speak, transcribe: transcribe)
        }
        return try OpenAIRealtimeBackend(model, apiKey: "k", baseUrl: base, silenceMs: silence, speak: speak, transcribe: transcribe)
    }

    func testRealtimeConstruct() async throws {
        for key in ["openai", "qwen"] {
            let w = fx["wire"][key]
            for c in w["construct"].list {
                let b = try realtime(key, c["kw"])
                XCTAssertEqual(b.name, c["name"].text)
                XCTAssertEqual(b.model, c["model"].text)
                XCTAssertEqual(b.baseUrl, c["base_url"].text)
                XCTAssertEqual(b.url(), c["url"].text)
                let tools = STLiveAgent.TOOLS
                // Byte for byte: the session messages are json.dumps of these.
                XCTAssertEqual(STDecideStructured.dumps(b.sessionUpdate("You are live.", tools)), STDecideStructured.dumps(c["session_all"]))
                XCTAssertEqual(STDecideStructured.dumps(b.sessionUpdate("", [])), STDecideStructured.dumps(c["session_none"]))
                XCTAssertEqual(STDecideStructured.dumps(b.sessionUpdate("é\n\"q\"", Array(tools.prefix(1)))),
                               STDecideStructured.dumps(c["session_one"]))
                XCTAssertEqual(b.maxFps, STLiveResolve.number(c["max_fps"]))
                XCTAssertEqual(b.audioRate, c["audio_rate"].intValue)
                XCTAssertEqual(b.prefersCrops, c["prefers_crops"].boolValue)
                XCTAssertEqual(b.keepImages, c["keep_images"].intValue)
                XCTAssertEqual(type(of: b).vendor, c["vendor"].text)
                XCTAssertEqual(type(of: b).functionCallEvent, c["function_call_event"].text)
            }
            XCTAssertThrowsError(try (key == "qwen" ? QwenOmniBackend(apiKey: nil) : OpenAIRealtimeBackend(apiKey: ""))) {
                XCTAssertEqual(($0 as? ProviderError)?.message, w["no_key"].text)
            }
            do {
                try await realtime(key, [:]).sendText("x")
                XCTFail("sent without a socket")
            } catch {
                XCTAssertEqual((error as? ProviderError)?.message, w["not_connected"].text)
            }
        }
    }

    func testRealtimeSends() async throws {
        for key in ["openai", "qwen"] {
            for script in fx["wire"][key]["sends"].list {
                let b = try realtime(key, [:])
                b.keepImages = script["keep_images"].intValue!
                final class Sockets: @unchecked Sendable {
                    var items: [(LiveWsRequest, LiveFakeWs)] = []
                }
                let sockets = Sockets()
                b.connector = { req in
                    let ws = LiveFakeWs()
                    sockets.items.append((req, ws))
                    return ws
                }
                let ctx = "\(key) \(script["name"].text) keep \(script["keep_images"].intValue!)"
                try await b.connect("sys", Array(STLiveAgent.TOOLS.prefix(2)))
                for st in script["steps"].list {
                    let before = sockets.items.last!.1.sentNow.count
                    let op = st["op"].text
                    switch op {
                    case "frame":
                        let jpeg = Data(LiveFixtures.bytes(st["jpeg"]))
                        let f = st["kind"].text == "full" ? Frame(jpeg, 320, 160, 0)
                            : Frame(jpeg, 16, 16, 0, meta: ["crop": [8, 8, 16, 16]])
                        let out = try await b.sendFrame(f, st["note"].text)
                        XCTAssertEqual(out, st["out"].boolValue, ctx)
                        XCTAssertEqual(b.prefersCrops, st["prefers_crops"].boolValue, ctx)
                        XCTAssertEqual(b.framesSent, st["frames_sent"].intValue, ctx)
                        XCTAssertEqual(b.imageIds, st["images"].list.map(\.text), ctx)
                    case "reconnect":
                        try await b.close()
                        try await b.connect("sys", [])
                        XCTAssertEqual(b.prefersCrops, st["prefers_crops"].boolValue)
                        XCTAssertEqual(sockets.items.last!.1.sentNow, st["sent"].list.map(\.text), ctx)
                        continue
                    case "audio": try await b.sendAudio(LiveFixtures.bytes(st["pcm"]), st["rate"].intValue!)
                    case "text": try await b.sendText(st["text"].text)
                    default: try await b.sendToolResult(st["call_id"].text, st["name"].text, st["result"])
                    }
                    let sent = sockets.items.last!.1.sentNow
                    XCTAssertEqual(Array(sent[before...]), st["sent"].list.map(\.text), "\(ctx) \(op)")
                }
                XCTAssertEqual(sockets.items.map(\.0.url), script["connects"].list.map { $0["url"].text })
                XCTAssertEqual(sockets.items.map { $0.0.headers[0].1 }, script["connects"].list.map { $0["headers"]["Authorization"].text })
                XCTAssertEqual(sockets.items.map(\.0.maxSize), script["connects"].list.map { $0["max_size"].intValue! })
                XCTAssertEqual(sockets.items.map(\.0.proxy), script["connects"].list.map { $0["proxy"].boolValue })
            }
        }
    }

    /// The recorder writes NaN and the infinities as null (its JSON cannot hold them); Swift keeps Python's NaN.
    func noNaN(_ v: PyValue) -> PyValue {
        switch v {
        case .float(let f) where !f.isFinite: return .none
        case .list(let l): return .list(l.map(noNaN))
        case .dict(let d): return .dict(PyValueDict(d.items.map { ($0.0, noNaN($0.1)) }))
        default: return v
        }
    }

    func collect(_ s: AsyncThrowingStream<LiveEvent, Error>) async -> [PyValue] {
        var out: [PyValue] = []
        do {
            for try await e in s { out.append(noNaN(liveEventValue(e))) }
        } catch {
            out.append(["raised": liveErrValue(error)])
        }
        return out
    }

    func testRealtimeEvents() async throws {
        for key in ["openai", "qwen"] {
            for c in fx["wire"][key]["events"].list {
                let b = try realtime(key, [:])
                b.setWs(LiveFakeWs(c["frames"].list.map(\.text), code: c["close_code"].intValue ?? 1006))
                let got = await collect(b.events())
                liveAssertSame(.list(got), c["events"], "\(key) \(c["frames"])")
            }
        }
        for c in fx["wire"]["openai"]["usage_from"].list {
            do {
                let u = try STLiveOpenAI.usageFrom(c["u"])
                XCTAssertEqual(u.fields, c["out"].list.map { $0.intValue! })
            } catch {
                liveAssertSame(liveErrValue(error), ["error": c["error"], "message": c["message"]])
            }
        }
    }

    func testGemini() async throws {
        let g = fx["wire"]["gemini"]
        for c in g["usage_from"].list {
            do {
                let u = try STLiveGemini.usageFrom(c["u"])
                XCTAssertEqual(u.fields, c["out"].list.map { $0.intValue! })
            } catch {
                liveAssertSame(liveErrValue(error), ["error": c["error"], "message": c["message"]])
            }
        }
        for c in g["events"].list {
            let b = try GeminiLiveBackend(apiKey: "k")
            b.session = LiveStubGemini(c["messages"].list, end: c["end"].text)
            liveAssertSame(.list(await collect(b.events())), c["events"], "\(c["messages"])")
        }
        for c in g["construct"].list {
            let kw = c["kw"]
            let b = try GeminiLiveBackend(
                kw["model"].string ?? "gemini-4-live", apiKey: "k", baseUrl: kw["base_url"].string ?? STLiveGemini.defaultBaseUrl,
                silenceMs: kw.has("silence_ms") ? kw["silence_ms"].intValue : 300,
                proactiveVideo: kw["proactive_video"].boolValue ?? false,
                thinkingLevel: kw.has("thinking_level") ? kw["thinking_level"].string : nil,
                mediaResolution: kw.has("media_resolution") ? kw["media_resolution"].string : "MEDIA_RESOLUTION_LOW")
            XCTAssertEqual([b.name, b.model, b.baseUrl], [c["name"].text, c["model"].text, c["base_url"].text])
            XCTAssertEqual(b.maxFps, STLiveResolve.number(c["max_fps"]))
            XCTAssertEqual(b.audioRate, c["audio_rate"].intValue)
            XCTAssertEqual(b.prefersCrops, c["prefers_crops"].boolValue)
            let cfg = c["config"]
            XCTAssertEqual(b.config, GeminiLiveOptions(
                inputAudioTranscription: cfg["input_audio_transcription"].boolValue!, silenceDurationMs: cfg["silence_duration_ms"].intValue,
                proactiveVideo: cfg["proactive_video"].boolValue!, thinkingLevel: cfg["thinking_level"].string,
                mediaResolution: cfg["media_resolution"].string, maxReconnects: cfg["max_reconnects"].intValue!))
            XCTAssertEqual(b.reconnects, 0)
            XCTAssertEqual(b.idleS, 0)
        }
        XCTAssertEqual(g["default_base_url"].text, STLiveGemini.defaultBaseUrl)
        XCTAssertThrowsError(try GeminiLiveBackend(apiKey: nil)) { XCTAssertEqual(($0 as? ProviderError)?.message, g["no_key"].text) }

        let sends = g["sends"]
        let b = try GeminiLiveBackend(apiKey: "k")
        let s = LiveStubGemini([])
        s.frames = [true, false, true]
        b.session = s
        let pcm = LiveFixtures.bytes(sends["pcm"])
        try await b.sendAudio(pcm, 24000)
        try await b.sendAudio(pcm, 16000)
        var oks: [Bool] = []
        for _ in 0..<3 { oks.append(try await b.sendFrame(Frame(Data("f".utf8), 2, 2, 0), "")) }
        XCTAssertEqual(oks, sends["frame_oks"].list.map { $0.boolValue! })
        try await b.sendText("note")
        try await b.sendToolResult("c1", "act", ["ok": true])
        XCTAssertEqual(s.audio.map { LiveFixtures.b64($0.0) }, sends["audio"].list.map { $0[0].text })
        XCTAssertEqual(s.audio.map(\.1), sends["audio"].list.map { $0[1]["sample_rate"].intValue! })
        XCTAssertEqual(b.framesSent, sends["frames_sent"].intValue)
        XCTAssertEqual(s.frameWaits, sends["frame_kwargs"].list.map { $0["wait"].boolValue! })
        XCTAssertEqual(s.texts, [sends["text"][0][0].text])
        liveAssertSame(.list(s.tools[0]), sends["tool"][0][0])
    }

    func testMakeBackend() {
        for c in fx["wire"]["make_backend"].list {
            let keyed = c["keyed"].boolValue ?? false
            do {
                let b = try STLive.makeBackend(c["spec"].string, key: { keyed ? "key-\($0)" : nil },
                                               baseUrl: { keyed && $0 == "dashscope" ? "https://dash.test/api-ws/v1" : "" })
                XCTAssertEqual(b.name, c["name"].text)
                XCTAssertEqual(b.model, c["model"].text)
            } catch {
                liveAssertSame(liveErrValue(error), ["error": c["error"], "message": c["message"]], "\(c["spec"])")
            }
        }
    }

    // MARK: - agent

    func testActOutcomes() {
        let a = fx["agent"]
        for c in a["act_failed"].list { XCTAssertEqual(STLiveAgent.actFailed(c["status"].text), c["out"].boolValue, c["status"].text) }
        for c in a["trailing_group"].list { XCTAssertEqual(STLiveAgent.trailingGroup(c["text"].text), c["out"].string, c["text"].text) }
        let k = a["consts"]
        XCTAssertEqual(STLiveAgent.RAW_TOLERANCE_PX, k["raw_tolerance_px"].intValue)
        XCTAssertEqual(STLiveAgent.ACT_FAIL, k["act_fail"].list.map(\.text))
        XCTAssertEqual(STLiveAgent.REF_VERBS.sorted(), k["ref_verbs"].list.map(\.text))
        XCTAssertEqual(STLiveAgent.livePrompt(windows: false), k["prompt"].text)  // recorded on Linux
        let tools: [PyValue] = STLiveAgent.TOOLS.map {
            ["name": .str($0.name), "description": .str($0.description), "parameters": STProvidersPyjson.from(.object($0.parameters))]
        }
        XCTAssertEqual(STDecideStructured.dumps(.list(tools)), STDecideStructured.dumps(k["tools"]))
    }

    func gray(_ key: String) -> STImage {
        let im = fx["agent"]["images"][key]
        return STImage(mode: "L", width: im["w"].intValue!, height: im["h"].intValue!, pixels: LiveFixtures.bytes(im["gray"]))
    }

    func testDiffBoxAndCrops() throws {
        let a = fx["agent"]
        for c in a["diff_box"].list {
            let prev = c["prev"].string.map { gray($0).convertRGB() }
            let cur = gray(c["cur"].text).convertRGB()
            let (frac, box) = STLiveAgent.diffBox(prev, cur, threshold: c["threshold"].intValue!)
            XCTAssertEqual(frac, STLiveResolve.number(c["frac"]), "\(c)")
            liveAssertSame(box.map { [.int($0.0), .int($0.1), .int($0.2), .int($0.3)] } ?? .none, c["box"], "\(c)")
        }
        STCaptureGate.codec = LiveFixtureCodec(fx)
        defer { STCaptureGate.codec = nil }
        for c in a["crops"].list {
            let img = gray(c["image"].text).convertRGB()
            let f = Frame(Data(), img.width, img.height, 3.5, seq: 4, meta: ["a": 1])
            let b = c["box"].list.map { $0.intValue! }
            do {
                let (frame, note) = try STLiveAgent.cropFrame(f, img, (b[0], b[1], b[2], b[3]))
                XCTAssertEqual(note, c["note"].text)
                XCTAssertEqual([frame.width, frame.height, frame.seq], [c["w"].intValue!, c["h"].intValue!, 4])
                XCTAssertEqual(frame.t, 3.5)
                liveAssertSame(STProvidersPyjson.from(.object(STPyDict(frame.meta.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }))),
                               c["meta"])
            } catch {
                liveAssertSame(liveErrValue(error), ["error": c["error"], "message": c["message"]])
            }
        }
    }

    func testFramesLoop() async throws {
        let a = fx["agent"]
        STCaptureGate.codec = LiveFixtureCodec(fx)
        defer { STCaptureGate.codec = nil }
        let frames = a["frames_loop"]["frames"].list.enumerated().map { i, k in
            Frame(Data(base64Encoded: a["images"][k.text]["jpeg"].text)!, 320, 160, Double(i + 1), seq: i + 1)
        }
        for run in a["frames_loop"]["runs"].list {
            let s = LiveStubSession(frame: false)
            s.scripted = (frames, frames)
            let backend = try OpenAIRealtimeBackend(apiKey: "k")
            backend.keepImages = run["keep_images"].intValue!
            let ws = LiveFakeWs()
            backend.setWs(ws)
            let agent = LiveAgent(s, backend, nil, nil)
            agent.frameGapOverride = { 0 }
            let loop = Task { await agent.framesLoop() }
            try await Task.sleep(nanoseconds: 1_500_000_000)
            loop.cancel()
            await loop.value
            let msgs: [PyValue] = try ws.sentNow.map { text in
                let m = try STProvidersPyjson.loads(text)
                if m["type"].text == "conversation.item.delete" { return ["delete", m["item_id"]] }
                let content = m["item"]["content"].list
                let crop = content[0]["type"].text == "input_text"
                return ["create", m["item"]["id"], .str(crop ? "C" : "F"), crop ? content[0]["text"] : .none,
                        crop ? .none : content.last!["image_url"]]
            }
            liveAssertSame(.list(msgs), run["messages"], "keep \(run["keep_images"])")
            XCTAssertEqual(agent.metrics.framesSent, run["frames_sent"].intValue)
            XCTAssertEqual(agent.metrics.cropsSent, run["crops_sent"].intValue)
            XCTAssertEqual(agent.metrics.framesSkipped, run["frames_skipped"].intValue)
        }
    }

    func testAgentRuns() async throws {
        var checked = 0
        for run in fx["agent"]["runs"].list {
            let name = run["name"].text
            let s = LiveStubSession(held: run["held"].boolValue!)
            let backend = FakeLiveBackend()
            let resolver = LiveStubResolver(try LiveFixtures.cands())
            let decider = LiveStubDecider()
            let agent = LiveAgent(s, backend, resolver, decider, speak: run["speak"].boolValue!)
            for (i, st) in run["steps"].list.enumerated() {
                let mark = (s.emitted.count, s.acted.count, backend.results.count, agent.trace.count, resolver.finds.count)
                if let tool = st["tool"].string {
                    await agent.tool(LiveEvent("tool_call", callId: "c\(i)", name: tool, args: st["args"]))
                } else {
                    await agent.onEvent(liveEvent(st["event"]))
                }
                let ctx = "\(name) step \(i): \(st["tool"].isNone ? st["event"]["kind"] : st["args"])"
                liveAssertSame(.list(backend.results[mark.2...].map { [.str($0.0), $0.1] }), st["replies"], ctx)
                liveAssertSame(.list(Array(s.emitted[mark.0...])), st["emitted"], ctx)
                XCTAssertEqual(Array(s.acted[mark.1...]), st["acted"].list.map { $0.list.map(\.text) }, ctx)
                liveAssertSame(.list(Array(agent.trace[mark.3...])), st["trace"], ctx)
                if !(st["args"].has("target") && st["args"]["target"].isNone) {
                    liveAssertSame(.list(Array(resolver.finds[mark.4...])), st["finds"], ctx)
                }
                XCTAssertEqual(agent.userText, st["user_text"].text, ctx)
                XCTAssertEqual(agent.agentText, st["agent_text"].text, ctx)
                liveAssertSame(agent.lastActT.map { .float($0) } ?? .none, st["last_act_t"], ctx)
                checked += 1
            }
            for h in agent.taskHandles() { await h.wait() }
            var refs = PyValueDict()
            for (k, f) in agent.refs { refs[k] = liveFoundValue(f) }
            liveAssertSame(.dict(refs), run["refs"], name)
            let m = agent.metrics
            liveAssertSame(.list(m.toolCalls), run["metrics"]["tool_calls"], name)
            XCTAssertEqual(m.decisions, run["metrics"]["decisions"].intValue)
            XCTAssertEqual(m.interrupts, run["metrics"]["interrupts"].intValue)
            XCTAssertEqual(m.errors, run["metrics"]["errors"].list.map(\.text))
            liveAssertSame(.list(m.speechEvents.map { [.float($0.0), .bool($0.1)] }), run["metrics"]["speech_events"], name)
            liveAssertSame(m.usage.asDict, run["metrics"]["usage"], name)
            liveAssertSame(.list(decider.asked), run["decider"], name)
            XCTAssertEqual(s.turns, run["turns"].intValue, name)
            liveAssertSame(.list(s.started), run["started"], name)
            XCTAssertEqual(s.stops, run["stops"].intValue)
            XCTAssertEqual(s.published, run["published"].intValue)
            liveAssertSame(.list(s.added), run["tasks_added"], name)
        }
        XCTAssertGreaterThan(checked, 80)
    }

    func testDelegateSummaryAndPacing() async throws {
        let a = fx["agent"]
        let s = LiveStubSession()
        let backend = FakeLiveBackend()
        let agent = LiveAgent(s, backend, LiveStubResolver(try LiveFixtures.cands()), LiveStubDecider())
        let r = await agent.dispatch("task", ["op": "delegate", "text": "research cats"])
        liveAssertSame(r, a["delegate"]["result"])
        for h in agent.taskHandles() { await h.wait() }
        liveAssertSame(.list(backend.drain().map(liveEventValue)), a["delegate"]["backend_events"])
        liveAssertSame(.list(s.started), a["delegate"]["started"])

        for c in a["summary"].list {
            let s = LiveStubSession()
            let agent = LiveAgent(s, FakeLiveBackend(c["model"].text),
                                  LiveFixedStats(["ax": 3, "ax_choice": 1, "grounder": 2, "miss": 4]), nil)
            var m = agent.metrics
            m.startedT = 12.5 - STLiveResolve.number(c["minutes"])! * 60
            m.framesSent = c["frames_sent"].intValue!
            m.cropsSent = 3
            m.audioS = 61.25
            m.toolCalls = Array(repeating: .dict(PyValueDict()), count: 4)
            let u = c["usage"].list.map { $0.intValue! }
            m.usage = Usage(u[0], u[1], u[2], u[3], u[4])
            m.decisions = 2
            m.interrupts = 1
            m.errors = c["errors"].list.map(\.text)
            agent.metrics = m
            liveAssertSame(agent.summary(), c["out"], "\(c)")
        }

        for c in a["frame_gap"].list {
            let s = LiveStubSession()
            let backend = FakeLiveBackend()
            backend.maxFps = STLiveResolve.number(c["max_fps"])!
            let agent = LiveAgent(s, backend, nil, nil, idleGapS: STLiveResolve.number(c["idle_gap_s"])!)
            agent.lastVoiceT = 12.5 - STLiveResolve.number(c["voice_ago"])!
            agent.lastToolT = 12.5 - STLiveResolve.number(c["tool_ago"])!
            var gap: Double
            if c["tasks"].boolValue! {
                // A running tool counts as busy: hold one open while reading the gap.
                s.act = { _ in
                    while !Task.isCancelled { try? await Task.sleep(nanoseconds: 10_000_000) }
                    return []
                }
                await agent.onEvent(LiveEvent("tool_call", callId: "hold", name: "act", args: ["lines": ["press tab"]]))
                gap = agent.frameGap()
                for h in agent.cancelTools() { await h.wait() }
            } else {
                gap = agent.frameGap()
            }
            XCTAssertEqual(gap, STLiveResolve.number(c["out"]), "\(c)")
        }
        let script: PyValue = .list(STLiveFake.fixtureScript.map { turn in .list(turn.map { [.str($0.0), $0.1] }) })
        liveAssertSame(script, a["fake_script"])
    }
}
