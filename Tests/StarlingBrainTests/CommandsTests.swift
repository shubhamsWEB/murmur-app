// The port of starling/commands.py (Starling @ e369e3e, MIT) held to the Python:
// - tests/fixtures/commands.json (docs/starling-port/recorders/commands.py): constants, quote and unquote, the element
//   helpers, describe_command, the grid, format_command, grid_to_frame, parse_all, coordinate_space, model_space;
// - Starling's line fixture (brain/lines/tests/fixtures/lines_cases.json): every line, every streamed session and the
//   code point sweeps, as Starling's tests/test_lines_parity_fixture.py runs them against the Python;
// - repo/tests/test_commands.py and the parsing half of test_coordinates.py, ported.

import Foundation
import XCTest
@testable import StarlingBrain

final class CommandsTests: XCTestCase {
    typealias F = LinesFixtures

    func cmd(_ line: String, width: Int? = nil, height: Int? = nil, elements: CommandElements? = nil) -> Command {
        guard let c = STCommands.parseLine(line, width: width, height: height, elements: elements)?.command else {
            XCTFail("not a command: \(line)")
            return Command("", STPyDict(), "")
        }
        return c
    }

    func rejected(_ line: String, width: Int? = nil, height: Int? = nil) -> Rejected? {
        STCommands.parseLine(line, width: width, height: height)?.rejected
    }

    func args(_ c: Command) -> STPyJSON { .object(c.args) }

    func assertSame(_ a: STPyJSON, _ b: STPyJSON, _ what: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(F.same(a, b), "\(what)\n  swift  \(F.show(a))\n  python \(F.show(b))", file: file, line: line)
    }

    // ------------------------------------------------------------ fixture

    func testConstantsMatchPython() throws {
        let f = try F.load("commands")
        let k = f["constants"]!
        let sets: [(String, Set<String>)] = [
            ("INK_VERBS", STCommands.INK_VERBS), ("VERBS", STCommands.VERBS), ("ELEMENT_VERBS", STCommands.ELEMENT_VERBS),
            ("MUTATING", STCommands.MUTATING), ("POINTER", STCommands.POINTER), ("RECT_VERBS", STCommands.RECT_VERBS),
            ("SHOW_VERBS", STCommands.SHOW_VERBS), ("ELEMENT_REF_VERBS", STCommands.ELEMENT_REF_VERBS),
            ("COORD_VERBS", STCommands.COORD_VERBS), ("GUIDE_VERBS", STCommands.GUIDE_VERBS),
            ("STRING_VERBS", STCommands.STRING_VERBS),
        ]
        for (name, set) in sets { assertSame(F.sortedJSON(set), k[name]!, name) }
        assertSame(.object(STPyDict(STCommands.VERB_ALIASES.sorted { $0.key < $1.key }.map { ($0.key, .string($0.value)) })),
                   k["VERB_ALIASES"]!)
        let ints: [(String, Int)] = [
            ("MAX_STROKES_PER_TURN", STCommands.MAX_STROKES_PER_TURN), ("MAX_STROKE_POINTS", STCommands.MAX_STROKE_POINTS),
            ("MAX_WAIT_MS", STCommands.MAX_WAIT_MS), ("MIN_COPY_PX", STCommands.MIN_COPY_PX),
            ("MAX_TYPE_CHARS", STCommands.MAX_TYPE_CHARS), ("MAX_POINT_CHARS", STCommands.MAX_POINT_CHARS),
            ("MAX_OPEN_CHARS", STCommands.MAX_OPEN_CHARS), ("MAX_LABEL_CHARS", STCommands.MAX_LABEL_CHARS),
            ("MAX_ELEMENT_ID", STCommands.MAX_ELEMENT_ID), ("GRID", STCommands.GRID),
        ]
        for (name, v) in ints { assertSame(.int(v), k[name]!, name) }
        XCTAssertEqual(k["PIXELS"]?.string, STCommands.PIXELS)
        XCTAssertEqual(k["NORM1000"]?.string, STCommands.NORM1000)
        XCTAssertEqual(F.strings(k["NAME_KEYS"]), STCommands.NAME_KEYS)
        XCTAssertEqual(F.strings(k["COORDINATE_SPACES"]), STCommands.COORDINATE_SPACES)
        assertSame(F.sortedJSON(STDraw.ALL_DRAW_VERBS), f["draw_verbs"]!)
    }

    func testQuoteAndUnquoteMatchPython() throws {
        let f = try F.load("commands")
        for c in f["quote"]!.array! { XCTAssertEqual(STCommands.quote(c.array![0].string!), c.array![1].string!) }
        for c in f["unquote"]!.array! {
            let a = c.array!
            XCTAssertEqual(STCommands.unquote(a[0].string!), a[1].string!, a[0].string!)
            XCTAssertEqual(STCommands.unterminatedQuote(a[0].string!), a[2].bool!, a[0].string!)
        }
    }

    func testElementHelpersMatchPython() throws {
        let f = try F.load("commands")
        let cases = f["elements"]!.array!
        for c in cases {
            let el = c["el"]!.object!
            let what = F.show(c["el"]!)
            XCTAssertEqual(STCommands.elementName(el), c["name"]!.string!, what)
            XCTAssertEqual(STCommands.elementRole(el), c["role"]!.string!, what)
            XCTAssertEqual(STCommands.elementDescribe(el), c["describe"]!.string!, what)
            XCTAssertEqual(STCommands.elementNames(el), F.strings(c["names"]), what)
            XCTAssertEqual(STCommands.elementDialog(el), c["dialog"]!.string!, what)
        }
        XCTAssertGreaterThan(cases.count, 30)
    }

    func testElementCommandsDescribeThemselvesAsInPython() throws {
        let f = try F.load("commands")
        let tables = f["tables"]!.array!.map(F.elements)
        try F.host(windows: false) {
            for c in f["commands"]!.array! {
                let line = c["line"]!.string!
                let p = STCommands.parseLine(line, width: 100, height: 90, elements: tables[c["t"]!.int!])
                assertSame(F.json(p), c["o"]!, line)
                guard let cmd = p?.command else { continue }
                assertSame(STCommands.commandElement(cmd) ?? .null, c["element"]!, line)
                XCTAssertEqual(STCommands.elementText(cmd), c["element_text"]!.string!, line)
                XCTAssertEqual(STCommands.describeCommand(cmd), c["describe"]!.string!, line)
                XCTAssertEqual(cmd.summary(), c["summary"]!.string!)
                XCTAssertEqual(cmd.asWritten, c["as_written"]!.string!)
            }
        }
    }

    func testGridConversionMatchesPython() throws {
        let f = try F.load("commands")
        for c in f["grid"]!["to_px"]!.array! {
            let a = c.array!
            XCTAssertEqual(STCommands.gridToPx(a[0].int!, a[1].int!), a[2].int!, F.show(c))
        }
        for c in f["grid"]!["len_to_px"]!.array! {
            let a = c.array!
            XCTAssertEqual(STCommands.gridLenToPx(a[0].int!, a[1].int!), a[2].int!, F.show(c))
        }
        try F.host(windows: false) {
            for c in f["format_command"]!.array! {
                let line = c["line"]!.string!
                let p = STCommands.parseLine(line, width: 1001, height: 1001)
                assertSame(F.json(p), c["o"]!, line)
                XCTAssertEqual(STCommands.formatCommand(p!.command!), c["formatted"]!.string!, line)
            }
            let rows = f["grid_to_frame"]!.array!
            for c in rows {
                let line = c["line"]!.string!
                let p = STCommands.parseLine(line, width: STCommands.GRID + 1, height: STCommands.GRID + 1)!.command!
                assertSame(STCommands.gridToFrame(p, c["w"]!.int!, c["h"]!.int!).json, c["o"]!, "\(line) \(c["w"]!.int!)x\(c["h"]!.int!)")
            }
            XCTAssertGreaterThan(rows.count, 500)
        }
    }

    func testParseAllAndItsRefusalsMatchPython() throws {
        let f = try F.load("commands")
        let tables = f["tables"]!.array!.map(F.elements)
        try F.host(windows: false) {
            for c in f["parse_all"]!.array! {
                let e = c["t"]!.int.map { tables[$0] }
                let got: STPyJSON
                do {
                    got = .array(try STCommands.parseAll(c["text"]!.string!, width: c["w"]!.int, height: c["h"]!.int,
                                                         space: c["space"]!.string!, elements: e).map(\.json))
                } catch let error as STPyValueError {
                    got = .object(STPyDict([("error", "ValueError"), ("message", .string(error.description))]))
                }
                assertSame(got, c["o"]!, F.show(c))
            }
        }
    }

    func testCoordinateSpaceAndModelSpaceMatchPython() throws {
        let f = try F.load("commands")
        for c in f["coordinate_space"]!.array! {
            let attr = c["attr"]!.string.flatMap { $0 == "<missing>" ? nil : $0 }
            let got: STPyJSON
            do {
                got = .object(STPyDict([("ok", .string(try STCommands.coordinateSpace(attr, c["override"]!.string)))]))
            } catch let error as STPyValueError {
                got = .object(STPyDict([("error", "ValueError"), ("message", .string(error.description))]))
            }
            assertSame(got, c["o"]!, F.show(c))
        }
        for c in f["model_space"]!.array! {
            XCTAssertEqual(STCommands.modelSpace(c.array![0].string!), c.array![1].string!, c.array![0].string!)
        }
    }

    // --------------------------------------- Starling's lines_cases.json

    /// lines_cases.json replaces an element command's element and table with markers.
    static func project(_ p: Parsed?) -> STPyJSON {
        guard var o = p?.json.object else { return .null }
        if var a = o["args"]?.object, a["element"] != nil {
            a["element"] = "<el>"
            a["table"] = "<table>"
            o["args"] = .object(a)
        }
        return .object(o)
    }

    func testEveryLineOfStarlingsFixtureParsesAlike() throws {
        let f = try F.linesCases()
        let tables = f["tables"]!.array!.map(F.elements)
        let lines = f["lines"]!.array!
        var diffs: [String] = []
        for c in lines {
            let e = c["e"]!.int.map { tables[$0] }
            let got = F.host(windows: c["k"]!.bool!) {
                CommandsTests.project(STCommands.parseLine(c["l"]!.string!, width: c["w"]!.int, height: c["h"]!.int,
                                                           index: c["i"]!.int!, elements: e))
            }
            if !F.same(got, c["o"]!) { diffs.append("\(F.show(c["l"]!)): \(F.show(got)) != \(F.show(c["o"]!))") }
        }
        XCTAssertTrue(diffs.isEmpty, "\(diffs.count) differences:\n" + diffs.prefix(20).joined(separator: "\n"))
        XCTAssertGreaterThan(lines.count, 5000)
    }

    func testEveryStreamedSessionParsesAlike() throws {
        let f = try F.linesCases()
        let tables = f["tables"]!.array!.map(F.elements)
        for s in f["sessions"]!.array! {
            try F.host(windows: s["k"]!.bool!) {
                var p = try LineParser(width: s["w"]!.int, height: s["h"]!.int, space: s["space"]!.string!,
                                       elements: s["e"]!.int.map { tables[$0] })
                for (op, want) in zip(s["ops"]!.array!, s["results"]!.array!) {
                    let got = op.array![0].string == "feed" ? p.feed(op.array![1].string!) : p.flush()
                    assertSame(.array(got.map(CommandsTests.project)), want, F.show(op))
                }
                XCTAssertEqual(p.prose, F.strings(s["prose"]))
                XCTAssertEqual(p.count, s["count"]!.int!)
            }
        }
    }

    static let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-_".unicodeScalars)

    static func normalize(_ v: STPyJSON, _ ch: Unicode.Scalar) -> STPyJSON {
        switch v {
        case .string(var s):
            let c = String(Character(ch))
            let r = STPy.repr(c)
            let esc = STPy.slice(r, 1, -1)
            if !STPy.eq(esc, c), !STPy.contains(esc, c) { s = STPy.replace(s, esc, "\u{27e6}r\u{27e7}") }
            return .string(STPy.replace(s, c, "\u{27e6}c\u{27e7}"))
        case .array(let a): return .array(a.map { normalize($0, ch) })
        case .object(let o): return .object(STPyDict(o.items.map { ($0.0, normalize($0.1, ch)) }))
        default: return v
        }
    }

    func testLineTemplatesMatchPythonOnEverySweptCodePoint() throws {
        let f = try F.linesCases()
        let sample = F.elements(STPyJSON.object(STPyDict([
            ("table", "t1"),
            ("items", .object(STPyDict([
                ("1", ["n": 1, "role": "AXTextField", "title": "Search", "x": 10, "y": 10, "w": 200, "h": 20]),
                ("2", ["n": 2, "role": "AXButton", "title": "Send", "x": 220, "y": 10, "w": 40, "h": 20]),
                ("3", ["n": 3, "role": "AXButton", "title": "Archive", "enabled": false, "x": 10, "y": 40, "w": 40, "h": 20]),
                ("4", ["n": 4, "role": "AXButton", "help": "Move to Trash", "x": 60, "y": 40, "w": 20, "h": 20]),
                ("5", ["n": 5, "role": "AXGroup", "x": 0, "y": 0, "w": 400, "h": 300]),
            ]))),
        ])))
        var cps: [UInt32] = []
        for r in f["domain"]!.array! { cps += Array(UInt32(r.array![0].int!)...UInt32(r.array![1].int!)) }
        let cats = Array(f["categories"]!.string!.unicodeScalars)
        // Only the code points this Python reads as the fixture's Python did (all of them: both are 3.13).
        var checked: [(Int, Unicode.Scalar)] = []
        for (i, cp) in cps.enumerated() {
            guard let ch = Unicode.Scalar(cp) else { continue }
            if PyUnicode.category(ch) == String(String.UnicodeScalarView(cats[(2 * i)..<(2 * i + 2)])) { checked.append((i, ch)) }
        }
        XCTAssertGreaterThan(Double(checked.count), 0.95 * Double(cps.count))
        let sweeps = f["sweeps"]!.array!
        XCTAssertGreaterThanOrEqual(sweeps.count, 34)
        // One template per worker (parsing is pure; the host is set once, before).
        let results = UnsafeMutableBufferPointer<[String]>.allocate(capacity: sweeps.count)
        results.initialize(repeating: [])
        defer { results.deallocate() }
        F.host(windows: false) {
            DispatchQueue.concurrentPerform(iterations: sweeps.count) { k in
                let s = sweeps[k]
                let template = s["template"]!.string!
                let width = s["width"]!.int!
                let code = Array(s["code"]!.string!.unicodeScalars)
                let outs = F.strings(s["outs"])
                var diffs: [String] = []
                for (i, ch) in checked {
                    var idx = 0
                    for d in code[(i * width)..<((i + 1) * width)] { idx = idx * 64 + CommandsTests.alphabet.firstIndex(of: d)! }
                    let line = STPy.replace(template, "{}", String(Character(ch)))
                    let p = STCommands.parseLine(line, width: 1280, height: 800, elements: sample)
                    let got = STPy.jsonDumps(CommandsTests.normalize(CommandsTests.project(p), ch), ensureAscii: false,
                                             sortKeys: true)
                    if got != outs[idx] {
                        diffs.append("\(STPy.repr(template)) U+\(String(ch.value, radix: 16)): \(got) != \(outs[idx])")
                    }
                }
                results[k] = diffs
            }
        }
        let diffs = results.flatMap { $0 }
        XCTAssertTrue(diffs.isEmpty, "\(diffs.count) differences:\n" + diffs.prefix(20).joined(separator: "\n"))
    }

    // ----------------------------------------- tests/test_commands.py

    func testNumericBounds() {
        for prefix in ["wait ", "click 0 0 x", "task activate ", "scroll 0 0 0 "] {
            XCTAssertNotNil(rejected(prefix + String(repeating: "9", count: 5000)), prefix)
        }
        assertSame(args(cmd("move 2.5 3.5")), ["x": 2, "y": 4])
    }

    func testCutOffQuotedTextIsRejected() {
        for line in ["type \"rm -rf ~/Doc", "say \"half", "type 'x", "type \"", "done \"all good", "task add \"x"] {
            XCTAssertTrue(rejected(line)?.reason.contains("unterminated") ?? false, line)
        }
        assertSame(args(cmd(#"type "say \"hi\"""#)), ["text": "say \"hi\""])
        assertSame(args(cmd("say 'it's fine'")), ["text": "it's fine"])
        assertSame(args(cmd("say don't stop")), ["text": "don't stop"])
    }

    func testBasicVerbs() {
        F.host(windows: false) {
            assertSame(args(cmd("move 10 20")), ["x": 10, "y": 20])
            assertSame(args(cmd("click 5 6")), ["x": 5, "y": 6, "button": "left", "count": 1])
            assertSame(args(cmd("click 5 6 right x2")), ["x": 5, "y": 6, "button": "right", "count": 2])
            XCTAssertEqual(cmd("double 1 2").verb, "double")
            assertSame(args(cmd("drag 1 2 3 4")), ["x1": 1, "y1": 2, "x2": 3, "y2": 4])
            assertSame(args(cmd("scroll 100 200 0 300")), ["x": 100, "y": 200, "dx": 0, "dy": 300])
            assertSame(args(cmd("type \"hello world\"")), ["text": "hello world"])
            assertSame(args(cmd("press cmd+shift+t")), ["keys": ["cmd", "shift", "t"]])
            assertSame(args(cmd("press Enter")), ["keys": ["return"]])
            assertSame(args(cmd("hold shift")), ["key": "shift", "modifier": true])
            XCTAssertEqual(cmd("release shift").str("key"), "shift")
            assertSame(args(cmd("wait 250")), ["ms": 250])
            assertSame(args(cmd("inspect 1 2 30 40")), ["x": 1, "y": 2, "w": 30, "h": 40])
            assertSame(args(cmd("say \"on it\"")), ["text": "on it"])
            assertSame(args(cmd("done \"searched\"")), ["text": "searched"])
            assertSame(args(cmd("note \"remember\"")), ["text": "remember"])
            assertSame(args(cmd("task add \"buy milk\"")), ["op": "add", "text": "buy milk"])
            assertSame(args(cmd("task activate 3")), ["op": "activate", "id": 3])
            assertSame(args(cmd("task done 3")), ["op": "done", "id": 3])
        }
    }

    func testLenientForms() {
        XCTAssertEqual(cmd("- click 10, 20").int("x"), 10)
        XCTAssertEqual(cmd("1. click(10, 20)").int("y"), 20)
        assertSame(cmd("`press cmd+l`").args["keys"]!, ["cmd", "l"])
        assertSame(args(cmd("click 10.6 20.2")), ["x": 11, "y": 20, "button": "left", "count": 1])
        XCTAssertEqual(cmd("type “smart quotes”").str("text"), "smart quotes")
        XCTAssertEqual(cmd(#"type "line\nbreak \"q\"""#).str("text"), "line\nbreak \"q\"")
        assertSame(cmd("press cmd + l").args["keys"]!, ["cmd", "l"])
        XCTAssertEqual(cmd("hotkey cmd+t").verb, "press")
        XCTAssertEqual(cmd("doubleclick 3 4").verb, "double")
    }

    func testProseIsIgnored() {
        for line in ["I will open the browser now.", "Move the mouse to the search box", "Type the query into the box", "",
                     "# comment"]
        {
            XCTAssertNil(STCommands.parseLine(line), line)
        }
    }

    func testRejections() {
        XCTAssertNotNil(rejected("click 10"))
        XCTAssertNotNil(rejected("press cmd+notakey"))
        XCTAssertNotNil(rejected("wait 999999"))
        XCTAssertNotNil(rejected("click 2000 10", width: 1280, height: 800))
        XCTAssertNotNil(rejected("click 1 2 sideways"))
        XCTAssertNotNil(rejected("task activate abc"))
        XCTAssertNotNil(rejected("type \"\""))
    }

    func testIncrementalParserEmitsOnlyCompleteLines() throws {
        var p = try LineParser(width: 1280, height: 800)
        XCTAssertTrue(p.feed("click 1").isEmpty)
        XCTAssertFalse(p.feed("0 20\npre").isEmpty)
        XCTAssertEqual(p.buffer, "pre")
        let out = p.feed("ss return\ntype \"a")
        XCTAssertEqual(out.compactMap { $0.command?.verb }, ["press"])
        XCTAssertEqual(p.feed("b\"\n")[0].command?.str("text"), "ab")
        XCTAssertTrue(p.flush().isEmpty)
    }

    func testCodeFencesAndFlush() throws {
        let out = try STCommands.parseAll("```\nclick 1 2\npress return\n```\ndone \"ok\"")
        XCTAssertEqual(out.compactMap { $0.command?.verb }, ["click", "press", "done"])
        XCTAssertEqual(out.map(\.index), [0, 1, 2])
    }

    // ------------------------------------- tests/test_coordinates.py

    func one(_ text: String, _ w: Int, _ h: Int, _ space: String = STCommands.NORM1000) throws -> Command {
        let out = try STCommands.parseAll(text, width: w, height: h, space: space)
        XCTAssertEqual(out.count, 1)
        return out[0].command!
    }

    func testGridPointsLandOnTheFixture() throws {
        let field = try one("click 414 384 left\n", 872, 576)
        XCTAssertEqual([field.int("x"), field.int("y")], [361, 221])
        XCTAssertEqual(field.raw, "click 361 221 left")
        XCTAssertEqual(field.source, "click 414 384 left")
        let button = try one("click 858 384 left\n", 872, 576)
        XCTAssertEqual([button.int("x"), button.int("y")], [748, 221])
        XCTAssertEqual(try one("click 809 786 left\n", 1280, 831).raw, "click 1035 653 left")
        let p = try one("click 414 384 left\n", 872, 576, STCommands.PIXELS)
        XCTAssertNil(p.source)
        XCTAssertEqual(p.asWritten, p.raw)
    }

    func testGridBoundsEdgesAndConversions() throws {
        let edge = try one("click 1000 1000\n", 872, 576)
        XCTAssertEqual([edge.int("x"), edge.int("y")], [871, 575])
        XCTAssertNotNil(try STCommands.parseAll("click 1200 5\n", width: 1280, height: 831, space: STCommands.NORM1000)[0].rejected)
        let d = try one("drag 0 500 1000 500\n", 872, 576)
        assertSame(args(d), ["x1": 0, "y1": 288, "x2": 871, "y2": 288])
        XCTAssertEqual(d.raw, "drag 0 288 871 288")
        assertSame(args(try one("inspect 500 500 100 50\n", 872, 576)), ["x": 436, "y": 288, "w": 87, "h": 29])
        let s = try one("scroll 500 500 0 300\n", 872, 576)
        XCTAssertEqual([s.int("x"), s.int("y"), s.int("dx"), s.int("dy")], [436, 288, 0, 300])
        XCTAssertEqual(try one("click 500 500 right x2\n", 872, 576).raw, "click 436 288 right x2")
        let t = try one("type \"Jev\"\n", 872, 576)
        XCTAssertEqual(t.raw, "type \"Jev\"")
        XCTAssertNil(t.source)
    }

    func testUnknownOrUnsizedSpacesAreRefused() throws {
        XCTAssertThrowsError(try LineParser(width: 10, height: 10, space: "percent"))
        for (w, h) in [(nil, 576), (872, nil), (nil, nil), (0, 576), (872, 0)] as [(Int?, Int?)] {
            XCTAssertThrowsError(try LineParser(width: w, height: h, space: STCommands.NORM1000)) {
                XCTAssertTrue(String(describing: $0).contains("width and height"))
            }
            XCTAssertThrowsError(try STCommands.parseAll("click 414 384\n", width: w, height: h, space: STCommands.NORM1000))
        }
        XCTAssertEqual(try STCommands.parseAll("click 414 384\n")[0].command?.int("x"), 414)
    }

    func testProviderConventions() throws {
        XCTAssertEqual(try STCommands.coordinateSpace(STCommands.NORM1000), STCommands.NORM1000)
        XCTAssertEqual(try STCommands.coordinateSpace(nil), STCommands.PIXELS)
        XCTAssertEqual(try STCommands.coordinateSpace(STCommands.NORM1000, "pixels"), STCommands.PIXELS)
        XCTAssertEqual(try STCommands.coordinateSpace(STCommands.NORM1000, "auto"), STCommands.NORM1000)
        XCTAssertThrowsError(try STCommands.coordinateSpace(STCommands.NORM1000, "percent"))
        for (model, space) in [("qwen3-vl:4b-instruct", "norm1000"), ("Qwen/Qwen3-VL-8B-Instruct-GGUF", "norm1000"),
                               ("qwen/qwen3-vl-32b-instruct", "norm1000"), ("qwen2.5vl:7b", "pixels"),
                               ("qwen3:4b", "pixels"), ("Qwen3-VL/custom-pixel-model", "pixels")]
        {
            XCTAssertEqual(STCommands.modelSpace(model), space, model)
        }
    }

    func testMenusByKeyboardParseAndWindowsReadsDeleteAsForwardDelete() {
        for line in ["press cmd+shift+/", "press cmd+,", "press down", "press return"] { _ = cmd(line) }
        F.host(windows: true) { assertSame(cmd("press delete").args["keys"]!, ["forwarddelete"]) }
        F.host(windows: false) { assertSame(cmd("press delete").args["keys"]!, ["delete"]) }
    }
}
