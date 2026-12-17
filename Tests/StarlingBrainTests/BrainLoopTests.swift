// Brain/Loop.swift against the Python: every scenario of brain_loop.json (docs/starling-port/recorders/brain_loop.py),
// whole runs with the fakes held to what the Python loop decided; and the loop tests of tests/test_brain.py,
// test_stream_repeats.py, test_cli_stops_on_refusal.py and test_stop_before_send.py that check timing, ordering and
// cancellation, ported.

import StarlingBrain
import Foundation
import XCTest

let telemetryKeep: [String: [String]?] = [
    "rejected": nil, "after_done": nil, "stream_diverged": nil, "stream_gap": nil, "guide_refused": nil,
    "background_refused": nil, "draw_refused": nil, "stroke_limit": nil, "repeat_skipped": nil, "stop_skipped": nil,
    "asked": nil, "done_check": nil, "run_done": nil, "early_done": ["turn"],
    "turn": ["turn", "frame_seq", "context", "elements"],
    "turn_done": ["turn", "commands", "text", "prose", "repeated_chunks", "reordered_chunks", "restarts"],
    "interrupt": nil, "interrupt_ignored": nil, "decision_error": nil, "provider_error": nil,
]

@BrainActor
func spec(of s: STPyJSON) -> BrainSpec {
    var spec = BrainSpec((s["scripts"]?.array ?? []).map { $0.string! })
    spec.chunk = s["chunk"]?.int ?? 100_000
    spec.unreliableSeed = s["unreliable_seed"]?.int
    spec.restartAfter = s["restart_after"]?.int
    if let a = s["answers"] { spec.answers = a.isNull ? nil : a.object } else { spec.answers = ["risk": 0, "step_done": 0.9] }
    spec.deciderMode = s["mode"]?.string ?? s["decider_mode"]?.string
    let cfg = BrainConfig(maxTurns: 3)
    for (k, v) in s["cfg"]?.object ?? STPyDict() {
        switch k {
        case "max_turns": cfg.maxTurns = v.int!
        case "dry_run": cfg.dryRun = v.bool!
        case "app_response_timeout_s": cfg.appResponseTimeoutS = v.number!
        case "early_done_threshold": cfg.earlyDoneThreshold = v.number
        case "verify_done": cfg.verifyDone = v.bool!
        case "guide": cfg.guide = v.bool!
        case "draw": cfg.draw = v.bool!
        case "background": cfg.background = v.bool!
        case "app_client": cfg.appClient = v.bool!
        case "platform": cfg.platform = v.string
        case "coordinate_space": cfg.coordinateSpace = v.string!
        case "language": cfg.language = v.string!
        default: fatalError("cfg \(k)")
        }
    }
    spec.cfg = cfg
    if let g = s["gate"] {
        spec.gatePlatform = g["platform"]?.string
        spec.gateLive = g["live"]?.bool ?? false
        spec.gateConfirmations = g["confirmations"]?.bool ?? true
        spec.confirm = g["confirm"]?.bool
    }
    spec.executorLive = s["executor_live"]?.bool ?? false
    switch s["screen_moves"] {
    case .string("each")?: spec.moves = .each
    case .int(let n)?: spec.moves = .first(n)
    default: spec.moves = .never
    }
    if let f = s["frame"]?.array { spec.frame = (f[0].int!, f[1].int!) }
    spec.withDisplay = s["display"]?.bool ?? true
    return spec
}

@BrainActor
func observe(_ s: STPyJSON) async throws -> STPyDict {
    let made = try makeBrain(spec(of: s))
    let b = made.brain
    b.hints += (s["hints"]?.array ?? []).map { $0.string! }
    b.transcript += (s["transcript"]?.array ?? []).map { $0.string! }
    if let c = s["cursor"]?.array {
        let (x, y) = (c[0].number!, c[1].number!)
        b.cursor = { (x, y) }
    }
    let r = try await b.run(s["task"]?.string ?? "t")
    func strs(_ xs: [String]) -> STPyJSON { .array(xs.map { .string($0) }) }
    func opt(_ x: Double?) -> STPyJSON { x.map { .float($0) } ?? .null }
    var o = STPyDict()
    o["result"] = .array([.string(r.status), .string(r.summary), .int(r.turns), .int(r.commands),
                          r.error.map { .string($0) } ?? .null, opt(r.verifiedP), .string(r.failedModel)])
    o["timings"] = .array(r.timings.map { t in
        var e = t.extra
        e["risk_ms"] = nil
        e["app_frame_seq"] = nil
        return .array([.string(t.command), .int(t.turn), .int(t.index), .object(e)])
    })
    o["calls"] = .array(made.provider.calls.map { c in
        .array([.string(c.messages[0].content), .string(c.messages[1].content), .int(c.images)])
    })
    o["posted"] = strs(made.posted.map { $0.describe() })
    o["confirmed"] = strs(b.confirmed)
    o["feedback"] = strs(b.feedback)
    o["said"] = strs(b.said)
    o["tasks"] = .array(try b.tasks.list().map { .array([.int($0.id), .string($0.title), .string($0.status)]) })
    o["notes"] = strs(try b.tasks.notes())
    o["held"] = .string(made.executor.held.describe())
    o["gate_held"] = strs(made.gate.held.sorted { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) })
    o["takeovers"] = .int(b.takeovers)
    o["decider"] = .array((made.decider?.calls ?? []).filter { $0.questions != ["risk"] }.map {
        .array([strs($0.questions), .int($0.images), .string($0.text)])
    })
    o["asked"] = strs(made.asked.all)
    var tele = STPyDict()
    for ev in made.telemetryEvents() {
        guard let ty = ev["type"]?.string, let keep = telemetryKeep[ty] else { continue }
        var fields = STPyDict()
        for (k, v) in ev where k != "t" && k != "type" && (keep == nil || keep!.contains(k)) { fields[k] = v }
        var list = tele[ty]?.array ?? []
        list.append(.object(fields))
        tele[ty] = .array(list)
    }
    o["telemetry"] = .object(tele)
    return o
}

final class BrainLoopTests: XCTestCase {
    func testEveryRecordedScenarioRunsAsInThePython() async throws {
        let fx = try FoundationsFixtures.load("brain_loop")
        let scenarios = fx["scenarios"]?.array ?? []
        XCTAssertGreaterThanOrEqual(scenarios.count, 70)
        var bad: [String] = []
        for sc in scenarios {
            let name = sc["name"]!.string!
            let got = try await StarlingBrainTests.observe(sc["spec"]!)
            for (k, want) in sc["observed"]!.object! where got[k] != want {
                bad.append("\(name).\(k):\n  swift:  \(FoundationsFixtures.label(got[k] ?? .null))\n  python: \(FoundationsFixtures.label(want))")
            }
        }
        XCTAssertTrue(bad.isEmpty, "\(bad.count) differences:\n" + bad.prefix(40).joined(separator: "\n"))
    }

    // MARK: test_brain.py

    @BrainActor func testCommandsDispatchWhileModelIsStillStreaming() async throws {
        var s = BrainSpec(["click 10 10\n" + String(repeating: "x", count: 200) + "\ndone \"ok\"\n"])
        s.delayS = 0.005
        let m = try makeBrain(s)
        let r = try await m.brain.run("test")
        XCTAssertEqual(r.status, "done")
        let doneAt = try XCTUnwrap(m.provider.timing?.doneAt)
        XCTAssertGreaterThan(m.brain.clock.fromMono(doneAt) - r.timings[0].dispatchedT!, 0.1)
        XCTAssertEqual(m.posted.prefix(3).map(\.kind), ["mouse_move", "mouse_down", "mouse_up"])
    }

    @BrainActor func testLinesAfterDoneNeverRun() async throws {
        let m = try makeBrain(BrainSpec(["click 10 10\ndone \"ok\"\nclick 20 20\ntype \"late\"\n"]))
        let r = try await m.brain.run("test")
        XCTAssertTrue(r.status == "done" && r.commands == 2)
        XCTAssertEqual(r.timings.map(\.command), ["click 10 10", "done \"ok\""])
        XCTAssertEqual(m.clicks, 1)
        XCTAssertTrue(m.typed.isEmpty)
    }

    @BrainActor func testCancelledRunReleasesHeldInput() async throws {
        var s = BrainSpec(["hold shift\n" + String(repeating: "x", count: 2000) + "\n"])
        s.delayS = 0.01
        let m = try makeBrain(s)
        let run = Task { @BrainActor in try await m.brain.run("t") }
        for _ in 0..<200 {
            try await Task.sleep(nanoseconds: 10_000_000)
            if m.executor.held.keys == ["shift"] { break }
        }
        XCTAssertEqual(m.executor.held.keys, ["shift"])
        run.cancel()
        let r = await run.result
        if case .success = r { XCTFail("the cancelled run returned") }
        XCTAssertEqual(m.executor.held.keys, [])
        XCTAssertEqual(m.posted.last?.kind, "key_up")
        XCTAssertEqual(m.posted.last?.key, "shift")
    }

    @BrainActor func testKillSwitchStopsRun() async throws {
        var s = BrainSpec([String(repeating: "click 1 1\n", count: 50)])
        s.delayS = 0.01
        let m = try makeBrain(s)
        let ks = m.killswitch, backend = m.backend
        Task.detached {
            while backend.posted.isEmpty { await Task.yield() }
            ks.trigger("test")
        }
        let r = try await m.brain.run("t")
        XCTAssertEqual(r.status, "stopped")
        XCTAssertLessThan(r.timings.count, 50)
    }

    @BrainActor func testTargetDeciderSeesTheNewestFrame() async throws {
        var s = BrainSpec(["done \"ok\"\n"])
        s.cfg.verifyDone = false
        let m = try makeBrain(s)
        m.brain.cursor = { (50, 30) }
        m.brain.axChain = { _, _ in [AXElement("AXButton", "Save"), AXElement("AXWindow", "Editor")] }
        m.brain.transcript.append("What does this do?")
        m.ring.push(Frame(Data("new screen".utf8), 1280, 831, 0, display: brainDisplay))
        _ = try await m.brain.run("Explain the control")
        let calls = m.decider!.calls
        XCTAssertEqual(calls.first?.questions, ["target"])
        XCTAssertEqual(calls.first?.text, "User said: What does this do?")
        XCTAssertTrue(m.brain.hints.contains { $0.hasPrefix("User most likely means: Button 'Save'") })
    }

    @BrainActor func testEarlyStepDoneEndsTaskBeforeTheNextTurnActs() async throws {
        var s = BrainSpec(["click 10 10\n", "click 20 20\ndone \"x\"\n"])
        s.cfg.appResponseTimeoutS = 0.05
        s.cfg.dryRun = false
        let m = try makeBrain(s)
        m.decider!.delayS = 0.05
        let r = try await m.brain.run("t")
        XCTAssertTrue(r.status == "done" && r.verifiedP == 0.9 && r.turns == 1)
        XCTAssertTrue(r.summary.contains("step_done"))
        XCTAssertEqual(m.provider.calls.count, 2)
        XCTAssertEqual(m.clicks, 1)
        XCTAssertEqual(r.timings.map(\.command), ["click 10 10"])
    }

    /// Murmur in Live: an answer alone is typed in Murmur's own box, which no screenshot shows, so done needs no
    /// screen check; the check said "not done yet" and the model answered again, turn after turn (17 Dec).
    @BrainActor func testAnAnswerShownOffScreenNeedsNoScreenCheck() async throws {
        defer { Brain.answersShownOffScreen = false }
        func spec() -> BrainSpec {
            var s = BrainSpec(Array(repeating: "answer \"Nifty is up 0.6% today\"\ndone \"Nifty is up 0.6% today\"\n", count: 4))
            s.answers = ["risk": 0, "step_done": 0.1]  // the screen doesn't show it
            s.cfg.dryRun = false
            s.cfg.draw = true
            s.cfg.maxTurns = 3
            return s
        }
        Brain.answersShownOffScreen = true
        let shown = try makeBrain(spec())
        let r = try await shown.brain.run("what is nifty at")
        XCTAssertEqual(r.status, "done")
        XCTAssertEqual(r.turns, 1, "answered once")
        XCTAssertEqual(shown.provider.calls.count, 1)

        // A highlight: drawn once, not again and again.
        var box = spec()
        box.scripts = Array(repeating: "box 100 100 200 40 \"Total reactions\"\ndone \"Highlighted the total reactions\"\n", count: 4)
        let highlighted = try makeBrain(box)
        let r3 = try await highlighted.brain.run("highlight the total reactions")
        XCTAssertEqual(r3.status, "done")
        XCTAssertEqual(highlighted.provider.calls.count, 1, "highlighted once")

        // A click still has its effect checked on screen.
        var click = spec()
        click.scripts = Array(repeating: "click 10 10\ndone \"Opened it\"\n", count: 4)
        let clicked = try makeBrain(click)
        let r4 = try await clicked.brain.run("open it")
        XCTAssertNotEqual(r4.status, "done")

        Brain.answersShownOffScreen = false  // Starling as it was: the answer card is on screen, so it's checked there
        let checked = try makeBrain(spec())
        let r2 = try await checked.brain.run("what is nifty at")
        XCTAssertNotEqual(r2.status, "done")
    }

    @BrainActor func testSmallChangesAndNewWindows() throws {
        let m = try makeBrain(BrainSpec(["done \"x\"\n"]))
        let f = Frame(Data(), 1000, 500, 0)
        f.meta["changed_rect"] = .array([])
        XCTAssertTrue(m.brain._smallChange(f))
        f.meta["changed_rect"] = [0, 0, 50, 50]
        XCTAssertTrue(m.brain._smallChange(f))
        f.meta["changed_rect"] = [0, 0, 400, 300]
        XCTAssertFalse(m.brain._smallChange(f))
        f.meta["changed_rect"] = nil
        XCTAssertFalse(m.brain._smallChange(f))
        let base = Frame(Data(), 1000, 500, 0, meta: ["windows": 1])
        let g = Frame(Data(), 1000, 500, 1, meta: ["changed_rect": [10, 10, 40, 20], "windows": 1])
        XCTAssertTrue(m.brain._smallChange(g, base))
        g.meta["windows"] = 2
        XCTAssertFalse(m.brain._smallChange(g, base))
        let h = Frame(Data(), 1000, 560, 1, meta: ["changed_rect": [10, 10, 40, 20], "windows": 1])
        XCTAssertFalse(m.brain._smallChange(h, base))
    }

    @BrainActor func testTimingTableNamesTheClocks() async throws {
        let m = try makeBrain(BrainSpec(["done \"finished\"\n"]))
        let r = try await m.brain.run("t")
        let table = STBrainLoop.timingTable(r.timings)
        XCTAssertTrue(table.contains("obs") && table.contains("done"))
    }

    // MARK: test_stream_repeats.py

    @BrainActor func testTheBrainRunsEachLineOnceFromAnUnreliableProvider() async throws {
        let plan = "click 100 200\ntype \"cats\"\nclick 300 400\npress return\ndone \"searched\"\n"
        for seed in 0..<12 {
            var s = BrainSpec.live([plan])
            s.cfg.maxTurns = 1
            s.unreliableSeed = seed
            let m = try makeBrain(s)
            let r = try await m.brain.run("search for cats")
            XCTAssertEqual(m.clicks, 2, "seed \(seed)")
            XCTAssertEqual(m.typed, ["cats"])
            XCTAssertEqual(r.timings.map(\.command),
                           ["click 100 200", "type \"cats\"", "click 300 400", "press return", "done \"searched\""])
        }
    }

    // MARK: test_cli_stops_on_refusal.py, test_stop_before_send.py

    @BrainActor func testEscTwiceMidDragLetsGoWhereTheMouseWentDown() async throws {
        var s = BrainSpec.live(["move 10 72\nhold mouse\nmove 70 74\nwait 200\nmove 90 74\ndone \"x\"\n"])
        s.cfg.maxTurns = 3
        s.answers = ["risk": 0, "step_done": 0.9]
        let m = try makeBrain(s)
        let ks = m.killswitch, backend = m.backend
        m.executor.after = { _ in
            if backend.posted.contains(where: { $0.kind == "mouse_drag" }) && !ks.stopped { ks.trigger("Esc pressed twice") }
        }
        let r = try await m.brain.run("drag")
        XCTAssertEqual(r.status, "stopped")
        let p = m.posted
        XCTAssertEqual(p[0].kind, "mouse_move")
        XCTAssertEqual(p.filter { $0.kind == "mouse_down" }.count, 1)
        let (back, up) = (p[p.count - 2], p[p.count - 1])
        XCTAssertEqual([back.kind, up.kind], ["mouse_drag", "mouse_up"])
        XCTAssertTrue(back.x == p[0].x && back.y == p[0].y && up.x == p[0].x && up.y == p[0].y)
    }

    @BrainActor func testTakeoverWhileTheGateDecidesSkipsTheTypingLine() async throws {
        var s = BrainSpec.live(["type \"" + String(repeating: "x", count: 45) + "\"\npress return\ndone \"filled\"\n"])
        s.cfg.maxTurns = 3
        s.answers = ["risk": 0, "step_done": 0.9]
        s.executorLive = true
        let m = try makeBrain(s)
        let b = m.brain
        m.decider!.onRisk = { b.interrupt("user mouse_move") }
        _ = try await m.brain.run("fill the form")
        XCTAssertTrue(m.posted.isEmpty)
        XCTAssertTrue(m.brain.confirmed.contains { $0.hasPrefix("type") && $0.hasSuffix("(skipped: interrupted)") })
    }

    @BrainActor func testTheKeysThatAnswerATerminalConfirmationAreNotATakeover() throws {
        let m = try makeBrain(BrainSpec(["done \"x\"\n"]))
        let b = m.brain
        let now = STClock.monotonic()
        b.setAnswering(true, at: now - 1)
        b.interrupt(STBrainLoop.ANSWER_KEY, keycode: 16, at: now)
        XCTAssertTrue(!b.interrupted.isSet && b.takeovers == 0)
        b.setAnswering(false, at: now)
        // A Return just after the prompt closed is still its answer; any other key is a takeover.
        b.interrupt(STBrainLoop.ANSWER_KEY, keycode: STBrainLoop.RETURN_KEYCODES.min()!, at: now + 0.05)
        XCTAssertFalse(b.interrupted.isSet)
        b.interrupt(STBrainLoop.ANSWER_KEY, keycode: 0, at: now + 0.05)
        XCTAssertTrue(b.interrupted.isSet && b.takeovers == 1)
        // A key pressed before the prompt opened is a takeover even while it is open.
        b.interrupted.clear()
        b.setAnswering(true, at: now)
        b.interrupt(STBrainLoop.ANSWER_KEY, keycode: 16, at: now - 2)
        XCTAssertTrue(b.interrupted.isSet && b.takeovers == 2)
        b.interrupt("needs_replan")
        XCTAssertEqual(b.takeovers, 2)
    }

    @BrainActor func testATypedYesAtThePromptRunsTheLineAndIsNotATakeover() async throws {
        var s = BrainSpec.live(["type \"sample\"\n"])
        s.cfg.maxTurns = 1
        s.answers = ["risk": 4, "step_done": 0.9]
        s.gateLive = true
        let m = try makeBrain(s)
        let b = m.brain
        m.gate.confirm = { _, _ in
            b.interrupt(STBrainLoop.ANSWER_KEY, keycode: 16)  // the "y" the terminal reads
            return true
        }
        _ = try await m.brain.run("type it")
        XCTAssertEqual(m.typed, ["sample"])
        XCTAssertEqual(b.takeovers, 0)
    }

    // MARK: module functions

    func cmd(_ line: String) -> Command { STCommands.parseLine(line, width: 1280, height: 800)!.command! }

    func testFocusShortcutsAndAppNames() throws {
        XCTAssertTrue(STBrainLoop.movesFocus(cmd("click 1 1")) && STBrainLoop.movesFocus(cmd("press tab")))
        XCTAssertTrue(STBrainLoop.movesFocus(cmd("hold a")) && STBrainLoop.movesFocus(cmd("release all")))
        XCTAssertFalse(STBrainLoop.movesFocus(cmd("press shift")) || STBrainLoop.movesFocus(cmd("hold cmd")))
        XCTAssertFalse(STBrainLoop.movesFocus(cmd("scroll 1 1 0 3")))
        XCTAssertTrue(try STBrainLoop.globalShortcut(cmd("press cmd+space"), "macos"))
        XCTAssertFalse(try STBrainLoop.globalShortcut(cmd("press cmd+space"), "windows"))
        XCTAssertTrue(try STBrainLoop.globalShortcut(cmd("press win"), "windows"))
        XCTAssertTrue(try STBrainLoop.globalShortcut(cmd("press alt+tab"), "linux"))
        XCTAssertTrue(try STBrainLoop.globalShortcut(cmd("press rightcmd+tab"), "macos"))
        XCTAssertFalse(try STBrainLoop.globalShortcut(cmd("press control+space"), "linux"))
        XCTAssertThrowsError(try STBrainLoop.globalShortcut(cmd("press a"), "beos"))
        XCTAssertTrue(STBrainLoop.sameApp("Chrome", "Google Chrome") && STBrainLoop.sameApp("Downloads", "Finder"))
        XCTAssertTrue(STBrainLoop.sameApp("Safari.app", "safari"))
        XCTAssertFalse(STBrainLoop.sameApp("Mail", "Notes") || STBrainLoop.sameApp("", "Notes"))
    }
}
