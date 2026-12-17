// Starling's live-mode tests (tests/test_live.py, test_live_agent_refs.py and the live parts of
// test_stream_repeats.py and test_companion.py; Starling @ e369e3e, MIT), ported to Live/: the parts that test the
// agent, the resolver and the backends. The session-level halves (live_start/live_stop wiring, the protocol, the
// gate) are server.session's.

import Foundation
import XCTest
@testable import StarlingBrain

final class LiveBehaviourTests: XCTestCase {
    func tone(_ seconds: Double, rate: Double = 24000) -> [UInt8] {
        (0..<Int(seconds * rate)).flatMap { i -> [UInt8] in
            let v = UInt16(bitPattern: Int16(0.3 * 32767 * sin(2 * Double.pi * 220 * Double(i) / rate)))
            return [UInt8(v & 0xff), UInt8(v >> 8)]
        }
    }

    func silence(_ seconds: Double) -> [UInt8] { [UInt8](repeating: 0, count: Int(seconds * 24000) * 2) }

    func fixtureResolver(_ cands: [PyValue]? = nil) throws -> Resolver {
        let c = try cands ?? LiveFixtures.cands()
        return Resolver({ c }, nil, { nil })
    }

    func localAgent(speak: Bool = false) throws -> (LiveStubSession, FakeLiveBackend, LiveAgent) {
        let s = LiveStubSession()
        let b = FakeLiveBackend()
        return (s, b, LiveAgent(s, b, try fixtureResolver(), LiveStubDecider(), speak: speak))
    }

    func get(_ t: String) throws -> String? {
        let c = try LiveFixtures.cands()
        return try STLiveResolve.matchAx(t, c).map { c[$0.0]["id"].text }
    }

    func testMatchAxTargetsAndOrdinals() throws {
        XCTAssertEqual(try get("search field"), "search-field")
        XCTAssertEqual(try get("the Search button"), "search-button")
        XCTAssertEqual(try get("second result"), "result-2")
        XCTAssertEqual(try get("the second result in the list"), "result-2")
        XCTAssertEqual(try get("last result"), "result-3")
        XCTAssertNil(try get("send button"))
    }

    func testVoicedAndResample() throws {
        XCTAssertTrue(STLiveAgent.voiced(tone(0.04)) && !STLiveAgent.voiced(silence(0.04)))
        let out = try STLiveBase.resamplePcm16(tone(0.1), 24000, 16000)
        XCTAssertLessThanOrEqual(abs(out.count / 2 - 1600), 1)
    }

    func testUsageCost() throws {
        let u = try STLiveGemini.usageFrom(try STProvidersPyjson.loads(
            #"{"promptTokensDetails": [{"modality": "AUDIO", "tokenCount": 1000}, {"modality": "IMAGE", "tokenCount": 2000}, {"modality": "TEXT", "tokenCount": 500}], "responseTokenCount": 30, "thoughtsTokenCount": 20}"#))
        XCTAssertEqual([u.inAudio, u.inImage, u.inText, u.outText], [1000, 2000, 500, 50])
        let parts: [Double] = [1000.0 * 3, 2000.0 * 1, 500.0 * 0.75, 50.0 * 4.5]
        let want = parts.reduce(0, +) / 1e6
        XCTAssertLessThan(abs(u.cost("gemini-4-live") - want), 1e-12)
        let o = try STLiveOpenAI.usageFrom(try STProvidersPyjson.loads(
            #"{"input_token_details": {"audio_tokens": 10, "image_tokens": 5}, "output_token_details": {"text_tokens": 3}}"#))
        XCTAssertEqual([o.inAudio, o.inImage, o.outText], [10, 5, 3])
        XCTAssertEqual(Usage().cost("unknown-model"), 0.0)
    }

    func gemini(_ msgs: [PyValue]) throws -> GeminiLiveBackend {
        let b = try GeminiLiveBackend(apiKey: "k")
        b.session = LiveStubGemini(msgs)
        return b
    }

    func all(_ b: LiveBackend) async throws -> [LiveEvent] {
        var out: [LiveEvent] = []
        for try await e in b.events() { out.append(e) }
        return out
    }

    func testGeminiEventsParsing() async throws {
        let b = try gemini([
            ["voiceActivity": ["type": "ACTIVITY_START"]],
            ["serverContent": ["inputTranscription": ["text": "search for Jev"]]],
            ["toolCall": ["functionCalls": [["id": "c1", "name": "act", "args": ["lines": ["press enter"]]]]]],
            ["serverContent": ["interrupted": true]],
            ["serverContent": ["outputTranscription": ["text": "Done."], "turnComplete": true],
             "usageMetadata": ["promptTokenCount": 10, "responseTokenCount": 2]],
        ])
        let kinds = try await all(b).map { "\($0.kind)|\($0.name.isEmpty ? $0.text : $0.name)" }
        for k in ["activity|", "transcript_in|search for Jev", "tool_call|act", "interrupted|", "transcript_out|Done.", "turn_complete|"] {
            XCTAssertTrue(kinds.contains(k), k)
        }
        XCTAssertEqual(kinds.last, "closed|")
    }

    func testGeminiEventsRespectsInteractionStatusAndToolCancel() async throws {
        let b = try gemini([
            ["serverContent": ["outputTranscription": ["text": "Thinking..."], "turnComplete": true, "interactionStatus": "IN_PROGRESS"]],
            ["toolCallCancellation": ["ids": ["c99"]]],
            ["serverContent": ["outputTranscription": ["text": "Done."], "turnComplete": true, "interactionStatus": "IDLE"]],
        ])
        let got = try await all(b).map { "\($0.kind)|\($0.text)|\(STDecideStructured.dumps($0.args))" }
        XCTAssertEqual(got, ["transcript_out|Thinking...|{}", "tool_cancel||{\"ids\": [\"c99\"]}", "transcript_out|Done.|{}",
                             "turn_complete||{}", "error|closed|{}", "closed||{}"])
    }

    func testGeminiTextOnTheInterruptedMessageDoesNotStartTheNextReply() async throws {
        let b = try gemini([
            ["serverContent": ["outputTranscription": ["text": "I was going to "]]],
            ["serverContent": ["interrupted": true,
                               "modelTurn": ["parts": [["text": "click the "], ["inlineData": ["data": .str(LiveFixtures.b64(Array("ab".utf8)))]]]],
                               "outputTranscription": ["text": "Send button"]]],
            ["serverContent": ["outputTranscription": ["text": "Okay, I stopped."]]],
            ["serverContent": ["turnComplete": true]],
        ])
        let events = try await all(b)
        let (_, _, agent) = try localAgent()
        for e in events where ["transcript_out", "interrupted", "turn_complete"].contains(e.kind) { await agent.onEvent(e) }
        XCTAssertEqual(events.filter { $0.kind != "audio_out" }.map { "\($0.kind)|\($0.text)" },
                       ["transcript_out|I was going to ", "interrupted|", "transcript_out|Okay, I stopped.", "turn_complete|",
                        "error|closed", "closed|"])
        XCTAssertEqual(events.filter { $0.kind == "audio_out" }.map(\.audio), [Array("ab".utf8)])
        XCTAssertEqual(agent.trace.compactMap { $0["agent"].string }, ["Okay, I stopped."])
    }

    func testGeminiBackendResamplesAudioTo16kHz() async throws {
        let b = try GeminiLiveBackend(apiKey: "k")
        let s = LiveStubGemini([])
        b.session = s
        try await b.sendAudio(tone(0.1), 24000)
        XCTAssertEqual(s.audio[0].1, 16000)
        XCTAssertLessThanOrEqual(abs(s.audio[0].0.count / 2 - 1600), 1)
    }

    func testOpenAISessionUpdateHasToolsAndVad() throws {
        let b = try OpenAIRealtimeBackend(apiKey: "k")
        let s = b.sessionUpdate("sys", STLiveAgent.TOOLS)["session"]
        XCTAssertEqual(Set(s["tools"].list.map { $0["name"].text }), ["act", "find", "check", "say", "task", "draw"])
        XCTAssertEqual(s["audio"]["input"]["turn_detection"]["interrupt_response"], true)
        XCTAssertTrue(b.prefersCrops && b.maxFps <= 1)
    }

    func call(_ id: String, _ status: String) -> [String] {
        let args = "{\"text\":\"hello\"}"
        let a: PyValue = ["type": "response.function_call_arguments.done", "call_id": .str(id), "name": "say", "arguments": .str(args)]
        let b: PyValue = ["type": "response.output_item.done",
                          "item": ["type": "function_call", "status": .str(status), "call_id": .str(id), "name": "say", "arguments": .str(args)]]
        return [STDecideStructured.dumps(a), STDecideStructured.dumps(b)]
    }

    func testOpenAIDispatchesOnlyCompletedFunctionCalls() async throws {
        var msgs = call("c1", "completed") + call("c2", "incomplete")
        msgs.append(STDecideStructured.dumps(["type": "response.done", "response": ["status": "cancelled"]]))
        msgs += call("c3", "completed")
        msgs.append(STDecideStructured.dumps(["type": "response.done", "response": ["status": "completed"]]))
        let b = try OpenAIRealtimeBackend(apiKey: "k")
        b.setWs(LiveFakeWs(msgs))
        var it = b.events().makeAsyncIterator()
        let say = { (id: String) in LiveEvent("tool_call", callId: id, name: "say", args: ["text": "hello"]) }
        let e1 = try await it.next(), e2 = try await it.next(), e3 = try await it.next()
        let e4 = try await it.next(), e5 = try await it.next()
        XCTAssertEqual(e1, say("c1"))
        XCTAssertEqual(e2, LiveEvent("interrupted"))
        XCTAssertEqual(e3, LiveEvent("turn_complete"))
        XCTAssertEqual(e4, say("c3"))
        XCTAssertEqual(e5, LiveEvent("turn_complete"))
    }

    func testQwenDispatchesOnArgumentsDone() async throws {
        let b = try QwenOmniBackend(apiKey: "k")
        b.setWs(LiveFakeWs([STDecideStructured.dumps(["type": "response.function_call_arguments.done", "call_id": "c1", "name": "say",
                                                      "arguments": "{\"text\":\"hi\"}"])]))
        var it = b.events().makeAsyncIterator()
        let e = try await it.next()
        XCTAssertEqual(e, LiveEvent("tool_call", callId: "c1", name: "say", args: ["text": "hi"]))
    }

    func testOpenAICropsCannotOutliveTheirScreen() async throws {
        final class Sockets: @unchecked Sendable { var items: [LiveFakeWs] = [] }
        let sockets = Sockets()
        let b = try OpenAIRealtimeBackend(apiKey: "k")
        b.connector = { _ in
            let ws = LiveFakeWs()
            sockets.items.append(ws)
            return ws
        }
        let full = Frame(Data([1, 2, 3]), 320, 160, 0)
        let crop = Frame(Data([4, 5]), 16, 16, 1, meta: ["crop": [8, 8, 16, 16]])
        try await b.connect("sys", [])
        let r1 = try await b.sendFrame(full, ""), r2 = try await b.sendFrame(crop, "update")
        let r3 = try await b.sendFrame(crop, "update")
        XCTAssertEqual([r1, r2, r3], [true, true, false])
        try await b.close()
        try await b.connect("sys", [])
        let r4 = try await b.sendFrame(crop, "update"), r5 = try await b.sendFrame(full, "")
        XCTAssertEqual([r4, r5], [false, true])
        try await b.close()
        // No deletes referencing image IDs from the old connection.
        XCTAssertEqual(try sockets.items[1].sentNow.map { try STProvidersPyjson.loads($0)["type"].text },
                       ["session.update", "conversation.item.create"])
    }

    func testLiveIgnoresUnchangedAndUnrelatedTables() async throws {
        let store = ElementStore()
        let cands = try LiveFixtures.cands()
        func element(_ c: PyValue) -> STPyJSON {
            var d = STProvidersPyjson.toPyJSON(c).object!
            d["n"] = 1
            return .object(d)
        }
        try store.receive(["table": "a", "frame_seq": 1, "frame": [1280, 831], "elements": [element(cands[2])]])
        final class Calls: @unchecked Sendable { var n = 0 }
        let calls = Calls()
        let r = Resolver({ calls.n += 1; return [] }, nil, { nil }, elements: store)
        r.axPollS = 30
        let lookup = Task { try await r.find("Search button", waitS: 30) }
        try await Task.sleep(nanoseconds: 20_000_000)
        try store.receive(["table": "a", "frame_seq": 2, "frame": [1280, 831], "unchanged": true])
        try await Task.sleep(nanoseconds: 20_000_000)
        try store.receive(["table": "b", "frame_seq": 3, "frame": [1280, 831], "elements": [element(cands[4])]])
        try await Task.sleep(nanoseconds: 20_000_000)
        lookup.cancel()
        _ = try? await lookup.value
        XCTAssertEqual(calls.n, 1)
    }

    func testLiveAxPollStillFindsATargetMissingFromTheTable() async throws {
        let cands = try LiveFixtures.cands()
        final class Calls: @unchecked Sendable { var n = 0 }
        let calls = Calls()
        let r = Resolver({ calls.n += 1; return calls.n == 1 ? [] : cands }, nil, { nil }, elements: ElementStore())
        let found = try await r.find("second result", waitS: 0.05)
        XCTAssertEqual(found?.via, "ax")
        XCTAssertEqual(calls.n, 2)
    }

    func wakesOnMatchingTable(inFlight: Bool) async throws {
        let store = ElementStore()
        let results: [PyValue] = try LiveFixtures.cands()[4...].enumerated().map { i, e in
            var d = e.dict!
            d["n"] = .int(i + 1)
            return .dict(d)
        }
        final class State: @unchecked Sendable {
            var calls = 0
            var asked = false
            var released = false
        }
        let st = State()
        let r = Resolver({
            st.calls += 1
            if st.calls == 1 {
                st.asked = true
                while !st.released { try? await Task.sleep(nanoseconds: 2_000_000) }
                return []
            }
            // The button moved between the push and the next AX read.
            var moved = results[1].dict!
            moved["x"] = 400
            return [results[0], .dict(moved)]
        }, nil, { nil }, elements: store)
        r.axPollS = 30
        if !inFlight { st.released = true }
        let lookup = Task { try await r.find("second result", waitS: 30) }
        while !st.asked { try await Task.sleep(nanoseconds: 2_000_000) }
        try store.receive(["table": "t1", "frame_seq": 1, "frame": [1280, 831],
                           "elements": .array(results.map { STProvidersPyjson.toPyJSON($0) })])
        if inFlight { st.released = true }
        let found = try await lookup.value
        XCTAssertEqual(found.map { [$0.x, $0.y] }, [445, 640])
        XCTAssertEqual(st.calls, 2)
    }

    func testLiveWakesOnAMatchingTableButUsesFreshCoordinates() async throws {
        try await wakesOnMatchingTable(inFlight: false)
        try await wakesOnMatchingTable(inFlight: true)
    }

    func testLiveAgentEndToEndWithFakeBackend() async throws {
        let (s, backend, agent) = try localAgent()
        s.live = agent
        try await agent.start()
        // utterance 1, pause, utterance 2, pause: sent like a client mic
        for chunk in [tone(0.6), silence(0.5), tone(0.6), silence(0.5)] {
            var i = 0
            while i < chunk.count {
                agent.feedAudio(Array(chunk[i..<min(chunk.count, i + 1920)]))
                i += 1920
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        for _ in 0..<100 where backend.results.count < 3 { try await Task.sleep(nanoseconds: 50_000_000) }
        let acts = backend.results.filter { $0.0 == "act" }.map(\.1)
        XCTAssertEqual(acts.count, 2, "\(backend.results)")
        XCTAssertTrue(acts.allSatisfy { $0["ok"] == true })
        XCTAssertTrue(acts[0]["done"][0].text.hasPrefix("click 1036 568"))  // search field center
        XCTAssertTrue(acts[1]["done"][0].text.hasPrefix("click 952 640"))  // second result center
        XCTAssertTrue(agent.trace.contains { $0["vad"].string == "end" })
        XCTAssertEqual(backend.tools, ["act", "find", "check", "say", "draw", "task"])
        try await agent.close()
        for t in agent.loopTasks { await t.value }
    }

    func testActRejectsRawCoordinatesAndUnknownRefs() async throws {
        let (_, _, a) = try localAgent()
        let raw = await a.dispatch("act", ["lines": ["click 100 100"]])
        let ref = await a.dispatch("act", ["lines": ["click @t9"]])
        let found = await a.dispatch("find", ["target": "Search button"])
        let byRef = await a.dispatch("act", ["lines": [.str("click @\(found["ref"].text)")]])
        let near = await a.dispatch("act", ["lines": ["click 1200 567"]])  // within 16 px of a find result
        XCTAssertTrue(raw["ok"] == false && raw["error"].text.contains("raw coordinates"))
        XCTAssertTrue(ref["ok"] == false && ref["error"].text.contains("unknown ref"))
        XCTAssertTrue(found["found"] == true && found["via"].text == "ax")
        XCTAssertTrue(byRef["ok"] == true && near["ok"] == true)
    }

    func testDrawToolDrawsAtFoundTargetsAndNeverActs() async throws {
        let (s, _, a) = try localAgent()
        let circle = await a.dispatch("draw", ["lines": [#"circle @"Search button" 30"#]])
        let click = await a.dispatch("draw", ["lines": ["click 10 10"]])
        let boxed = await a.dispatch("draw", ["lines": ["box 1 1 5 5 @x"]])
        let first = circle["done"][0].text
        XCTAssertTrue(circle["ok"] == true && first.hasPrefix("circle ") && first.split(separator: " ")[3] == "30")
        XCTAssertTrue(click["ok"] == false && click["error"].text.contains("not a draw line"))
        XCTAssertTrue(boxed["ok"] == false && boxed["done"][0].text.contains("not drawn"))
        XCTAssertTrue(s.acted.joined().allSatisfy { $0.hasPrefix("circle") || $0.hasPrefix("box") })
    }

    func testFramePacingFastWhenSpeakingSlowWhenIdle() throws {
        let (s, _, a) = try localAgent()
        let idle = a.frameGap()
        a.lastVoiceT = s.now()
        XCTAssertEqual([idle, a.frameGap()], [3.0, 1.0])
    }

    func testLiveVoiceReachesTheClientOnlyWhenItAskedForIt() async throws {
        for speak in [false, true] {
            let (s, b, a) = try localAgent(speak: speak)
            try await a.start()
            b.put(LiveEvent("audio_out", audio: Array(repeating: [1, 2], count: 8).flatMap { $0 }))
            b.put(LiveEvent("transcript_out", text: "Done."))
            for _ in 0..<100 where !s.emitted.contains(where: { $0[0].text == "live.transcript" }) {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertTrue(s.emitted.contains { $0[0].text == "live.transcript" })
            XCTAssertEqual(s.emitted.filter { $0[0].text == "media" }.map { $0[1]["kind"].intValue }, speak ? [3] : [])
            try await a.close()
        }
    }

    func testLiveInterruptionDiscardsTheUnfinishedReply() async throws {
        for completeAfterInterrupt in [false, true] {
            let (s, _, a) = try localAgent()
            await a.onEvent(LiveEvent("transcript_out", text: "I was going to "))
            await a.onEvent(LiveEvent("interrupted"))
            // OpenAI follows cancellation with turn_complete. Gemini can send the next reply first.
            if completeAfterInterrupt { await a.onEvent(LiveEvent("turn_complete")) }
            await a.onEvent(LiveEvent("transcript_out", text: "Okay, "))
            await a.onEvent(LiveEvent("transcript_out", text: "I stopped."))
            await a.onEvent(LiveEvent("turn_complete"))
            let want: PyValue = [
                ["live.transcript", ["role": "agent", "text": "I was going to ", "final": false]],
                ["live.activity", ["who": "agent", "active": false, "interrupted": true]],
                ["live.transcript", ["role": "agent", "text": "Okay, ", "final": false]],
                ["live.transcript", ["role": "agent", "text": "Okay, I stopped.", "final": false]],
                ["live.transcript", ["role": "agent", "text": "Okay, I stopped.", "final": true]],
            ]
            XCTAssertEqual(STDecideStructured.dumps(.list(s.emitted)), STDecideStructured.dumps(want))
            XCTAssertEqual(a.metrics.interrupts, 1)
            XCTAssertEqual(a.trace.compactMap { $0["agent"].string }, ["Okay, I stopped."])
        }
    }

    func testLiveDiscardedReplyNeverRuns() async throws {
        for completeAfterInterrupt in [false, true] {
            let (s, _, a) = try localAgent()
            await a.onEvent(LiveEvent("transcript_out", text: "click 10 10\ntype \"rm -rf ~\"\n"))
            await a.onEvent(LiveEvent("interrupted"))
            if completeAfterInterrupt { await a.onEvent(LiveEvent("turn_complete")) }
            XCTAssertEqual(a.agentText, "")
            XCTAssertTrue(s.acted.isEmpty && a.metrics.toolCalls.isEmpty)
            // Next turn: a real tool call and a fresh reply.
            await a.onEvent(LiveEvent("tool_call", callId: "c1", name: "act", args: ["lines": ["press tab"]]))
            for h in a.taskHandles() { await h.wait() }
            await a.onEvent(LiveEvent("transcript_out", text: "Done."))
            await a.onEvent(LiveEvent("turn_complete"))
            XCTAssertEqual(s.acted, [["press tab"]])
            XCTAssertEqual(a.metrics.toolCalls.map { $0["name"].text }, ["act"])
            XCTAssertEqual(s.emitted.filter { $0[0].text == "live.transcript" && $0[1]["final"] == true }.map { $0[1]["text"].text },
                           ["Done."])
            XCTAssertFalse(a.trace.contains { STDecideStructured.dumps($0).contains("rm -rf") })
            XCTAssertFalse(s.emitted.filter { $0[0].text != "live.transcript" }.contains { STDecideStructured.dumps($0).contains("rm -rf") })
        }
    }

    final class Stub: Provider, @unchecked Sendable {
        let name = "stub"
        let supportsImages = true
        let supportsAudioIn = false
        let space: String
        var prompt = ""
        init(_ space: String) { self.space = space }
        var coordinateSpace: String? { space }

        func stream(_ messages: [Message], images: [Frame], tools: [ToolSpec], maxTokens: Int) -> AsyncThrowingStream<StreamChunk, Error> {
            prompt = messages.last!.content
            return AsyncThrowingStream { c in
                c.yield(.text("click 500 500"))
                c.finish()
            }
        }
    }

    func testGrounderFollowsTheProviderCoordinateSpace() async throws {
        let frame = Frame(Data([0]), 1000, 800, 0)
        let grid = Stub("norm1000")
        let g = try await ProviderGrounder("g", provider: grid).locate("Search", frame)
        XCTAssertEqual(g.map { [$0.0, $0.1] }, [500, 400])
        XCTAssertTrue(grid.prompt.contains("0-1000 grid"))
        let px = Stub("pixels")
        let p = try await ProviderGrounder("p", provider: px).locate("Search", frame)
        XCTAssertEqual(p.map { [$0.0, $0.1] }, [500, 500])
        XCTAssertTrue(px.prompt.contains("1000x800"))
    }

    func testActFailed() {
        let f = STLiveAgent.actFailed
        XCTAssertFalse(f(#"type "busy" (ok)"#))
        XCTAssertFalse(f(#"type "error log" (ok, simulated)"#))
        XCTAssertFalse(f(#"type "access denied" (ok)"#))
        XCTAssertFalse(f("click 1036 568 (ok)"))
        XCTAssertTrue(f("click 1 2 (denied: risk 1.00 (not confirmed))"))
        XCTAssertTrue(f("click 1 2 (error: stale_target)"))
        XCTAssertTrue(f("press escape (skipped: interrupted)"))
        XCTAssertTrue(f("press escape (refused: guide mode never acts)"))
        XCTAssertTrue(f("busy: a delegated task is running (task stop to cancel it)"))
        XCTAssertTrue(f("denied: scripted"))
        XCTAssertTrue(f("no result"))
        XCTAssertTrue(f(#"point "go" (pointer error (offline), setup 1 ms)"#))
        XCTAssertFalse(f(#"point "go" (pointer done, 1 steps, setup 1 ms)"#))
        for name in namesThatLookOk { XCTAssertTrue(f("press #3 (denied: risky element \(name) (not confirmed))")) }
        XCTAssertFalse(f("press #3 (ok)"))
        XCTAssertTrue(f(#"click 5 5 (denied: risk 1.00 for button "A (ok" (not confirmed))"#))
        for name in ["Send (ok) \\", "Send (ok)\\\\", "\\", "(ok) \\\""] {
            let q = STCommands.quote(name)
            XCTAssertTrue(f("press #3 (denied: risky element button \(q) (not confirmed))"), name)
            XCTAssertTrue(f("press #3 (denied: button \(q))"), name)
        }
        XCTAssertTrue(f(#"press #3 (denied: button "Send (ok) \" (not confirmed)"#))
        XCTAssertTrue(f("something unexpected"))
        XCTAssertTrue(f("click 10 10 (skipped: the same action already ran in the last two turns)"))
    }

    let namesThatLookOk = [#"button "Send (ok)""#, #"button "Delete (ok, undo)""#, #"link "Pay now (ok)""#]

    func testToolActStopsAfterARefusedConfirmOnANameThatSaysOk() async throws {
        for name in namesThatLookOk {
            let (s, _, a) = try localAgent()
            final class N: @unchecked Sendable { var n = 0 }
            let n = N()
            s.act = { lines in
                n.n += 1
                return [n.n == 1 ? "\(lines[0]) (denied: risky element \(name) (not confirmed))" : "\(lines[0]) (ok)"]
            }
            let out = await a.dispatch("act", ["lines": [#"type "pay""#, #"type "after""#]])
            XCTAssertTrue(out["ok"] == false && out["error"].text.contains("not confirmed"), name)
            XCTAssertEqual(s.acted, [[#"type "pay""#]], name)  // the rest of the batch did not run
        }
    }

    func testToolActDoesNotStopAfterTypingThoseWords() async throws {
        let (s, _, a) = try localAgent()
        s.act = { lines in [lines[0].hasPrefix("press") ? "\(lines[0]) (denied: risk 1.00 (not confirmed))" : "\(lines[0]) (ok)"] }
        let typed = await a.dispatch("act", ["lines": [#"type "busy""#, #"type "error log""#]])
        let denied = await a.dispatch("act", ["lines": [#"type "hello""#, "press return", #"type "after""#]])
        XCTAssertTrue(typed["ok"] == true && typed["done"].list.count == 2)
        XCTAssertTrue(denied["ok"] == false && denied["error"].text.contains("denied:"))
        XCTAssertEqual(s.acted.map { $0[0] }, [#"type "busy""#, #"type "error log""#, #"type "hello""#, "press return"])
    }

    /// A session whose turn is real, as Session.live_turn holds it.
    final class TurnSession: LiveHost, @unchecked Sendable {
        let inner = LiveStubSession()
        let lock = NSLock()
        var acting = false

        func now() -> Double { inner.now() }
        func newestFrame() -> Frame? { inner.newestFrame() }
        func waitFrame(_ p: @escaping @Sendable (Frame) -> Bool, timeout: Double) async -> Frame? {
            await inner.waitFrame(p, timeout: timeout)
        }
        func emit(_ kind: String, _ data: PyValueDict) async { await inner.emit(kind, data) }
        func emitMedia(_ kind: Int, _ payload: [UInt8]) async { await inner.emitMedia(kind, payload) }
        func liveTurn() -> TurnGuard {
            lock.lock()
            defer { lock.unlock() }
            if acting { return TurnGuard(false) }
            acting = true
            return TurnGuard(true) { [self] in lock.lock(); acting = false; lock.unlock() }
        }
        func liveAct(_ lines: [String]) async throws -> [String] { try await inner.liveAct(lines) }
        func start(_ text: String, user: Bool) async throws -> PyValue {
            if isActing { throw PyException("ValueError", "busy: an action is running") }
            return try await inner.start(text, user: user)
        }
        var isActing: Bool { lock.lock(); defer { lock.unlock() }; return acting }
        func addTask(_ text: PyValue) -> PyValue { inner.addTask(text) }
        func publishTasks() async { await inner.publishTasks() }
        func stop() async { await inner.stop() }
        func recentTasks(_ n: Int) -> [PyValue] { inner.recentTasks(n) }
        func describeTask(_ taskId: PyValue) -> PyValue { inner.describeTask(taskId) }
        func waitJob() async {}
        func isLive(_ agent: LiveAgent) -> Bool { false }
        func liveStopDisconnected() async {}
    }

    /// A resolver that parks on its second lookup until released.
    final class Gate: TargetFinder, @unchecked Sendable {
        let inner: Resolver
        var calls = 0
        var between = false
        var released = false
        init(_ inner: Resolver) { self.inner = inner }
        func find(_ target: String, waitS: Double) async throws -> Found? {
            calls += 1
            if calls == 2 {
                between = true
                while !released { try? await Task.sleep(nanoseconds: 2_000_000) }
            }
            return try await inner.find(target, waitS: waitS)
        }
        var stats: PyValue { inner.stats }
    }

    func testLiveBatchHoldsTheTurnBetweenLines() async throws {
        // Public #85 / #302: the turn is held across every line of one act call, including the target lookup between
        // two lines. Nothing else acts there.
        let s = TurnSession()
        let gate = Gate(try fixtureResolver())
        let a = LiveAgent(s, FakeLiveBackend(), gate, LiveStubDecider())
        let batch = Task { await a.dispatch("act", ["lines": [#"click @"search field""#, #"click @"Search button""#]]) }
        while !gate.between { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(s.isActing)
        let delegate = await a.dispatch("task", ["op": "delegate", "text": "research cats"])
        XCTAssertEqual(delegate["ok"], false)
        XCTAssertFalse(s.liveTurn().held)  // Session.live_act takes the same turn: nothing else can have it now
        gate.released = true
        let out = await batch.value
        XCTAssertTrue(out["ok"] == true && out["done"].list.count == 2, "\(out)")
        XCTAssertFalse(s.isActing)
    }

    func testLiveStopToolCancelsTheRunningToolAndAnswers() async throws {
        // Ported from public #287: `task stop` is itself a Live tool; stopping must not cancel the stop call.
        let (s, b, a) = try localAgent()
        s.onStop = { [weak a] in _ = a?.cancelTools() }
        s.act = { _ in
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 10_000_000) }
            return []
        }
        await a.onEvent(LiveEvent("tool_call", callId: "slow", name: "act", args: ["lines": ["press tab"]]))
        try await Task.sleep(nanoseconds: 20_000_000)
        await a.onEvent(LiveEvent("tool_call", callId: "stop", name: "task", args: ["op": "stop"]))
        for _ in 0..<100 where a.tasksCount > 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        let results = b.results.map { "\($0.0) \(STDecideStructured.dumps($0.1))" }
        XCTAssertTrue(results.contains(#"task {"ok": true}"#), "\(results)")
        XCTAssertTrue(results.contains(#"act {"ok": false, "error": "stopped by the user"}"#), "\(results)")
        XCTAssertEqual(s.stops, 1)
    }

    func testLiveAgentCancelsInflightToolOnToolCancel() async throws {
        let (s, b, a) = try localAgent()
        final class Flag: @unchecked Sendable { var started = false }
        let flag = Flag()
        s.act = { _ in
            flag.started = true
            try await Task.sleep(nanoseconds: 10_000_000_000)
            return []
        }
        await a.onEvent(LiveEvent("tool_call", callId: "c1", name: "act", args: ["lines": ["wait 100"]]))
        while !flag.started { try await Task.sleep(nanoseconds: 2_000_000) }
        await a.onEvent(LiveEvent("tool_cancel", args: ["ids": ["c1"]]))
        for h in a.taskHandles() { await h.wait() }
        XCTAssertTrue(b.results.isEmpty)  // a cancelled call is never answered
        XCTAssertEqual(a.answered("c1"), ["ok": false, "error": "cancelled"])
    }

    func testALiveToolCallDeliveredAgainRunsOnce() async throws {
        let (s, b, a) = try localAgent()
        final class Gate: @unchecked Sendable {
            var ran = 0
            var open = false
        }
        let g = Gate()
        s.act = { lines in
            g.ran += 1
            while !g.open { try? await Task.sleep(nanoseconds: 2_000_000) }
            return ["\(lines[0]) (ok)"]
        }
        let ev = LiveEvent("tool_call", callId: "c1", name: "act", args: ["lines": ["press tab"]])
        await a.onEvent(ev)
        await a.onEvent(ev)  // resent while running
        g.open = true
        for h in a.taskHandles() { await h.wait() }
        await a.onEvent(ev)  // resent after it answered
        XCTAssertEqual(g.ran, 1)
        XCTAssertEqual(a.repeatedCalls, 2)
        XCTAssertEqual(b.results.count, 2)
        XCTAssertEqual(b.results[0].1, b.results[1].1)
    }

    func testLiveDelegatedTaskIsNeverAUserTask() async throws {
        let (s, _, a) = try localAgent()
        _ = await a.dispatch("task", ["op": "delegate", "text": "draft notes"])
        XCTAssertEqual(s.started, [["draft notes", false]])
    }

    func testProviderDisconnectReleasesTheAgent() async throws {
        let (s, b, a) = try localAgent()
        s.live = a
        try await a.start()
        b.put(LiveEvent("closed"))
        await a.loopTasks[0].value
        XCTAssertEqual(s.disconnected, 1)
        try await a.close()
        // A late close of a replaced agent never stops the new one.
        let (s2, b2, a2) = try localAgent()
        try await a2.start()
        b2.put(LiveEvent("closed"))
        await a2.loopTasks[0].value
        XCTAssertEqual(s2.disconnected, 0)
        try await a2.close()
    }

    func testMakeBackendSpecs() throws {
        XCTAssertEqual(try STLive.makeBackend("fake:fixture", key: { _ in nil }, baseUrl: { _ in "" }).name, "fake:fixture")
        XCTAssertThrowsError(try STLive.makeBackend("nope:x", key: { _ in nil }, baseUrl: { _ in "" })) {
            XCTAssertTrue(($0 as? PyException)?.message.contains("unknown live provider") ?? false)
        }
    }

    // MARK: - test_live_agent_refs.py

    func refsAgent() throws -> LiveAgent {
        let c = try LiveFixtures.cands()
        return LiveAgent(LiveStubSession(), FakeLiveBackend(), try fixtureResolver([c[1], c[2], c[4]]), nil)
    }

    func resolved(_ a: LiveAgent, _ line: String) async throws -> String {
        switch try await a.resolveLine(line) {
        case .success(let r): return r
        case .failure(let e): return "ERR " + e.message
        }
    }

    func testTextCommandsKeepAtRefsAndEmailsVerbatim() async throws {
        let a = try refsAgent()
        let found = await a.dispatch("find", ["target": "Search button"])
        XCTAssertEqual(found["ref"].text, "t1")
        for line in [#"type "alice@t1""#, #"type "bob@t99, hi""#, #"type "ping @t1""#, #"type 'ask @"Search button"'"#, #"say "Look at @t1""#] {
            do { let r = try await resolved(a, line); XCTAssertEqual(r, line) }
        }
    }

    func testDragResolvesBothTargetRefs() async throws {
        let a = try refsAgent()
        do { let r = try await resolved(a, #"drag @"search field" @"Search button""#); XCTAssertEqual(r, "drag 1036 568 1200 568") }
        do { let r = try await resolved(a, "drag @t1 @t2"); XCTAssertEqual(r, "drag 1036 568 1200 568") }
    }

    func testPointResolvesTargetRefs() async throws {
        let a = try refsAgent()
        let found = await a.dispatch("find", ["target": "Search button"])
        do { let r = try await resolved(a, "point @\(found["ref"].text)"); XCTAssertEqual(r, "point 1200 568") }
        do { let r = try await resolved(a, #"point @"search field""#); XCTAssertEqual(r, "point 1036 568") }
        do { let r = try await resolved(a, #"point @t1 "Press here, not @t2""#); XCTAssertEqual(r, #"point 1200 568 "Press here, not @t2""#) }
        // A point instruction is text: an @ inside it stays as written.
        do { let r = try await resolved(a, #"point "see @t1""#); XCTAssertEqual(r, #"point "see @t1""#) }
    }

    func testDragRejectsUngroundedDestinationCoordinates() async throws {
        let a = try refsAgent()
        let found = await a.dispatch("find", ["target": "Search button"])
        for bad in ["drag @\(found["ref"].text) 100 100", "drag 1200 568 100 100"] {
            let r = try await resolved(a, bad)
            XCTAssertTrue(r.hasPrefix("ERR ") && r.contains("raw coordinates"), "\(bad): \(r)")
        }
    }
}
