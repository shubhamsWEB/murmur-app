// The port of starling/elements.py (Starling @ e369e3e, MIT) held to the Python:
// - tests/fixtures/elements.json (docs/starling-port/recorders/elements.py): _clean_text over the test's texts and every
//   code point, parse_table over valid and malformed payloads, lines / state_text / fits, the store's operations;
// - repo/tests/test_elements.py (the grammar, table and store tests; the server and gate ones belong to their modules)
//   and test_element_text.py, ported.

import Foundation
import XCTest
@testable import StarlingBrain

final class ElementsTests: XCTestCase {
    typealias F = LinesFixtures

    func assertSame(_ a: STPyJSON, _ b: STPyJSON, _ what: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(F.same(a, b), "\(what)\n  swift  \(F.show(a))\n  python \(F.show(b))", file: file, line: line)
    }

    static func tableJSON(_ t: ElementTable) -> STPyJSON {
        .object(STPyDict([
            ("table", .string(t.table)), ("frame_seq", .int(t.frameSeq)), ("width", .int(t.width)),
            ("height", .int(t.height)), ("elements", .array(t.elements.map { .array([.int($0.0), .object($0.1)]) })),
            ("truncated", .bool(t.truncated)),
        ]))
    }

    static func error(_ e: Error) -> STPyJSON {
        .object(STPyDict([("error", "ValueError"), ("message", .string(String(describing: e)))]))
    }

    // ------------------------------------------------------------ fixture

    func testConstantsMatchPython() throws {
        let k = try F.load("elements")["constants"]!
        XCTAssertEqual(k["MAX_ELEMENTS"]?.int, STElements.MAX_ELEMENTS)
        XCTAssertEqual(k["MAX_WIRE_ELEMENTS"]?.int, STElements.MAX_WIRE_ELEMENTS)
        XCTAssertEqual(k["MAX_TEXT"]?.int, STElements.MAX_TEXT)
        XCTAssertEqual(k["PROMPT_VALUE_CHARS"]?.int, STElements.PROMPT_VALUE_CHARS)
        XCTAssertEqual(F.strings(k["TEXT_KEYS"]), STElements.TEXT_KEYS)
        XCTAssertEqual(F.strings(k["LAYERS"]), STElements.LAYERS)
        XCTAssertEqual(F.strings(k["ACTIONABLE"]), STElements.ACTIONABLE.sorted())
    }

    func testCleanTextMatchesPython() throws {
        for c in try F.load("elements")["clean_text"]!.array! {
            let a = c.array!
            assertSame(STElements.cleanText(a[0]).map(STPyJSON.string) ?? .null, a[1], F.show(a[0]))
        }
        XCTAssertNil(STElements.cleanText(nil))
    }

    func testCleanTextReadsEveryCodePointAsPython() throws {
        var n = 0
        for run in try F.load("elements")["clean_sweep"]!.array! {
            let r = run.array!
            let (a, b, code) = (UInt32(r[0].int!), UInt32(r[1].int!), r[2].string!)
            if code == "-" { continue }  // surrogates: not a scalar
            for cp in a...b {
                let ch = String(String.UnicodeScalarView([Unicode.Scalar(cp)!]))
                let got = STElements.cleanText(.string("a" + ch + "b"))
                let want = code == "d" ? "ab" : code == "s" ? "a b" : "a" + ch + "b"
                if got.map({ !STPy.eq($0, want) }) ?? true { XCTFail("U+\(String(cp, radix: 16)): \(got ?? "nil")") }
                n += 1
            }
        }
        XCTAssertEqual(n, 0x110000 - 0x800)
    }

    func testParseTableMatchesPython() throws {
        let cases = try F.load("elements")["parse_table"]!.array!
        for c in cases {
            let got: STPyJSON
            do {
                got = .object(STPyDict([("ok", ElementsTests.tableJSON(try STElements.parseTable(c["payload"]!)))]))
            } catch {
                got = ElementsTests.error(error)
            }
            assertSame(got, c["o"]!, F.show(c["payload"]!))
        }
        XCTAssertGreaterThan(cases.count, 80)
    }

    func testPromptLinesStateTextAndFitsMatchPython() throws {
        for row in try F.load("elements")["tables"]!.array! {
            let t = row["table"]!
            let tb = ElementTable(t["table"]!.string!, t["frame_seq"]!.int!, t["width"]!.int!, t["height"]!.int!,
                                  t["elements"]!.array!.map { ($0.array![0].int!, $0.array![1].object!) },
                                  truncated: t["truncated"]!.bool!)
            let name = row["name"]!.string!
            for (key, want) in row["lines"]!.object! {
                let (space, _, limit) = STPy.partition(key, ":")
                let got = limit == "None" ? tb.lines(space) : tb.lines(space, limit: Int(limit)!)
                XCTAssertEqual(got, F.strings(want), "\(name) \(key)")
            }
            for (key, want) in row["state_text"]!.object! {
                let got = key == "None" ? tb.stateText() : tb.stateText(limit: Int(key)!)
                XCTAssertEqual(got, want.string!, "\(name) \(key)")
            }
            for c in row["fits"]!.array! {
                let a = c.array!
                XCTAssertEqual(tb.fits(a[0].int!, a[1].int!), a[2].bool!)
            }
        }
    }

    func testStoreOperationsMatchPython() throws {
        for script in try F.load("elements")["store"]!.array! {
            let s = ElementStore()
            for step in script.array! {
                let op = step["op"]!.array!
                var got: STPyJSON = .null
                switch op[0].string! {
                case "for_frame":
                    got = s.forFrame(F.int(op[1])!, F.int(op[2])!).map { .string($0.table) } ?? .null
                case "receive":
                    do { try s.receive(op[1]) } catch { got = ElementsTests.error(error) }
                case "put":
                    s.put(try STElements.parseTable(op[1]))
                case "clear":
                    s.clear()
                default:
                    XCTFail("\(op[0])")
                }
                let what = F.show(step["op"]!)
                assertSame(got, step["o"]!, what)
                assertSame(s.latest.map { .array([.string($0.table), .int($0.frameSeq)]) } ?? .null, step["latest"]!, what)
                XCTAssertEqual(s.received, step["received"]!.int!, what)
            }
        }
    }

    // --------------------------------------------- tests/test_elements.py

    static let W = 128, H = 96
    static let FIELD: STPyJSON = ["n": 1, "role": "AXTextField", "placeholder": "Search", "id": "search-field", "x": 4,
                                  "y": 10, "w": 80, "h": 16]
    static let SEARCH: STPyJSON = ["n": 2, "role": "AXButton", "title": "Search", "id": "search-button", "x": 90, "y": 10,
                                   "w": 30, "h": 16]
    static let SEND: STPyJSON = ["n": 3, "role": "AXButton", "title": "Send", "id": "send-button", "x": 4, "y": 60, "w": 30,
                                 "h": 16]
    static let RESULT: STPyJSON = ["n": 4, "role": "AXStaticText", "value": "No search yet", "id": "result-label", "x": 4,
                                   "y": 34, "w": 80, "h": 14]

    static func with(_ el: STPyJSON, _ k: String, _ v: STPyJSON) -> STPyJSON {
        var d = el.object!
        d[k] = v
        return .object(d)
    }

    static func payload(_ els: [STPyJSON], table: String = "t1", seq: Int = 17) -> STPyJSON {
        .object(STPyDict([("table", .string(table)), ("frame_seq", .int(seq)), ("frame", [.int(W), .int(H)]),
                          ("elements", .array(els))]))
    }

    static func table(_ els: [STPyJSON], table: String = "t1", seq: Int = 17) -> ElementTable {
        try! STElements.parseTable(payload(els, table: table, seq: seq))
    }

    func testLiveAndPlannerWaitOnTheSameStore() async throws {
        let store = ElementStore()
        let initial = ElementsTests.table([ElementsTests.FIELD], seq: 1)
        store.put(initial)
        let live = (0..<2).map { _ in Task { try await store.nextTable(initial) } }
        let planner = Task { await store.waitFor(2, ElementsTests.W, ElementsTests.H, timeout: 5) }
        try await Task.sleep(nanoseconds: 20_000_000)
        try store.receive(["table": "t1", "frame_seq": 2, "frame": [.int(ElementsTests.W), .int(ElementsTests.H)],
                           "unchanged": true])
        let got = await planner.value
        XCTAssertTrue(got === initial, "the same table, moved on to frame 2")
        XCTAssertEqual(initial.frameSeq, 2)
        let updated = ElementsTests.table([ElementsTests.FIELD, ElementsTests.SEARCH], table: "t2", seq: 3)
        store.put(updated)
        for t in live {
            let v = try await t.value
            XCTAssertTrue(v === updated)
        }
        // A cancelled wait for new contents ends with CancellationError (Python: CancelledError).
        let waiting = Task { try await store.nextTable(updated) }
        try await Task.sleep(nanoseconds: 20_000_000)
        waiting.cancel()
        do {
            _ = try await waiting.value
            XCTFail("a cancelled nextTable returned")
        } catch is CancellationError {}
    }

    func testElementLinesParseAgainstTheTable() {
        F.host(windows: false) {
            let t = ElementsTests.table([ElementsTests.FIELD, ElementsTests.SEARCH, ElementsTests.SEND])
            let p = STCommands.parseLine("press #2", elements: t)!.command!
            XCTAssertEqual(p.verb, "el_press")
            XCTAssertEqual(p.int("el"), 2)
            XCTAssertEqual(p.str("table"), "t1")
            XCTAssertEqual(p.args["element"]?["title"]?.string, "Search")
            let c = STCommands.parseLine("click #3", elements: t)!.command!
            XCTAssertEqual([c.verb, c.raw, c.asWritten], ["el_press", "press #3", "click #3"])
            let ty = STCommands.parseLine(#"type #1 "Jev \"x\"\n""#, elements: t)!.command!
            XCTAssertEqual(ty.verb, "el_type")
            XCTAssertEqual(ty.str("text"), "Jev \"x\"\n")
            XCTAssertEqual(STCommands.parseLine(ty.raw, elements: t)?.command?.str("text"), ty.str("text"))
            XCTAssertEqual(STCommands.parseLine("focus #1", elements: t)?.command?.verb, "el_focus")
            XCTAssertEqual(STCommands.parseLine("- press #2", elements: t)?.command?.verb, "el_press")
            XCTAssertEqual(STCommands.parseLine("`press #2`", elements: t)?.command?.verb, "el_press")
        }
    }

    func testElementLinesAreRejectedWithoutAUsableTable() {
        let t = ElementsTests.table([ElementsTests.FIELD, ElementsTests.with(ElementsTests.SEARCH, "enabled", false)])
        for (line, why) in [("press #2", "no element table"), ("press #9", "no element #9"), ("press #2 left", "no options"),
                            ("rightclick #2", "no options"), ("type #1 Jev", "quoted text"), ("focus 3", "needs #N")]
        {
            let r = STCommands.parseLine(line, elements: why == "no element table" ? nil : t)?.rejected
            XCTAssertTrue(r?.reason.contains(why) ?? false, "\(line): \(String(describing: r))")
        }
        XCTAssertTrue(STCommands.parseLine("press #2", elements: t)?.rejected?.reason.contains("disabled") ?? false)
        XCTAssertNil(STCommands.parseLine("Focus on the search field"))
        XCTAssertEqual(STCommands.parseLine("press return", elements: t)?.command?.verb, "press")
        XCTAssertEqual(STCommands.parseLine("type \"#1 hello\"", elements: t)?.command?.str("text"), "#1 hello")
    }

    func testLineParserThreadsTheTableInGridSpace() throws {
        let t = ElementsTests.table([ElementsTests.FIELD, ElementsTests.SEARCH])
        var p = try LineParser(width: ElementsTests.W, height: ElementsTests.H, space: STCommands.NORM1000, elements: t)
        let out = p.feed("press #2\nclick 500 500\n")
        XCTAssertEqual(out[0].command?.verb, "el_press")
        XCTAssertEqual([out[1].command!.int("x"), out[1].command!.int("y")], [64, 48])
    }

    func testTablePrivacyAndValidation() {
        let off: STPyJSON = ["n": 5, "role": "AXMenuBarItem", "title": "File", "x": 0, "y": -30, "w": 30, "h": 20]
        let t = ElementsTests.table([ElementsTests.FIELD, off, ElementsTests.RESULT])
        XCTAssertEqual(t.keys.sorted(), [1, 4])
        XCTAssertEqual(t.get(1)?["placeholder"]?.string, "Search")
        XCTAssertNotNil(t.get(1)?["x"])
        let noisy = ElementsTests.with(ElementsTests.FIELD, "title", .string("a\nb\u{0}c" + String(repeating: "z", count: 500)))
        let title = ElementsTests.table([noisy]).get(1)!["title"]!.string!
        XCTAssertFalse(title.contains("\n"))
        XCTAssertEqual(STPy.len(title), 200)
        var bad: [STPyJSON] = []
        var p = ElementsTests.payload([ElementsTests.FIELD]).object!
        p["table"] = ""
        bad.append(.object(p))
        p = ElementsTests.payload([ElementsTests.FIELD]).object!
        p["frame"] = [0, 10]
        bad.append(.object(p))
        bad.append(ElementsTests.payload([ElementsTests.with(ElementsTests.FIELD, "n", "1")]))
        bad.append(ElementsTests.payload([ElementsTests.FIELD, ElementsTests.FIELD]))
        bad.append(ElementsTests.payload((1..<400).map { ElementsTests.with(ElementsTests.FIELD, "n", .int($0)) }))
        for b in bad { XCTAssertThrowsError(try STElements.parseTable(b), F.show(b)) }
        let many = ElementsTests.table((1..<200).map { ElementsTests.with(ElementsTests.FIELD, "n", .int($0)) })
        XCTAssertEqual(many.count, 150)
        XCTAssertTrue(many.truncated)
    }

    func testPromptListsElementsInTheModelsSpace() {
        let t = ElementsTests.table([ElementsTests.FIELD, ElementsTests.SEARCH, ElementsTests.RESULT,
                                     ElementsTests.with(ElementsTests.SEND, "enabled", false)])
        let lines = t.lines()
        XCTAssertEqual(lines[0], "#1 textfield \"Search\" @44,18")
        XCTAssertEqual(lines[2], "#4 statictext \"result-label\" = \"No search yet\" @44,41")
        XCTAssertTrue(lines[3].hasSuffix("(disabled) @19,68"))
        XCTAssertEqual(t.lines("norm1000")[1], "#2 button \"Search\" @820,188")
        XCTAssertTrue(t.stateText().contains("statictext \"result-label\" = \"No search yet\""))
    }

    func testStoreWaitsForATableOfTheFrame() async throws {
        let (w, h) = (ElementsTests.W, ElementsTests.H)
        let s = ElementStore()
        let none = await s.waitFor(5, w, h, timeout: 0.05)
        XCTAssertNil(none)  // nothing received: no wait
        s.put(ElementsTests.table([ElementsTests.FIELD], seq: 4))
        let late = Task {
            try await Task.sleep(nanoseconds: 50_000_000)
            s.put(ElementsTests.table([ElementsTests.SEARCH], table: "t2", seq: 5))
        }
        let got = await s.waitFor(5, w, h, timeout: 1)
        XCTAssertEqual(got?.table, "t2")
        let other = await s.waitFor(9, 999, h, timeout: 0.01)
        XCTAssertNil(other)  // another frame size
        late.cancel()
        // `unchanged`: the same table holds for a newer frame, no re-send.
        try s.receive(["table": "t2", "frame_seq": 8, "frame": [.int(w), .int(h)], "unchanged": true])
        XCTAssertEqual(s.latest?.frameSeq, 8)
        XCTAssertEqual(s.latest?.table, "t2")
        XCTAssertTrue(s.latest?.contains(2) ?? false)
        try s.receive(["table": "old", "frame_seq": 12, "frame": [.int(w), .int(h)], "unchanged": true])
        XCTAssertEqual(s.latest?.frameSeq, 8)
        let again = await s.waitFor(8, w, h, timeout: 1)
        XCTAssertEqual(again?.table, "t2")
    }

    func testWaitForTimesOutAndHonoursCancellation() async throws {
        let s = ElementStore()
        s.put(ElementsTests.table([ElementsTests.FIELD], seq: 4))
        let start = STClock.monotonic()
        let got = await s.waitFor(5, ElementsTests.W, ElementsTests.H, timeout: 0.2)
        XCTAssertEqual(got?.frameSeq, 4, "the newest table for this size, older than asked")
        XCTAssertGreaterThanOrEqual(STClock.monotonic() - start, 0.19)
        let negative = await s.waitFor(5, ElementsTests.W, ElementsTests.H, timeout: -1)
        XCTAssertNotNil(negative)
        let waiting = Task { await s.waitFor(5, ElementsTests.W, ElementsTests.H, timeout: 30) }
        try await Task.sleep(nanoseconds: 20_000_000)
        waiting.cancel()
        let cancelled = await waiting.value
        XCTAssertNotNil(cancelled)
    }

    func testDescribeCommandNamesTheElement() {
        let t = ElementsTests.table([ElementsTests.FIELD, ElementsTests.SEARCH, ElementsTests.SEND])
        XCTAssertEqual(STCommands.describeCommand(STCommands.parseLine("press #3", elements: t)!.command!),
                       "press #3 (button \"Send\")")
    }

    func testSessionTableJSONRoundtrip() throws {
        // What the Swift client sends (AXElementInfo with n and enabled) parses.
        let field = ElementsTests.with(ElementsTests.with(ElementsTests.FIELD, "enabled", true), "value", "Je")
        let raw = try STPy.jsonLoads(STPy.jsonDumps(ElementsTests.payload([field, ElementsTests.SEARCH])))
        let t = try STElements.parseTable(raw)
        XCTAssertEqual(t.get(1)?["value"]?.string, "Je")
        XCTAssertNil(t.get(1)?["enabled"])
    }

    // ----------------------------------------- tests/test_element_text.py

    func testCleanTextNormalizesBeforeCapping() {
        let cases: [(STPyJSON, String?)] = [
            (.null, nil), (42, nil), ("", nil), ("    ", nil), ("  Café   検索  ✅  ", "Café 検索 ✅"),
            ("Se\u{200b}\u{200d}nd\u{ad}", "Send"), ("\u{2066}A\u{2069}\tB\r\nC\u{0}D\u{a0}E\u{2028}F", "A B C D E F"),
            (.string(String(repeating: "  ", count: 200) + String(repeating: "x", count: 199) + "   next"),
             String(repeating: "x", count: 199) + " "),
            (.string(String(repeating: "\u{200b}", count: 200) + String(repeating: "y", count: 201)),
             String(repeating: "y", count: 200)),
        ]
        for (v, want) in cases {
            let got = STElements.cleanText(v)
            XCTAssertTrue(got == nil ? want == nil : STPy.eq(got!, want ?? ""), "\(F.show(v)): \(got ?? "nil")")
        }
    }

    func testChangedTablesReadLikeTheScreen() throws {
        let control: STPyJSON = ["n": 7, "role": "AXButton", "title": "  Résumé   画面 ", "x": 10, "y": 12, "w": 20, "h": 8]
        let mixed = ElementsTests.with(ElementsTests.with(control, "n", 9), "title", "Se\u{200b}nd\nnow")
        let t = try STElements.parseTable(["table": "t1", "frame_seq": 2, "frame": [80, 60], "elements": [control, mixed]])
        XCTAssertEqual(t.lines(), ["#7 button \"Résumé 画面\" @20,16", "#9 button \"Send now\" @20,16"])
    }
}
