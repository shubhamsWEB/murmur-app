// The safety gate (port of Starling's src/starling/safety/gate.py, MIT) against what the Python gate did:
// gate_tests.json (every call Starling's test suite made into the gate) and gate_sweeps.json (sweeps of texts, names,
// keys, commands, elements, deciders and sequences), recorded by docs/starling-port/recorders/gate_tests.py and
// gate_sweeps.py; the same fixtures the Rust port's tests/gate_fixtures.rs reads. Every case must give the Python's
// answer.
//
// Known representational differences, applied to the expected value and counted: a decider score the Python held as
// an int prints as a float here (`5` there, `5.0` here: `Answer.score` is a Double), and a score the Python held as a
// str, bool or bytes cannot reach the Swift gate (those cases are skipped and counted).

import Foundation
import XCTest
@testable import StarlingBrain

final class SafetyGateFixtureTests: XCTestCase {
    /// Process-wide, and with Xcode 26 every test module runs in one process: another may have set it.
    override func setUp() { STBrand.name = "" }

    typealias F = GateFixtures

    struct Replay {
        var diffs: [String] = []
        var skipped = 0
        var n = 0
    }

    /// The decider a recorded assess met, rebuilt: nil, or a script with its recorded answer; .none for a score a
    /// Double cannot hold.
    static func recordedDecider(_ state: STPyJSON, _ calls: [STPyJSON]) -> ScriptDecider?? {
        guard let d = state["decider"], d != .null else { return .some(nil) }
        let name = d["name"]?.string ?? "decider"
        let behaviour: Behaviour
        if let c = calls.first {
            if c["timeout"] != nil {
                behaviour = .timeout
            } else if let r = c["raises"]?.string {
                behaviour = .raises(r)
            } else {
                guard let a = F.answers(c["answers"]) else { return nil }
                behaviour = .answers(a)
            }
        } else {
            behaviour = .answers([])
        }
        return .some(ScriptDecider(name, behaviour, textOnly: d["text_only"]?.bool ?? false))
    }

    static func replayAssess(_ rec: STPyJSON, _ cmdJSON: STPyJSON, _ r: inout Replay) {
        let state = rec["gate"]!
        let calls = rec["decider_calls"]?.array ?? []
        guard case .some(let script) = recordedDecider(state, calls) else {
            r.skipped += 1
            return
        }
        let gate = F.gate(state, script)
        let spy = LocalSpy()
        let fallbackScript = rec["fallback_script"]?.array
        if let fs = fallbackScript {
            var b = Behaviour.answers([])
            if let c = fs.first {
                if let a = c["answers"] { b = .answers(F.answers(a) ?? []) } else if let e = c["raises"]?.string { b = .raises(e) }
            }
            gate.fallback = ScriptDecider("fallback", b)
        } else {
            gate.fallback = spy
        }
        let cmd = F.command(cmdJSON)
        let targets = rec["targets"]?.array ?? []
        let held = F.strings(rec["held"])
        let frame: Frame? = rec["frame"]?.bool == true ? F.frame() : nil
        let context = rec["context"]!.string!
        let under = rec["under"]!.string!
        let allowFast = rec["allow_fast"]?.bool ?? true
        let v = F.run { await gate.assess(cmd, frame, context, under: under, targets: targets, held: held, allowFast: allowFast) }
        r.n += 1
        var want = rec["out"]!.object!
        for k in ["backend", "reason"] { want[k] = .string(F.floatReprs(want[k]!.string!, calls)) }
        if let d = F.verdictDiff(v, .object(want)) { r.diffs.append("assess \(cmd.raw): \(d)") }
        if let s = script {
            let wantTexts = calls.map { $0["text"]!.string! }
            if s.texts != wantTexts { r.diffs.append("assess \(cmd.raw): decider asked \(s.texts), Python \(wantTexts)") }
        }
        if fallbackScript == nil {
            let fbWant = (rec["fallback_calls"]?.array?.map { $0["text"]!.string! }) ?? F.strings(rec["fallback_texts"])
            if spy.texts != fbWant { r.diffs.append("assess \(cmd.raw): offline check read \(spy.texts), Python \(fbWant)") }
        }
    }

    static func replayFinalize(_ rec: STPyJSON, _ cmdJSON: STPyJSON, _ vIn: STPyJSON, _ confirm: String?,
                               _ r: inout Replay)
    {
        let gate = F.gate(rec["gate"]!, confirm: F.confirmFn(confirm))
        let cmd = F.command(cmdJSON)
        let v = F.verdict(vIn)
        let out = F.run { await gate.finalize(cmd, v) }
        r.n += 1
        if let d = F.verdictDiff(out, rec["out"]!) { r.diffs.append("finalize \(cmd.raw): \(d)") }
        let held = gate.held.sorted { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) }
        if held != F.strings(rec["held_after"]) { r.diffs.append("finalize \(cmd.raw): held after \(held)") }
    }

    static func sorted(_ s: Set<String>) -> STPyJSON {
        .array(s.sorted { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) }.map(STPyJSON.string))
    }

    static func opt(_ s: String?) -> STPyJSON { s.map(STPyJSON.string) ?? .null }

    static func verdictJSON(_ v: Verdict?) -> STPyJSON {
        guard let v else { return .null }
        return ["action": .string(v.action), "reason": .string(v.reason), "risk": v.risk.map(STPyJSON.float) ?? .null,
                "backend": .string(v.backend), "fast": .bool(v.fast)]
    }

    static func stripMs(_ v: STPyJSON) -> STPyJSON {
        guard v != .null else { return .null }
        return ["action": v["action"]!, "reason": v["reason"]!, "risk": v["risk"]!, "backend": v["backend"]!,
                "fast": v["fast"]!]
    }

    func testEveryCallThePythonTestSuiteMadeGivesTheSameAnswer() throws {
        let f = try F.load("gate_tests.json")
        var r = Replay()
        for rec in f["calls"]!.array! {
            let name = rec["fn"]!.string!
            switch name {
            case "assess":
                Self.replayAssess(rec, rec["cmd"]!, &r)
            case "finalize":
                var confirm: String?
                switch rec["confirm"] {
                case .some(let c) where c != .null:
                    confirm = c["raises"] != nil ? "raises" : (c["returns"] == .bool(true) ? "yes" : "no")
                default:
                    confirm = rec["has_confirm"]?.bool == true ? "raises" : nil
                }
                Self.replayFinalize(rec, rec["cmd"]!, rec["v"]!, confirm, &r)
            case "floor":
                r.n += 1
                let cmd = F.command(rec["cmd"]!)
                let got = SafetyGate.floor(cmd, rec["under"]!.string!, rec["targets"]?.array ?? [])
                if got != rec["out"]!.string! { r.diffs.append("floor \(cmd.raw): \(got)") }
            case "fast_field":
                r.n += 1
                if SafetyGate.fastField(rec["el"]) != rec["out"]!.bool! { r.diffs.append("fast_field \(rec["el"]!)") }
            case "held_keys", "mouse_held":
                r.n += 1
                let gate = F.gate(rec["gate"]!)
                let held = F.strings(rec["held"])
                let got: STPyJSON = name == "held_keys" ? Self.sorted(gate.heldKeys(held)) : .bool(gate.mouseHeld(held))
                if got != rec["out"]! { r.diffs.append("\(name) \(held): \(got)") }
            default:
                r.n += 1
                let gate = F.gate(rec["gate"]!)
                let cmd = F.command(rec["cmd"]!)
                let held = F.strings(rec["held"])
                var got: STPyJSON
                var want = rec["out"]!
                switch name {
                case "rule_check":
                    got = Self.verdictJSON(gate.ruleCheck(cmd, held))
                    want = Self.stripMs(want)
                case "needs_risk_check": got = .bool(gate.needsRiskCheck(cmd, held))
                case "fast_allow": got = Self.opt(gate.fastAllow(cmd, held))
                case "closes": got = Self.opt(gate.closes(cmd))
                case "keys_down": got = Self.sorted(gate.keysDown(cmd, held))
                case "ordered_verdict":
                    got = Self.verdictJSON(gate.orderedVerdict(cmd, F.verdict(rec["v"]!)))
                    want = Self.stripMs(want)
                default:
                    XCTFail("unknown recorded call \(name)")
                    continue
                }
                if got != want { r.diffs.append("\(name) \(cmd.raw): \(got), Python \(want)") }
            }
        }
        print("skipped (score a Double cannot hold): \(r.skipped)")
        XCTAssertLessThanOrEqual(r.skipped, 2)
        F.report("gate_tests.json calls", r.n, r.diffs)
    }

    func testEveryFunctionCallThePythonTestSuiteMadeGivesTheSameAnswer() throws {
        let f = try F.load("gate_tests.json")
        var diffs: [String] = []
        let funcs = f["functions"]!.array!
        for rec in funcs {
            let a = rec["args"]!.array!
            var got: STPyJSON
            switch rec["fn"]!.string! {
            case "fast_name_ok": got = .bool(STSafetyGate.fastNameOk(a[0].string!))
            case "plain_line": got = .bool(STSafetyGate.plainLine(a[0].string!))
            case "starts_starling_agent": got = Self.opt(STSafetyGate.startsStarlingAgent(a[0].string!))
            case "leaves_field_at": got = .int(STSafetyGate.leavesFieldAt(a[0].string!))
            case "at_command_position": got = .bool(STSafetyGate.atCommandPosition(a[0].string!, a[1].int!))
            case "has_line_break": got = .bool(STSafetyGate.hasLineBreak(a[0].string!))
            case "typed_key": got = .string(STSafetyGate.typedKey(a[0].string!.unicodeScalars.first!))
            case "is_focus_key": got = .bool(STSafetyGate.isFocusKey(F.command(a[0])))
            case "presses_focus": got = .bool(STSafetyGate.pressesFocus(F.command(a[0])))
            case "normalized_score":
                guard let s = F.score(a[0]["score"]) else { continue }
                let n = STSafetyGate.normalizedScore(Answer(name: a[0]["name"]!.string!, kind: "score", score: s), a[1].int!)
                if F.sameFloat(n, rec["out"]?.number) { continue }
                got = n.map(STPyJSON.float) ?? .null
            default:
                XCTFail("unknown function \(rec["fn"]!)")
                continue
            }
            if got != rec["out"]! { diffs.append("\(rec["fn"]!)(\(rec["args"]!)): \(got), Python \(rec["out"]!)") }
        }
        F.report("gate_tests.json functions", funcs.count, diffs)
    }

    func testTypedTextSweepsMatchPython() throws {
        let f = try F.load("gate_sweeps.json")
        let texts = f["texts"]!.array!
        let gates = ["macos", "windows", "linux"].map { ($0, F.gate(["platform": .string($0)])) }
        var diffs: [String] = []
        for rec in texts {
            let t = rec["text"]!.string!
            let show = STPy.slice(STPy.repr(t), 0, 120)
            let checks: [(String, STPyJSON, STPyJSON)] = [
                ("agent", Self.opt(STSafetyGate.startsStarlingAgent(t)), rec["agent"]!),
                ("leaves", .int(STSafetyGate.leavesFieldAt(t)), rec["leaves"]!),
                ("plain", .bool(STSafetyGate.plainLine(t)), rec["plain"]!),
                ("breaks", .bool(STSafetyGate.hasLineBreak(t)), rec["breaks"]!),
                ("focus_text", .bool(STSafetyGate.tabThenPress(t)), rec["focus_text"]!),
            ]
            for (what, got, want) in checks where got != want { diffs.append("\(what) \(show): \(got), Python \(want)") }
            if let p = rec["positions"]?.string {
                let n = STPy.len(t)
                let got = String((0...n).map { STSafetyGate.atCommandPosition(t, $0) ? "1" : "0" })
                if got != p { diffs.append("positions \(show): \(got), Python \(p)") }
            }
            let cmd = F.cmd("type", ["text": .string(t)], "type")
            for (p, gate) in gates {
                let want = rec["rule"]!["all"] ?? rec["rule"]![p]!
                let got: STPyJSON = gate.ruleCheck(cmd).map { [.string($0.action), .string($0.reason)] } ?? .null
                if got != want { diffs.append("rule \(p) \(show): \(got), Python \(want)") }
            }
        }
        F.report("gate_sweeps.json texts", texts.count, diffs)
    }

    func testFieldNameSweepsMatchPython() throws {
        let f = try F.load("gate_sweeps.json")
        let names = f["names"]!.array!
        var diffs: [String] = []
        for rec in names {
            let n = rec["name"]!.string!
            if .bool(STSafetyGate.fastNameOk(n)) != rec["fast"]! { diffs.append("fast_name_ok \(STPy.repr(n))") }
            let sens = FFFSensitive.readingsSensitive(n)
            if .array(sens.map(STPyJSON.bool)) != rec["sensitive"]! {
                diffs.append("SENSITIVE_FIELD on readings of \(STPy.repr(n)): \(sens), Python \(rec["sensitive"]!)")
            }
            if .bool(STSafetyGate.SENSITIVE_FIELD.found(n)) != rec["raw_sensitive"]! {
                diffs.append("SENSITIVE_FIELD \(STPy.repr(n))")
            }
        }
        F.report("gate_sweeps.json names", names.count, diffs)
    }

    enum FFFSensitive {
        static func readingsSensitive(_ n: String) -> [Bool] {
            STDecideLocal.readings(n).map { STSafetyGate.SENSITIVE_FIELD.found($0) }
        }
    }

    func testTypedKeysMatchPython() throws {
        let f = try F.load("gate_sweeps.json")
        let tk = f["typed_keys"]!
        let changed = tk["changed"]!.object!
        var diffs: [String] = []
        var n = 0
        for r in tk["domain"]!.array! {
            let r = r.array!
            for cp in r[0].int!...r[1].int! {
                guard let ch = Unicode.Scalar(UInt32(cp)) else { continue }
                n += 1
                let want = changed[String(cp)]?.string ?? String(ch)
                let got = STSafetyGate.typedKey(ch)
                if !STPy.eq(got, want) { diffs.append("typed_key U+\(String(cp, radix: 16)): \(STPy.repr(got)), Python \(STPy.repr(want))") }
            }
        }
        F.report("gate_sweeps.json typed keys", n, diffs)
    }

    func testElementSweepsMatchPython() throws {
        let f = try F.load("gate_sweeps.json")
        let els = f["elements"]!.array!
        var diffs: [String] = []
        for rec in els {
            let e = rec["el"]!
            if SafetyGate.fastField(e) != rec["fast_field"]!.bool! { diffs.append("fast_field \(e)") }
            guard e.object != nil else { continue }
            for (verb, line) in [("el_press", "press #1"), ("el_type", "type #1 \"x\""), ("el_focus", "focus #1")] {
                var args: STPyDict = ["el": 1, "table": "t1", "element": e]
                if verb == "el_type" { args["text"] = "x" }
                let c = F.cmd(verb, args, line)
                let fl = SafetyGate.floor(c, "", [])
                if !STPy.eq(fl, rec["floor"]![verb]!.string!) { diffs.append("floor \(verb) \(e): \(fl)") }
                let d = SafetyGate.describe(c, "", [])
                if !STPy.eq(d, rec["describe"]![verb]!.string!) { diffs.append("describe \(verb) \(e): \(d)") }
            }
            let click = F.cmd("click", ["x": 1, "y": 1, "button": "left", "count": 1], "click 1 1")
            if !STPy.eq(SafetyGate.floor(click, "", [e]), rec["target_floor"]!.string!) { diffs.append("target floor \(e)") }
            if !STPy.eq(SafetyGate.describe(click, "", [e]), rec["target_describe"]!.string!) {
                diffs.append("target describe \(e)")
            }
            for (under, want) in rec["under_floor"]!.object! {
                let got = SafetyGate.floor(click, under, [e])
                if !STPy.eq(got, want.string!) { diffs.append("floor under \(under) \(e): \(got)") }
            }
        }
        F.report("gate_sweeps.json elements", els.count, diffs)
    }

    func testRuleSweepsMatchPython() throws {
        let f = try F.load("gate_sweeps.json")
        let commands = f["commands"]!.array!
        let rules = f["rules"]!.array!
        var diffs: [String] = []
        for rec in rules {
            let gate = F.gate(rec["gate"]!)
            let c = F.command(commands[rec["cmd"]!.int!])
            let held = F.strings(rec["held"])
            let got: [(String, STPyJSON)] = [
                ("rule_check", gate.ruleCheck(c, held).map { [.string($0.action), .string($0.reason)] } ?? .null),
                ("needs_risk_check", .bool(gate.needsRiskCheck(c, held))),
                ("keys_down", Self.sorted(gate.keysDown(c, held))),
                ("held_keys", Self.sorted(gate.heldKeys(held))),
                ("mouse_held", .bool(gate.mouseHeld(held))),
                ("closes", Self.opt(gate.closes(c))),
                ("fast_allow", Self.opt(gate.fastAllow(c, held))),
            ]
            for (k, v) in got where v != rec[k]! { diffs.append("\(k) \(c.raw) gate \(rec["gate"]!) held \(held): \(v), Python \(rec[k]!)") }
        }
        F.report("gate_sweeps.json rules", rules.count, diffs)
    }

    func testOrderedVerdictSweepsMatchPython() throws {
        let f = try F.load("gate_sweeps.json")
        let commands = f["commands"]!.array!
        let incoming = f["incoming"]!.array!
        let recs = f["ordered"]!.array!
        var diffs: [String] = []
        for rec in recs {
            let gate = F.gate(rec["gate"]!)
            let c = F.command(commands[rec["cmd"]!.int!])
            let got = gate.orderedVerdict(c, F.verdict(incoming[rec["v"]!.int!]))
            if let d = F.verdictDiff(got, rec["out"]!) { diffs.append("ordered_verdict \(c.raw) gate \(rec["gate"]!): \(d)") }
        }
        F.report("gate_sweeps.json ordered verdicts", recs.count, diffs)
    }

    func testFinalizeSweepsMatchPython() throws {
        let f = try F.load("gate_sweeps.json")
        let commands = f["commands"]!.array!
        let incoming = f["incoming"]!.array!
        let recs = f["finalize"]!.array!
        var r = Replay()
        for rec in recs {
            Self.replayFinalize(rec, commands[rec["cmd"]!.int!], incoming[rec["v"]!.int!], rec["confirm"]?.string, &r)
        }
        F.report("gate_sweeps.json finalize", r.n, r.diffs)
    }

    func testScoresMatchPython() throws {
        let f = try F.load("gate_sweeps.json")
        var diffs: [String] = []
        var n = 0
        for rec in f["scores"]!.array! {
            guard let s = F.score(rec["score"]) else { continue }
            n += 1
            let got = STSafetyGate.normalizedScore(Answer(name: "risk", kind: "score", score: s), rec["levels"]!.int!)
            if !F.sameFloat(got, rec["out"]?.number) { diffs.append("normalized_score(\(String(describing: s)), \(rec["levels"]!)): \(String(describing: got))") }
        }
        F.report("gate_sweeps.json scores", n, diffs)
    }

    func testAssessSweepsWithScriptedDecidersMatchPython() throws {
        let f = try F.load("gate_sweeps.json")
        let commands = f["commands"]!.array!
        let recs = f["assess"]!.array!
        var r = Replay()
        for rec0 in recs {
            // The sweep's decider as the test-suite recorder writes it.
            var rec = rec0.object!
            var calls = rec["decider_calls"]?.array ?? []
            var gate = rec["gate"]!.object!
            let dec = rec["decider"]!
            if dec != .null {
                gate["decider"] = ["name": "script", "text_only": .bool(dec["text_only"]?.bool ?? false)]
                if var first = calls.first?.object {
                    switch dec["kind"]!.string! {
                    case "answers": first["answers"] = dec["answers"]!
                    case "raises": first["raises"] = dec["raises"]!
                    default: first["timeout"] = true
                    }
                    calls[0] = .object(first)
                }
                rec["decider_calls"] = .array(calls)
            }
            if dec["kind"]?.string == "timeout" { gate["timeout_s"] = 0.01 }
            rec["gate"] = .object(gate)
            Self.replayAssess(.object(rec), commands[rec["cmd"]!.int!], &r)
        }
        XCTAssertEqual(r.skipped, 0)
        F.report("gate_sweeps.json assess", r.n, r.diffs)
    }

    func testSequencesInOrderAndStreamedMatchPython() throws {
        let f = try F.load("gate_sweeps.json")
        let commands = f["commands"]!.array!
        let recs = f["sequences"]!.array!
        var diffs: [String] = []
        for rec in recs {
            let platform = rec["platform"]!.string!
            let state: STPyJSON = ["platform": .string(platform), "live": true, "confirmations": rec["confirmations"]!]
            let script = ScriptDecider("script", .answers([Answer(name: "risk", kind: "score", score: rec["risk"]!.number)]))
            let gate = F.gate(state, script, confirm: F.confirmFn(rec["confirm"]?.string))
            let cmds = rec["cmds"]!.array!.map { F.command(commands[$0.int!]) }
            let inOrder = rec["how"]!.string! == "in_order"
            let out: [(Verdict, [String])] = F.run {
                var out: [(Verdict, [String])] = []
                if inOrder {
                    for c in cmds {
                        let v = await gate.finalize(c, await gate.assess(c, nil, "Task: x"))
                        out.append((v, gate.held.sorted { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) }))
                    }
                } else {
                    var assessed: [Verdict] = []
                    for c in cmds { assessed.append(await gate.assess(c, nil, "Task: x")) }
                    for (c, v) in zip(cmds, assessed) {
                        let v = await gate.finalize(c, v)
                        out.append((v, gate.held.sorted { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) }))
                    }
                }
                return out
            }
            for (i, ((v, held), want)) in zip(out, rec["out"]!.array!).enumerated() {
                if let d = F.verdictDiff(v, want["v"]!) { diffs.append("\(platform) \(rec["lines"]!) \(rec["how"]!) line \(i): \(d)") }
                if held != F.strings(want["held"]) { diffs.append("\(platform) \(rec["lines"]!) line \(i): held \(held)") }
            }
        }
        F.report("gate_sweeps.json sequences", recs.count, diffs)
    }

    /// gate_unicode.json: the letter table (isalpha and the script of the name), the engine's \w, \s and \d, and the
    /// categories, lower() and casefold() the gate and the routines borrow from PyUnicode and STPy are Python's.
    func testUnicodeTablesArePythons() throws {
        let t = try F.load("gate_unicode.json")
        let scripts = F.strings(t["scripts"])
        XCTAssertEqual(scripts, STSafetyGate.KNOWN_SCRIPTS)
        func ranges(_ key: String) -> [(Int, Int, Int)] {
            t[key]!.array!.map { r in
                let r = r.array!
                return (r[0].int!, r[1].int!, r.count > 2 ? r[2].int! : 0)
            }
        }
        var diffs: [String] = []
        func compare(_ what: String, _ want: [(Int, Int, Int)], _ got: (UInt32) -> Int?) {
            var i = 0
            for cp in 0...0x10FFFF {
                guard Unicode.Scalar(UInt32(cp)) != nil else { continue }
                while i < want.count && want[i].1 < cp { i += 1 }
                let w: Int? = i < want.count && want[i].0 <= cp ? want[i].2 : nil
                let g = got(UInt32(cp))
                if g != w { diffs.append("\(what) U+\(String(cp, radix: 16)): \(String(describing: g)), Python \(String(describing: w))") }
                if diffs.count > 50 { return }
            }
        }
        compare("alpha", ranges("alpha")) { STSafety.PyStr.alpha.tag($0).map(Int.init) }
        compare("word", ranges("word")) { STSafety.PyStr.word.contains($0) ? 0 : nil }
        compare("space", ranges("space")) { STSafety.PyStr.space.contains($0) ? 0 : nil }
        compare("digit", ranges("digit")) { STSafety.PyStr.digit.contains($0) ? 0 : nil }
        for (key, cat) in [("digit", "Nd"), ("cc", "Cc"), ("cf", "Cf")] {
            compare("category \(cat)", ranges(key)) { PyUnicode.category(Unicode.Scalar($0)!) == cat ? 0 : nil }
        }
        compare("printable", ranges("printable")) { STPy.isPrintable(Unicode.Scalar($0)!) ? 0 : nil }
        for (key, fn) in [("lower", { (s: String) in STPy.lower(s) }), ("casefold", { (s: String) in PyUnicode.casefold(s) })] {
            let m = t[key]!.object!
            for cp in 0...0x10FFFF {
                guard let u = Unicode.Scalar(UInt32(cp)) else { continue }
                let want = m[String(cp)]?.array.map { STSafety.PyStr.string($0.map { UInt32($0.int!) }) } ?? String(u)
                if !STPy.eq(fn(String(u)), want) { diffs.append("\(key) U+\(String(cp, radix: 16))") }
                if diffs.count > 50 { break }
            }
        }
        F.report("gate_unicode.json", 0x110000, diffs)
    }
}
