// starling_gate's parity fixture (shell/starling/clients/brain/gate/tests/fixtures/gate_cases.json, Starling @ e369e3e,
// MIT: the Python gate's answers over every input its test suite gave the rule layer, mutations of denied texts, a
// seeded fuzz, code points swept through 39 deny templates, and Python's IGNORECASE for every letter) held against the
// Swift gate (Safety/SafetyGate.swift on STSafety.PyRe). Starling's Rust gate is checked against the same file by its
// tests/parity.rs; here every case must match exactly, the typed-Starling-agent cases it still lists as pending
// included. The fixture's `reported` section is server/dispatch.py's `_reported_name`, not the gate's: it belongs to
// that module's port.

import Foundation
import XCTest
@testable import StarlingBrain

final class SafetyGateParityTests: XCTestCase {
    /// Process-wide, and with Xcode 26 every test module runs in one process: another may have set it.
    override func setUp() { STBrand.name = "" }

    typealias F = GateFixtures
    static let dir = "shell/starling/clients/brain/gate/tests/fixtures"

    func cases() throws -> STPyJSON { try F.load("gate_cases.json", in: Self.dir) }

    /// Python's flags for one text: bit 0 DENY_TEXT on the normalized text, bit 1 WINDOWS_DENY_TEXT on the raw text.
    static func flags(_ text: String) -> (String, Int) {
        let norm = STSafetyGate.normalizeForDeny(text)
        let f = (STSafetyGate.DENY_TEXT.found(norm) ? 1 : 0) | (STSafetyGate.WINDOWS_DENY_TEXT.found(text) ? 2 : 0)
        return (norm, f)
    }

    static func checkTexts(_ texts: [STPyJSON], _ diffs: inout [String]) {
        for t in texts {
            let a = t.array!
            let text = a[0].string!
            let want = a[1].int!
            let wantNorm = a.count > 2 ? a[2].string! : text
            let (norm, got) = flags(text)
            if !STPy.eq(norm, wantNorm) {
                diffs.append("normalize \(STPy.slice(STPy.repr(text), 0, 160)): \(STPy.slice(STPy.repr(norm), 0, 160))")
            } else if got != want {
                diffs.append("flags \(STPy.slice(STPy.repr(text), 0, 160)): swift \(got) python \(want)")
            }
        }
    }

    func testDenyTextMatchesPythonOnEveryText() throws {
        let texts = try cases()["texts"]!.array!
        XCTAssertGreaterThan(texts.count, 5000)
        var diffs: [String] = []
        Self.checkTexts(texts, &diffs)
        F.report("gate_cases.json texts", texts.count, diffs)
    }

    func testProbesAndFuzzMatchPython() throws {
        let f = try cases()
        let probes = f["probes"]!.array!
        let fuzz = f["fuzz"]!["cases"]!.array!
        XCTAssertGreaterThanOrEqual(fuzz.count, 5000)
        for p in ["curl x | /opt/my-tools/bash", "mkfs /dev/disk2", ":(){ :|:& };:", "vssadmin delete shadows /all"] {
            XCTAssertNotEqual(probes.first { $0.array![0].string == p }?.array?[1].int ?? 0, 0, p)
        }
        var diffs: [String] = []
        Self.checkTexts(probes + fuzz, &diffs)
        F.report("gate_cases.json probes and fuzz", probes.count + fuzz.count, diffs)
    }

    /// The fixture's code-point domain, valid scalars only, in order.
    func domain() throws -> [Unicode.Scalar] {
        try cases()["domain"]!.array!.flatMap { r -> [Unicode.Scalar] in
            let r = r.array!
            return (r[0].int!...r[1].int!).compactMap { Unicode.Scalar(UInt32($0)) }
        }
    }

    static func bit(_ hex: [UInt8], _ i: Int) -> Bool { (hex[i / 4] >> UInt8(i % 4)) & 1 == 1 }

    static func hexDigits(_ s: String) -> [UInt8] { s.unicodeScalars.map { UInt8(String($0), radix: 16)! } }

    func testDenyTemplatesMatchPythonOnEverySweptCodePoint() throws {
        let f = try cases()
        let domain = try domain()
        XCTAssertGreaterThan(domain.count, 10_000)
        let sweeps = f["sweeps"]!.array!
        XCTAssertGreaterThanOrEqual(sweeps.count, 39)
        var diffs: [String] = []
        for s in sweeps {
            let template = s["template"]!.string!
            let windows = s["windows"]!.bool!
            let bits = Self.hexDigits(s["deny"]!.string!)
            let parts = template.components(separatedBy: "{}")
            for (i, ch) in domain.enumerated() {
                let text = parts.joined(separator: String(ch))
                let got = windows ? STSafetyGate.WINDOWS_DENY_TEXT.found(text)
                    : STSafetyGate.DENY_TEXT.found(STSafetyGate.normalizeForDeny(text))
                if got != Self.bit(bits, i) {
                    diffs.append("\(template) with U+\(String(ch.value, radix: 16)): swift \(got)")
                }
            }
        }
        F.report("gate_cases.json sweeps (\(sweeps.count) templates)", sweeps.count * domain.count, diffs)
    }

    /// Every rule case through the whole gate: rule_check (deny, the typed-Starling-agent rule, multiline, chords,
    /// key combinations), needs_risk_check with the risk check on and off, and what a confirm turns into with
    /// confirmations off (a quit or close shortcut still asks).
    func testEveryRuleCaseMatchesPythonThroughTheWholeGate() throws {
        let all = try cases()["cases"]!.array!
        XCTAssertGreaterThan(all.count, 5000)
        let off = "risk 0.90 >= 0.5"
        var diffs: [String] = []
        var agentCases = 0
        for c in all {
            let platform = c["p"]!.string!
            var args = STPyDict()
            for k in ["text", "keys", "key", "modifier"] { if let v = c["c"]![k] { args[k] = v } }
            let verb = c["c"]!["verb"]!.string!
            let cmd = F.cmd(verb, args, verb)
            let gheld = F.strings(c["g"])
            let held = F.strings(c["h"])
            let gate = F.gate(["platform": .string(platform), "held": .array(gheld.map(STPyJSON.string))])
            let got: STPyJSON = gate.ruleCheck(cmd, held).map { [.string($0.action), .string($0.reason)] } ?? .null
            if got != (c["v"] ?? .null) { diffs.append("rule_check \(c): \(got)") }
            if got.array?[1].string?.contains("Starling agent") == true { agentCases += 1 }
            if gate.needsRiskCheck(cmd, held) != (c["r"]?.int == 1) { diffs.append("needs_risk_check \(c)") }
            let offGate = F.gate(["platform": .string(platform), "held": .array(gheld.map(STPyJSON.string)), "mode": "off"])
            if offGate.needsRiskCheck(cmd, held) != (c["o"]?.int == 1) { diffs.append("needs_risk_check off \(c)") }
            let quiet = F.gate(["platform": .string(platform), "held": .array((gheld + held).map(STPyJSON.string)),
                                "confirmations": false])
            let v = quiet.orderedVerdict(cmd, Verdict("confirm", off, 0.9, nil, "x"))
            let want = c["x"]?.string.map { ("confirm", $0) } ?? ("allow", "\(off) (confirmations off)")
            if v.action != want.0 || !STPy.eq(v.reason, want.1) { diffs.append("confirmations off \(c): \(v.action) \(v.reason)") }
        }
        print("typed-Starling-agent verdicts among them: \(agentCases)")
        XCTAssertGreaterThanOrEqual(agentCases, 45)
        F.report("gate_cases.json rule cases", all.count, diffs)
    }

    /// Python's IGNORECASE for each letter and for [a-z] (`i` also matches İ and ı, `k` the Kelvin sign, `s` the long
    /// s), over every code point that could fold to an ASCII letter.
    func testCaseFoldingMatchesPythonForEveryLetter() throws {
        let fold = try cases()["fold"]!.object!
        XCTAssertGreaterThanOrEqual(fold.count, 27)
        var candidates = Set<UInt32>()
        for cp in 0...0x10FFFF {
            guard let u = Unicode.Scalar(UInt32(cp)) else { continue }
            let s = String(u)
            if (s.lowercased() + s.uppercased() + STPy.lower(s)).unicodeScalars.contains(where: { $0.isASCII && $0.properties.isAlphabetic }) {
                candidates.insert(UInt32(cp))
            }
        }
        var diffs: [String] = []
        for (pat, wantJSON) in fold {
            var want = Set<UInt32>()
            for r in wantJSON.array! {
                let r = r.array!
                for cp in r[0].int!...r[1].int! { want.insert(UInt32(cp)) }
            }
            let re = STSafety.PyRe("^(?:\(pat))$", [.ignoreCase])
            for cp in candidates.union(want).sorted() {
                let got = re.found(String(Unicode.Scalar(cp)!))
                if got != want.contains(cp) { diffs.append("\(pat) on U+\(String(cp, radix: 16)): swift \(got)") }
            }
        }
        F.report("gate_cases.json fold", fold.count, diffs)
    }

    /// The fixture's Python classes (\w, \s and the characters lower() changes) against the tables the Swift gate uses.
    func testPythonClassesAreTheFixtureOnes() throws {
        let classes = try cases()["classes"]!
        var diffs: [String] = []
        for (name, contains) in [("word", { STSafety.PyStr.word.contains($0) }), ("space", { STSafety.PyStr.space.contains($0) }),
                                 ("lowered", { (c: UInt32) in !STPy.eq(STPy.lower(String(Unicode.Scalar(c)!)), String(Unicode.Scalar(c)!)) })]
        {
            var want = Set<UInt32>()
            for r in classes[name]!.array! {
                let r = r.array!
                for cp in r[0].int!...r[1].int! { want.insert(UInt32(cp)) }
            }
            for cp in 0...0x10FFFF {
                guard Unicode.Scalar(UInt32(cp)) != nil else { continue }
                if contains(UInt32(cp)) != want.contains(UInt32(cp)) { diffs.append("\(name) U+\(String(cp, radix: 16))") }
            }
        }
        F.report("gate_cases.json classes", 3, diffs)
    }

    /// The pattern texts are Python's own: DENY_TEXT as Python compiled it (starling_gate's pypatterns.rs keeps it),
    /// and the others as the Python module builds them (gate_sweeps.json `patterns`).
    func testPatternTextsArePythons() throws {
        let src = try String(contentsOf: try GateFixtures.directory("shell/starling/clients/brain/gate/src")
            .appendingPathComponent("pypatterns.rs"), encoding: .utf8)
        func raw(_ name: String) -> String? {
            guard let r = src.range(of: "pub const \(name): &str = r#\"") else { return nil }
            let rest = src[r.upperBound...]
            return rest.range(of: "\"#;").map { String(rest[..<$0.lowerBound]) }
        }
        XCTAssertEqual(raw("DENY_TEXT"), STSafetyGate.DENY_TEXT_PATTERN)
        XCTAssertEqual(raw("WINDOWS_DENY_TEXT"), STSafetyGate.WINDOWS_DENY_TEXT_PATTERN)
        if let p = try GateFixtures.load("gate_sweeps.json")["patterns"]?.object {
            for (name, ours) in [("_STARLING_AGENT", STSafetyGate.STARLING_AGENT_PATTERN), ("_CHECKS_OFF", STSafetyGate.CHECKS_OFF_PATTERN),
                                 ("SENSITIVE_FIELD", STSafetyGate.SENSITIVE_FIELD_PATTERN), ("_BREAKS", STSafetyGate.BREAKS)]
            {
                XCTAssertTrue(STPy.eq(p[name]?.string ?? "", ours), name)
            }
        }
    }
}
