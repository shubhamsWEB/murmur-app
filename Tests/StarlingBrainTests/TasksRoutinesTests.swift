// Routines (port of Starling's src/starling/tasks/routines.py, MIT) against what the Python did: routines_tests.json
// (every call Starling's routine tests made) and routines_sweeps.json (sweeps of lines, words, documents, live tables
// and recordings), recorded by docs/starling-port/recorders/routines_*.py, the same fixtures the Rust port's
// tests/routines_fixtures.rs reads. Then Starling's routine tests (test_routine_steps.py and the routine-level parts of
// test_routine_replay_asks_again.py), ported; the server-level replays wait for server.routines' port.

import Foundation
import XCTest
@testable import StarlingBrain

final class TasksRoutinesTests: XCTestCase {
    typealias F = GateFixtures
    typealias R = STTasksRoutines

    override func setUp() {
        super.setUp()
        // A test of the Python suite set STARLING_TEST_TOKEN (redact() scrubs its value); the replays set it too.
        STRedact.environment = { ProcessInfo.processInfo.environment.merging(["STARLING_TEST_TOKEN": "synthetic-value"]) { a, _ in a } }
        STActKeys.hostIsWindows = false
    }

    override func tearDown() {
        STRedact.environment = { ProcessInfo.processInfo.environment }
        super.tearDown()
    }

    static func step(_ v: STPyJSON) -> Step {
        Step(v["action"]!.string!, v["role"]!.string!, v["label"]!.string!, v["word"]?.int)
    }

    static func stepJSON(_ s: Step) -> STPyJSON {
        ["action": .string(s.action), "role": .string(s.role), "label": .string(s.label), "word": s.word.map(STPyJSON.int) ?? .null]
    }

    static func table(_ v: STPyJSON) -> ElementTable {
        ElementTable(v["table"]!.string!, v["frame_seq"]!.int!, v["width"]!.int!, v["height"]!.int!,
                     v["elements"]!.array!.map { ($0.array![0].int!, $0.array![1].object!) }, truncated: v["truncated"]!.bool!)
    }

    static func cmdJSON(_ c: Command) -> STPyJSON {
        var d: STPyDict = ["verb": .string(c.verb), "args": .object(c.args), "raw": .string(c.raw)]
        if let s = c.source { d["source"] = .string(s) }
        return .object(d)
    }

    static func result(_ body: () throws -> STPyJSON) -> STPyJSON {
        do { return ["out": try body()] } catch let e as STPyValueError { return ["error": .string(e.description)] } catch {
            return ["error": .string("\(error)")]
        }
    }

    static func want(_ rec: STPyJSON) -> STPyJSON {
        if let e = rec["error"] { return ["error": e.string == "AttributeError" ? "invalid routine step" : e] }
        return ["out": rec["out"] ?? .null]
    }

    func replay(_ name: String) throws {
        let f = try F.load(name)
        var diffs: [String] = []
        let funcs = f["functions"]!.array!
        for rec in funcs {
            let a = rec["args"]!.array!
            let got: STPyJSON
            switch rec["fn"]!.string! {
            case "_public_line": got = ["out": .bool(R.publicLine(a[0], a[1].int!))]
            case "_search_field": got = ["out": .bool(R.searchField(a[0]))]
            case "_word": got = Self.result { .string(try R.word(a[0].string!, a[1])) }
            case "_valid_goal": got = ["out": .bool(R.validGoal(a[0], a[1]))]
            default: XCTFail("unknown function \(rec["fn"]!)"); continue
            }
            if got != Self.want(rec) { diffs.append("\(rec["fn"]!)(\(rec["args"]!)): \(got), Python \(Self.want(rec))") }
        }
        F.report("\(name) functions", funcs.count, diffs)
        diffs = []
        let reads = f["reads"]!.array!
        for rec in reads {
            let got = rec["kind"] == "step"
                ? Self.result { Self.stepJSON(try Step.read(rec["data"]!, rec["request"]!.string!)) }
                : Self.result { try Routine.read(rec["data"]!).payload() }
            if got != Self.want(rec) { diffs.append("\(rec["kind"]!) read \(rec["data"]!): \(got), Python \(Self.want(rec))") }
        }
        F.report("\(name) reads", reads.count, diffs)
        diffs = []
        let resolves = f["resolves"]!.array!
        for rec in resolves {
            let s = Self.step(rec["step"]!)
            let t = Self.table(rec["table"]!)
            let got = Self.result { try s.resolve(t, rec["request"]!.string!).map(Self.cmdJSON) ?? .null }
            if got != Self.want(rec) { diffs.append("resolve \(rec["step"]!) on \(rec["table"]!): \(got), Python \(Self.want(rec))") }
        }
        F.report("\(name) resolves", resolves.count, diffs)
        diffs = []
        let recs = f["recordings"]!.array!
        var ops = 0
        for rec in recs {
            let r = Recording(rec["request"]!.string!, rec["target"]!.string!)
            if let steps = rec["steps"]?.array { r.steps = steps.map(Self.step) }
            if let e = rec["eligible"]?.bool { r.eligible = e }
            for op in rec["ops"]!.array! {
                ops += 1
                if op["op"] == "acknowledge" {
                    let c = F.command(op["cmd"]!)
                    r.acknowledge(c, hit: op["hit"] == .null ? nil : op["hit"])
                    let steps = STPyJSON.array(r.steps.map(Self.stepJSON))
                    if steps != op["steps"]! || .bool(r.eligible) != op["eligible"]! {
                        diffs.append("acknowledge \(c.raw) hit \(op["hit"]!) in \(rec["request"]!): \(steps) \(r.eligible), Python \(op["steps"]!) \(op["eligible"]!)")
                        break
                    }
                } else {
                    let got = r.candidate(op["status"]!.string!)?.payload() ?? .null
                    if got != op["out"]! { diffs.append("candidate \(op["status"]!) of \(rec["request"]!): \(got), Python \(op["out"]!)") }
                }
            }
        }
        F.report("\(name) recordings (\(ops) calls)", recs.count, diffs)
        if let actionable = f["actionable"]?.array {
            XCTAssertEqual(Set(actionable.map { $0.string! }), STElements.ACTIONABLE)
        }
    }

    func testEveryCallThePythonRoutineTestsMadeGivesTheSameAnswer() throws { try replay("routines_tests.json") }

    func testRoutineSweepsMatchPython() throws { try replay("routines_sweeps.json") }

    // MARK: - test_routine_steps.py

    let field: STPyJSON = ["n": 1, "role": "AXTextField", "placeholder": "Search", "x": 4, "y": 10, "w": 80, "h": 16]
    let button: STPyJSON = ["n": 2, "role": "AXButton", "title": "Search", "x": 90, "y": 10, "w": 30, "h": 16]

    func with(_ base: STPyJSON, _ extra: STPyDict) -> STPyJSON {
        var d = base.object!
        for (k, v) in extra { d[k] = v }
        return .object(d)
    }

    func table(_ els: [STPyJSON], seq: Int = 1, truncated: Bool = false) -> ElementTable {
        try! STElements.parseTable(["table": .string("table\(seq)"), "frame_seq": .int(seq), "frame": [128, 96],
                                    "elements": .array(els), "truncated": .bool(truncated)])
    }

    func command(_ line: String, _ els: [STPyJSON] = []) -> Command {
        STCommands.parseLine(line, width: 128, height: 96, elements: table(els))!.command!
    }

    func search() -> Recording {
        let r = Recording("search for Jev", "FixtureApp")
        r.acknowledge(command("type #1 \"Jev\"", [with(field, ["value": "earlier query"])]))
        r.acknowledge(command("press #2", [button]))
        return r
    }

    func testRecordOnlyTheRequestAndPortableReferences() throws {
        let plan = search().candidate("done")!
        let doc = plan.payload()
        XCTAssertEqual(doc["steps"]!, [["action": "type", "role": "AXTextField", "label": "Search", "word": 3],
                                       ["action": "press", "role": "AXButton", "label": "Search"]])
        let encoded = STPy.jsonDumps(doc)
        XCTAssertEqual(encoded.components(separatedBy: "Jev").count - 1, 1)
        XCTAssertFalse(encoded.contains("earlier query") || encoded.contains("#"))
        let restored = try Routine.read(try STPy.jsonLoads(encoded))
        let live = table([with(field, ["n": 8]), with(button, ["n": 7, "x": 30])], seq: 2)
        let commands = try restored.steps.map { try $0.resolve(live, restored.request)! }
        XCTAssertEqual(commands.map(\.raw), ["type #8 \"Jev\"", "press #7"])
        XCTAssertTrue(commands.allSatisfy { $0.args["table"] == "table2" })
    }

    func testOnlySuccessfulNonemptyTasksAreCandidates() {
        for status in ["asked", "stopped", "error", "timeout", "unverified", "max_turns"] {
            XCTAssertNil(search().candidate(status), status)
        }
        XCTAssertNil(Recording("work", "FixtureApp").candidate("done"))
    }

    func testRequireOneLiveEnabledMatch() throws {
        let plan = search().candidate("done")!
        for live in [table([]), table([with(button, ["title": "Find"])]), table([with(button, ["role": "AXTextField"])]),
                     table([with(button, ["enabled": false])]), table([with(button, ["dialog": "Changed"])]),
                     table([button, with(button, ["n": 7])]), table([button], truncated: true)]
        {
            XCTAssertNil(try plan.steps[1].resolve(live, plan.request))
        }
    }

    func testCoordinateClickUsesTheElementAtThePointOrHandsOff() throws {
        let rec = Recording("weekly report", "FixtureApp")
        rec.acknowledge(command("click 92 11"), hit: button)
        rec.acknowledge(command("click 5 80"))
        rec.acknowledge(command("press ctrl+a"))
        let plan = rec.candidate("done")!
        let live = table([with(button, ["n": 9, "x": 3])])
        XCTAssertEqual(try plan.steps[0].resolve(live, plan.request)?.raw, "press #9")
        XCTAssertTrue(plan.steps.dropFirst().allSatisfy { $0.payload() == ["action": "plan"] })
        XCTAssertTrue(try plan.steps.dropFirst().allSatisfy { try $0.resolve(live, plan.request) == nil })
    }

    func testSensitiveTypingDisqualifiesTheWholeTaskAndCannotReplay() throws {
        for extra: STPyDict in [["role": "AXSecureTextField"], ["placeholder": "Password"], ["help": "Account PIN"], ["dialog": "Reset"]] {
            let f = with(field, extra)
            let rec = search()
            rec.acknowledge(command("type #1 \"Jev\"", [f]))
            XCTAssertNil(rec.candidate("done"))
            let plan = search().candidate("done")!
            XCTAssertNil(try plan.steps[0].resolve(table([f]), plan.request))
        }
    }

    func testNoFreeTypingUnrequestedValuesOrPartialOverflow() {
        for line in ["type \"Jev\"", "type #1 \"unrequested\""] {
            let rec = search()
            rec.acknowledge(command(line, [field]))
            XCTAssertNil(rec.candidate("done"), line)
        }
        let rec = search()
        for _ in 0..<R.MAX_STEPS { rec.acknowledge(command("press #2", [button])) }
        XCTAssertNil(rec.candidate("done"))
    }

    func testNoCredentialsInTheOriginalRequest() {
        for text in ["reset the password", "search for synthetic-value"] {
            let rec = Recording(text, "FixtureApp")
            rec.acknowledge(command("press #2", [button]))
            XCTAssertNil(rec.candidate("done"), text)
        }
    }

    func testAModifiedFileCannotSupplyArbitraryCommandsOrTypedValues() {
        for change: STPyDict in [["action": "open"], ["word": true], ["word": 0], ["word": 9], ["text": "other"], ["label": "Password"]] {
            var doc = search().candidate("done")!.payload().object!
            var steps = doc["steps"]!.array!
            var first = steps[0].object!
            for (k, v) in change { first[k] = v }
            steps[0] = .object(first)
            doc["steps"] = .array(steps)
            XCTAssertThrowsError(try Routine.read(.object(doc)), "\(change)")
        }
    }

    func testComplexGesturesKeepTheTargetOnlyAsAHint() throws {
        for line in ["rightclick 94 14", "double 94 14", "scroll 94 14 0 -1", "drag 94 14 110 90"] {
            let rec = Recording("weekly report", "FixtureApp")
            rec.acknowledge(command(line), hit: button)
            let plan = try Routine.read(rec.candidate("done")!.payload())
            XCTAssertEqual(plan.steps[0].payload(), ["action": "plan", "role": "AXButton", "label": "Search"])
            XCTAssertNil(try plan.steps[0].resolve(table([button]), plan.request))
        }
    }

    func testEvenAnElementTypeTaggedAsDictationCannotEnterHistory() {
        let rec = search()
        var c = command("type #1 \"Jev\"", [field])
        c.args["dictation_id"] = "fixture"
        rec.acknowledge(c)
        XCTAssertNil(rec.candidate("done"))
    }

    // MARK: - test_routine_replay_asks_again.py

    func testARoutineCannotTypeCredentialsOrItsOwnText() {
        for step: STPyJSON in [["action": "type", "role": "AXSecureTextField", "label": "Search", "word": 1],
                               ["action": "type", "role": "AXTextField", "label": "Password", "word": 1],
                               ["action": "type", "role": "AXTextField", "label": "Search", "word": 9]]
        {
            XCTAssertThrowsError(try Routine.read(["request": "search for Jev", "target": "FixtureApp", "steps": [step]]))
        }
    }

    func testASavedPressReadsBackAsRoleAndLabelOnly() throws {
        for label in ["Send", "Delete", "Buy now", "Purchase", "Pay", "Place order", "Sign in", "Log in"] {
            let doc: STPyJSON = ["request": "Finish this", "target": "FixtureApp",
                                 "steps": [["action": "press", "role": "AXButton", "label": .string(label)]]]
            let r = try Routine.read(doc)
            XCTAssertEqual(r.payload(), doc)
            let live = table([["n": 4, "role": "AXButton", "title": .string(label), "x": 90, "y": 10, "w": 30, "h": 16]])
            XCTAssertEqual(try r.steps[0].resolve(live, r.request)?.raw, "press #4")
        }
    }
}
