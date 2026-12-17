// Tests for Act/Keys.swift, the port of starling/act/keys.py (Starling @ e369e3e, MIT): the recorded fixture
// (docs/starling-port/recorders/act.py) and tests/test_act.py's key tests.

import Foundation
import XCTest
@testable import StarlingBrain

final class ActKeysTests: XCTestCase {
    override func tearDown() { STActKeys.hostIsWindows = false }

    /// The tables, in the Python's order ([[name, value], ...]).
    func testTablesMatchThePython() throws {
        let f = try FoundationsFixtures.load("act_keys")
        let codes = f["key_codes"]!.array!
        XCTAssertEqual(codes.count, STActKeys.keyCodes.count)
        for kv in codes { XCTAssertEqual(STActKeys.keyCodes[kv.array![0].string!], kv.array![1].int, "\(kv)") }
        let aliases = f["aliases"]!.array!
        XCTAssertEqual(aliases.count, STActKeys.aliases.count)
        for kv in aliases { XCTAssertEqual(STActKeys.aliases[kv.array![0].string!], kv.array![1].string, "\(kv)") }
        let flags = f["modifier_flags"]!.array!
        XCTAssertEqual(flags.count, STActKeys.modifierFlags.count)
        for kv in flags { XCTAssertEqual(STActKeys.modifierFlags[kv.array![0].string!], kv.array![1].int, "\(kv)") }
        XCTAssertEqual(STActKeys.modifiers.sorted(), FoundationsFixtures.strings(f["modifiers"]))
    }

    func testFixture() throws {
        let f = try FoundationsFixtures.load("act_keys")
        for c in f["cases"]!.array! {
            STActKeys.hostIsWindows = c["windows"]!.bool!
            let arg = c["arg"]!.string!
            let label = FoundationsFixtures.label(c)
            switch c["fn"]!.string! {
            case "normalize_key": XCTAssertEqual(STActKeys.normalizeKey(arg), c["out"]!.string, label)
            case "parse_combo":
                let out = c["out"]!
                XCTAssertEqual(STActKeys.parseCombo(arg), out.isNull ? nil : FoundationsFixtures.strings(out), label)
            default: XCTFail(label)
            }
        }
        STActKeys.hostIsWindows = false
        for c in f["flags_for"]!.array! {
            XCTAssertEqual(STActKeys.flagsFor(FoundationsFixtures.strings(c["keys"])), c["out"]!.int!)
        }
    }

    // tests/test_act.py

    func testParseComboPlus() {
        XCTAssertNil(STActKeys.parseCombo("+"))
        XCTAssertEqual(STActKeys.parseCombo("plus"), ["+"])
        XCTAssertEqual(STActKeys.parseCombo("cmd++"), ["cmd", "+"])
        XCTAssertEqual(STActKeys.parseCombo("cmd+plus"), ["cmd", "+"])
    }

    func testParseComboAliases() {
        XCTAssertEqual(STActKeys.parseCombo("ctrl+alt+del"), ["control", "option", "forwarddelete"])
        XCTAssertNil(STActKeys.parseCombo("cmd+nope"))
    }

    func testWindowsDeleteIsForwardDelete() {
        STActKeys.hostIsWindows = true
        XCTAssertEqual(STActKeys.normalizeKey("delete"), "forwarddelete")
        XCTAssertEqual(STActKeys.normalizeKey("backspace"), "delete")
        STActKeys.hostIsWindows = false
        XCTAssertEqual(STActKeys.normalizeKey("delete"), "delete")
    }
}
