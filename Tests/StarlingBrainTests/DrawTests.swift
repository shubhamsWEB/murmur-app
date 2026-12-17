// The port of starling/draw.py (Starling @ e369e3e, MIT) held to the Python:
// - tests/fixtures/draw.json (docs/starling-port/recorders/draw.py): the constants, tokens, unquote, asks_for_secret,
//   strip_links, tens of thousands of draw lines through parse_line with format_line / base_verb / is_legacy /
//   text_of, to_frame on the grid at many frame sizes, DrawBudget scripts and feedback_line;
// - Starling's line fixture's texts (asks_for_secret and strip_links over thousands of texts);
// - repo/tests/test_draw.py (grammar, limits, legacy, feedback, links, secrets and colours; the server and prompt tests
//   belong to their modules) and the draw half of test_coordinates.py, ported.
// (The class is BrainDrawTests: StarlingCoreTests has a DrawTests of the client's.)

import Foundation
import XCTest
@testable import StarlingBrain

final class BrainDrawTests: XCTestCase {
    typealias F = LinesFixtures
    static let W = 128, H = 96

    func assertSame(_ a: STPyJSON, _ b: STPyJSON, _ what: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(F.same(a, b), "\(what)\n  swift  \(F.show(a))\n  python \(F.show(b))", file: file, line: line)
    }

    func cmd(_ line: String, elements: CommandElements? = nil) -> Parsed? {
        STCommands.parseLine(line, width: BrainDrawTests.W, height: BrainDrawTests.H, elements: elements)
    }

    func command(_ line: String) -> Command {
        guard let c = cmd(line)?.command else {
            XCTFail("not a command: \(line)")
            return Command("", STPyDict(), "")
        }
        return c
    }

    func reason(_ line: String) -> String { cmd(line)?.rejected?.reason ?? "<not rejected>" }

    static func fixtureTable(_ f: STPyJSON) -> ElementTable {
        let t = f["table"]!
        return ElementTable(t["table"]!.string!, 0, W, H, t["items"]!.object!.items.map { (Int($0.0)!, $0.1.object!) })
    }

    // ------------------------------------------------------------ fixture

    func testConstantsMatchPython() throws {
        let k = try F.load("draw")["constants"]!
        XCTAssertEqual(F.strings(k["SHAPES"]), STDraw.SHAPES)
        assertSame(F.sortedJSON(STDraw.DRAW_VERBS), k["DRAW_VERBS"]!)
        assertSame(.object(STPyDict(STDraw.DRAW_ALIASES.sorted { $0.key < $1.key }.map { ($0.key, .string($0.value)) })),
                   k["DRAW_ALIASES"]!)
        assertSame(F.sortedJSON(STDraw.ELEMENT_SHAPES), k["ELEMENT_SHAPES"]!)
        assertSame(F.sortedJSON(STDraw.ELEMENT_DRAW_VERBS), k["ELEMENT_DRAW_VERBS"]!)
        assertSame(F.sortedJSON(STDraw.ALL_DRAW_VERBS), k["ALL_DRAW_VERBS"]!)
        assertSame(.object(STPyDict(STDraw.LEGACY_KEYS.sorted { $0.key < $1.key }.map { ($0.key, F.sortedJSON($0.value)) })),
                   k["LEGACY_KEYS"]!)
        XCTAssertEqual(F.strings(k["COLORS"]), STDraw.COLORS)
        XCTAssertEqual(F.strings(k["REFUSED_ICONS"]), STDraw.REFUSED_ICONS)
        assertSame(.object(STPyDict(STDraw.SPEED_PRESETS.sorted { $0.value < $1.value }.map { ($0.key, .int($0.value)) })),
                   k["SPEED_PRESETS"]!)
        XCTAssertEqual(F.strings(k["EVENT_KINDS"]), STDraw.EVENT_KINDS)
        for (name, set) in [("LABELED", STDraw.LABELED), ("NEEDS_TEXT", STDraw.NEEDS_TEXT), ("WIDTHS", STDraw.WIDTHS),
                            ("ICONS", STDraw.ICONS), ("PACED", STDraw.PACED)]
        {
            assertSame(F.sortedJSON(set), k[name]!, name)
        }
        let ints: [(String, Int)] = [
            ("MAX_LABEL", STDraw.MAX_LABEL), ("MAX_TEXT", STDraw.MAX_TEXT), ("MAX_CARD", STDraw.MAX_CARD),
            ("MAX_ANSWER", STDraw.MAX_ANSWER), ("MAX_STROKE_POINTS", STDraw.MAX_STROKE_POINTS),
            ("MAX_INK_MOVES", STDraw.MAX_INK_MOVES), ("MAX_STEP", STDraw.MAX_STEP), ("MAX_WIDTH", STDraw.MAX_WIDTH),
            ("MIN_SPEED", STDraw.MIN_SPEED), ("MAX_SPEED", STDraw.MAX_SPEED), ("MIN_ALPHA", STDraw.MIN_ALPHA),
        ]
        for (name, v) in ints { XCTAssertEqual(k[name]?.int, v, name) }
    }

    func testTokensUnquoteSecretsAndLinksMatchPython() throws {
        let f = try F.load("draw")
        for c in f["tokens"]!.array! {
            let a = c.array!
            let got: STPyJSON
            switch STDraw.tokens(a[0].string!) {
            case .success(let t): got = .array(t.map(STPyJSON.string))
            case .failure(let b): got = .object(STPyDict([("bad", .string(b.reason))]))
            }
            assertSame(got, a[1], a[0].string!)
        }
        for c in f["unquote"]!.array! { XCTAssertEqual(STDraw.unquote(c.array![0].string!), c.array![1].string!) }
        for c in f["asks_for_secret"]!.array! {
            XCTAssertEqual(STDraw.asksForSecret(c.array![0].string!), c.array![1].bool!, c.array![0].string!)
        }
        for c in f["strip_links"]!.array! {
            XCTAssertEqual(STDraw.stripLinks(c.array![0].string!), c.array![1].string!, c.array![0].string!)
        }
    }

    func testStarlingsTextsMatchPython() throws {
        let texts = try F.linesCases()["texts"]!.array!
        var diffs: [String] = []
        for t in texts {
            let a = t.array!
            let s = a[0].string!
            if STDraw.asksForSecret(s) != (a[1].int == 1) { diffs.append("asks_for_secret \(STPy.repr(s))") }
            let want = a.count > 2 ? a[2].string! : s
            if !STPy.eq(STDraw.stripLinks(s), want) { diffs.append("strip_links \(STPy.repr(s))") }
        }
        XCTAssertTrue(diffs.isEmpty, "\(diffs.count) differences:\n" + diffs.prefix(20).joined(separator: "\n"))
        XCTAssertGreaterThan(texts.count, 6000)
    }

    func testEveryDrawLineParsesAsInPython() throws {
        let f = try F.load("draw")
        let t = BrainDrawTests.fixtureTable(f)
        let rows = f["lines"]!.array!
        var diffs: [String] = []
        F.host(windows: false) {
            for r in rows {
                let line = r["l"]!.string!
                let p = r["sized"]!.bool! ? STCommands.parseLine(line, width: BrainDrawTests.W, height: BrainDrawTests.H, elements: t)
                    : STCommands.parseLine(line)
                if !F.same(F.json(p), r["o"]!) {
                    diffs.append("\(line): \(F.show(F.json(p))) != \(F.show(r["o"]!))")
                    continue
                }
                if let c = p?.command, STDraw.ALL_DRAW_VERBS.contains(c.verb) {
                    if STDraw.formatLine(c) != r["format"]!.string! { diffs.append("format \(line)") }
                    if STDraw.baseVerb(c.verb) != r["base"]!.string! { diffs.append("base \(line)") }
                    if STDraw.isLegacy(c) != r["legacy"]!.bool! { diffs.append("legacy \(line)") }
                    if !STPy.eq(STDraw.textOf(c), r["text_of"]!.string!) { diffs.append("text_of \(line)") }
                }
            }
        }
        XCTAssertTrue(diffs.isEmpty, "\(diffs.count) differences:\n" + diffs.prefix(20).joined(separator: "\n"))
        XCTAssertGreaterThan(rows.count, 30000)
    }

    func testGridDrawingsComeToFramePixelsAsInPython() throws {
        let f = try F.load("draw")
        let t = BrainDrawTests.fixtureTable(f)
        for r in f["grid"]!.array! {
            let line = r["line"]!.string!
            let p = STCommands.parseLine(line, width: STCommands.GRID + 1, height: STCommands.GRID + 1, elements: t)
            if let parsed = r["parsed"] {
                assertSame(F.json(p), parsed, line)
                continue
            }
            assertSame(STDraw.toFrame(p!.command!, r["w"]!.int!, r["h"]!.int!).json, r["o"]!,
                       "\(line) at \(r["w"]!.int!)x\(r["h"]!.int!)")
        }
    }

    func testDrawBudgetsFollowPythonScripts() throws {
        let f = try F.load("draw")
        let t = BrainDrawTests.fixtureTable(f)
        func p(_ line: String) -> Command {
            STCommands.parseLine(line, width: BrainDrawTests.W, height: BrainDrawTests.H, elements: t)!.command!
        }
        for script in f["budget"]!.array! {
            let d = script["defaults"]!
            let b = DrawBudget(perTurn: d["per_turn"]!.int!, perWindow: d["per_window"]!.int!,
                               windowS: d["window_s"]!.number!, maxKept: d["max_kept"]!.int!,
                               answersPerTurn: d["answers_per_turn"]!.int!)
            for step in script["steps"]!.array! {
                let op = step["op"]!.array!
                var got: STPyJSON = .null
                switch op[0].string! {
                case "check": got = b.check(p(op[1].string!), op[2].number!).map(STPyJSON.string) ?? .null
                case "new_turn": b.newTurn()
                case "cleared": b.cleared()
                case "release": b.release(p(op[1].string!))
                case "dismissed": b.dismissed(F.strings(op[1]))
                default: XCTFail("\(op[0])")
                }
                let what = F.show(step["op"]!)
                assertSame(got, step["o"]!, what)
                XCTAssertEqual(b.times, step["times"]!.array!.map { $0.number! }, what)
                XCTAssertEqual(b.turnCount, step["turn_count"]!.int!, what)
                XCTAssertEqual(b.turnAnswers, step["turn_answers"]!.int!, what)
                XCTAssertEqual(b.kept.sorted(), F.strings(step["kept"]), what)
                XCTAssertEqual(b.keptAnonymous, step["kept_anonymous"]!.int!, what)
            }
        }
        let b = DrawBudget()
        XCTAssertEqual([b.perTurn, b.perWindow, b.maxKept, b.answersPerTurn], [12, 24, 8, 2])
        XCTAssertEqual(b.windowS, 10.0)
    }

    func testFeedbackLinesMatchPython() throws {
        for c in try F.load("draw")["feedback"]!.array! {
            let a = c.array!
            let ids = a[1].array.map { $0.map { $0.string! } }
            let got = a[2].string.map { STDraw.feedbackLine(a[0].string!, ids, $0) } ?? STDraw.feedbackLine(a[0].string!, ids)
            XCTAssertEqual(got, a[3].string!, F.show(c))
        }
    }

    // ------------------------------------------------- tests/test_draw.py

    func testEveryShapeParsesToACanonicalLine() {
        let cases: [(String, String, STPyJSON)] = [
            (#"box 10 10 50 20 "Save" @s color=red keep"#, "box",
             ["x": 10, "y": 10, "w": 50, "h": 20, "label": "Save", "id": "s", "color": "red", "keep": true]),
            ("rect 1 1 5 5", "box", ["x": 1, "y": 1, "w": 5, "h": 5]),
            ("ellipse 10 10 30 20", "ellipse", ["x": 10, "y": 10, "w": 30, "h": 20]),
            ("line 0 0 50 50 width=6", "line", ["x1": 0, "y1": 0, "x2": 50, "y2": 50, "width": 6]),
            (#"arrow 10 80 40 18 "Go" straight"#, "arrow", ["x1": 10, "y1": 80, "x2": 40, "y2": 18, "label": "Go", "straight": true]),
            ("stroke 1 1 20 20 40 5 speed=slow", "stroke", ["pts": [[1, 1], [20, 20], [40, 5]], "speed": 300]),
            (#"step 2 40 40 "Then this""#, "step", ["n": 2, "x": 40, "y": 40, "label": "Then this"]),
            (#"label 30 30 "Here" icon=star.fill"#, "label", ["x": 30, "y": 30, "text": "Here", "icon": "star.fill"]),
            (#"text 10 10 "hi" blue"#, "text", ["x": 10, "y": 10, "text": "hi", "color": "blue"]),
            ("pen 10 10 20 0 0 20 speed=fast width=3", "pen", ["x": 10, "y": 10, "moves": [[20, 0], [0, 20]], "speed": 1600, "width": 3]),
            ("highlighter 5 5 40 0", "marker", ["x": 5, "y": 5, "moves": [[40, 0]]]),
            ("erase @s", "erase", ["id": "s"]),
            ("erase 0 0 10 10", "erase", ["x": 0, "y": 0, "w": 10, "h": 10]),
            (###"answer "## Steps\n1. Open\n2. Click""###, "answer", ["text": "## Steps\n1. Open\n2. Click"]),
            ("answer the search is at the top", "answer", ["text": "the search is at the top"]),
            ("ink box 1 1 5 5", "box", ["x": 1, "y": 1, "w": 5, "h": 5]),
        ]
        for (line, verb, args) in cases {
            let p = command(line)
            XCTAssertEqual(p.verb, verb, line)
            assertSame(.object(p.args), args, line)
            let again = command(p.raw)
            XCTAssertEqual(again.verb, p.verb, line)
            XCTAssertEqual(again.args, p.args, line)
            XCTAssertEqual(again.raw, p.raw, line)
        }
        XCTAssertEqual(command("pen 10 10 20 0 0 20 speed=fast width=3").raw, "pen 10 10 20 0 0 20 width=3 speed=1600")
        XCTAssertEqual(command(#"card 30 30 "Line one\nLine two""#).str("text"), "Line one\nLine two")
    }

    func testElementShapesNeedTheTurnTable() {
        let t = ElementTable("t1", 17, BrainDrawTests.W, BrainDrawTests.H, [
            (1, ["role": "AXTextField", "placeholder": "Search", "x": 4, "y": 10, "w": 80, "h": 16]),
            (2, ["role": "AXButton", "title": "Search", "x": 90, "y": 10, "w": 30, "h": 16]),
            (3, ["role": "AXButton", "title": "Send", "enabled": false, "x": 4, "y": 60, "w": 30, "h": 16]),
        ])
        let box = STCommands.parseLine(#"box #2 "Search" color=#ff3b30cc"#, elements: t)!.command!
        XCTAssertEqual([box.verb, box.str("table"), box.raw], ["el_box", "t1", #"box #2 "Search" color=#ff3b30cc"#])
        XCTAssertEqual(box.int("el"), 2)
        XCTAssertEqual(STCommands.parseLine(#"step 3 #1 "Type""#, elements: t)?.command?.int("n"), 3)
        XCTAssertEqual(STCommands.parseLine(#"answer #1 "That one""#, elements: t)?.command?.verb, "el_answer")
        XCTAssertEqual(STCommands.parseLine("box #3", elements: t)?.command?.verb, "el_box")  // a disabled element may be shown
        XCTAssertTrue(Set(["el_box", "el_step", "el_answer"]).isSubset(of: STCommands.ELEMENT_REF_VERBS))
        for (line, why) in [("box #9", "no element #9"), ("line #1", "not #N")] {
            XCTAssertTrue(STCommands.parseLine(line, elements: t)?.rejected?.reason.contains(why) ?? false, line)
        }
        XCTAssertTrue(STCommands.parseLine("box #1")?.rejected?.reason.contains("no element table") ?? false)
    }

    func testLinesAreChecked() {
        let x = { (n: Int) in String(repeating: "x", count: n) }
        let cases: [(String, String)] = [
            ("box 100 90 50 20", "runs outside screenshot"), ("box 1 1 0 5", "positive W H"),
            ("pen 120 10 50 0", "runs outside screenshot at 170,10"), ("stroke 1 1", "2-48 points"),
            ("stroke 1 1 200 1", "outside screenshot"), ("box 1 1 5 5 frobnicate", "unknown box option"),
            ("box 1 1 5 5 color=chartreuse", "unknown color"), ("box 1 1 5 5 @no!", "bad id"), ("step 0 5 5", "1-99"),
            ("step 100 5 5", "1-99"), ("line 1 1 1 1", "two different points"), ("label 5 5", "label needs"),
            ("label 5 5 \"\(x(121))\"", "1-120 printable"), ("answer \"\(x(4001))\"", "4000"),
            ("card 5 5 \"\(x(601))\"", "600"), ("erase 1 1 5 5 @x", "erase needs"),
            ("line 0 0 5 5 width=30", "width must be"), ("pen 1 1 2 2 speed=9", "speed must be"),
            ("box 1 1 5 5 speed=fast", "unknown box option"), ("label 5 5 \"open", "unterminated"),
            ("pen 1 1 " + String(repeating: "1 0 ", count: 65), "1-64 moves"),
            ("circle 64 48 200", "larger than the screenshot"),
        ]
        for (line, why) in cases { XCTAssertTrue(reason(line).contains(why), "\(line): \(reason(line))") }
        for prose in ["Step 1: open settings", "Label the field", "Line 3 of the file", "Text me later", "Answer the question",
                      "Erase the field", "Box it up", "Pen the note", "clear the field first"]
        {
            XCTAssertNil(cmd(prose), prose)
        }
    }

    func testDrawLinesShowAndNeverAct() {
        for line in ["box 1 1 5 5", "pen 1 1 2 2", "answer \"x\"", "erase @a", "step 1 5 5 \"a\"", "clear", "marker 1 1 3 0"] {
            let p = command(line)
            XCTAssertTrue(STCommands.GUIDE_VERBS.contains(p.verb) && !STCommands.MUTATING.contains(p.verb), line)
        }
        XCTAssertTrue(STDraw.ALL_DRAW_VERBS.isDisjoint(with: STCommands.MUTATING))
    }

    func testGridLinesAreScaledLikeClicks() throws {
        var p = try LineParser(width: 1000, height: 500, space: STCommands.NORM1000)
        let out = p.feed("box 100 100 200 200 \"Here\"\npen 100 100 100 100\nstroke 0 0 500 500\nstep 1 500 500\nanswer 500 500 \"x\"\n")
            .map { $0.command! }
        assertSame(.object(out[0].args), ["x": 100, "y": 50, "w": 200, "h": 100, "label": "Here"])
        XCTAssertEqual(out[0].raw, "box 100 50 200 100 \"Here\"")
        XCTAssertEqual(out[0].asWritten, "box 100 100 200 200 \"Here\"")
        assertSame(out[1].args["moves"]!, [[100, 50]])
        XCTAssertEqual([out[1].int("x"), out[1].int("y")], [100, 50])
        assertSame(out[2].args["pts"]!, [[0, 0], [500, 250]])
        XCTAssertEqual([out[3].int("x"), out[3].int("y"), out[4].int("x"), out[4].int("y")], [500, 250, 500, 250])
    }

    func testBudgetPerTurnPerWindowAndKept() {
        let b = DrawBudget(perTurn: 3, perWindow: 5, windowS: 10, maxKept: 2)
        let lines = (0..<3).map { command("box 1 1 5 5 @k\($0) keep") }
        XCTAssertNil(b.check(lines[0], 0))
        XCTAssertNil(b.check(lines[1], 0))
        XCTAssertTrue(b.check(lines[2], 0)?.contains("kept") ?? false)
        XCTAssertNil(b.check(command("erase @k0"), 0))
        XCTAssertNil(b.check(lines[2], 0))  // erase frees one
        XCTAssertTrue(b.check(command("box 1 1 5 5"), 0)?.contains("this turn") ?? false)
        b.newTurn()
        XCTAssertNil(b.check(command("box 1 1 5 5"), 1))
        XCTAssertNil(b.check(command("box 1 1 5 5"), 1))
        b.newTurn()
        XCTAssertTrue(b.check(command("box 1 1 5 5"), 2)?.contains("too fast") ?? false)
        XCTAssertNil(b.check(command("box 1 1 5 5"), 20))  // the window moved on
        b.newTurn()
        XCTAssertNil(b.check(command("answer \"a\""), 30))
        XCTAssertNil(b.check(command("answer \"b\""), 30))
        XCTAssertTrue(b.check(command("answer \"c\""), 30)?.contains("answer cards") ?? false)
        XCTAssertNil(b.check(command("clear"), 30))
        XCTAssertTrue(b.kept.isEmpty)
        b.cleared()
        XCTAssertEqual(b.keptAnonymous, 0)
    }

    func testLegacyLinesGoToEveryClient() {
        XCTAssertTrue(STDraw.isLegacy(command("circle 40 18 12")) && STDraw.isLegacy(command("clear")))
        XCTAssertTrue(STDraw.isLegacy(command("highlight 4 10 80 16")))
        for line in ["circle 40 18 12 \"x\"", "arrow 1 1 9 9 red", "box 1 1 5 5", "pen 1 1 2 2", "answer \"x\""] {
            XCTAssertFalse(STDraw.isLegacy(command(line)), line)
        }
    }

    func testFeedbackLines() {
        XCTAssertTrue(STDraw.feedbackLine("cleared").contains("cleared your drawings"))
        XCTAssertTrue(STDraw.feedbackLine("moved", ["save"], "client").contains("@save"))
        XCTAssertTrue(STDraw.feedbackLine("moved").contains("look again"))
        XCTAssertEqual(STDraw.feedbackLine("dismissed", ["a"]), "The user dismissed @a. Do not draw it again unless asked.")
        XCTAssertEqual(STDraw.feedbackLine("dismissed", ["a"], "client"), "The client removed @a.")
        XCTAssertTrue(STDraw.feedbackLine("paused").contains("paused"))
    }

    func testAnswerAndCardLinksBecomePlainText() {
        let a = command(#"answer "Open [the docs](https://evil.example/x) or <https://evil.example/y> now""#)
        XCTAssertEqual(a.str("text"), "Open the docs or https://evil.example/y now")
        XCTAssertFalse(a.raw.contains("](") || a.raw.contains("<https"))
        XCTAssertEqual(command(#"card 5 5 "See [here](javascript:alert(1)""#).str("text"), "See here")
        XCTAssertEqual(STDraw.stripLinks("no [link] here (ok)"), "no [link] here (ok)")
    }

    func testDrawnWordsNeverAskForASecret() {
        for line in [#"label 5 5 "Enter your password""#, #"answer "Please type the verification code we sent""#,
                     #"card 5 5 "Confirm your Apple ID passcode here""#, #"text 5 5 "What is your PIN?""#,
                     #"box 1 1 5 5 "Re-enter password""#, #"step 1 5 5 "Paste the 2FA code""#]
        {
            XCTAssertTrue(reason(line).contains("password or code"), line)
        }
        for line in [#"label 5 5 "Password""#, #"answer "Open Settings > Passwords to see saved logins""#,
                     #"box 1 1 5 5 "Password field""#, #"answer "The code is in the README""#]
        {
            XCTAssertNotNil(cmd(line)?.command, line)
        }
    }

    func testNoSystemMarksAndNoInvisibleColours() {
        for icon in ["apple.logo", "applelogo"] {
            XCTAssertTrue(reason("label 5 5 \"x\" icon=\(icon)").contains("not allowed"))
        }
        XCTAssertEqual(command("label 5 5 \"x\" icon=lock.fill").str("icon"), "lock.fill")
        XCTAssertTrue(reason("box 1 1 5 5 color=#ff000010").contains("nearly invisible"))
        XCTAssertEqual(command("box 1 1 5 5 color=#ff000040").str("color"), "#ff000040")
    }

    func testKeptSlotsFreeWhenDismissedOrRefused() {
        let b = DrawBudget(maxKept: 2)
        let (a, n) = (command("box 1 1 5 5 @a keep"), command("box 1 1 5 5 keep"))
        XCTAssertNil(b.check(a, 0))
        XCTAssertNil(b.check(n, 0))
        XCTAssertTrue(b.check(command("box 1 1 5 5 @c keep"), 0)?.contains("kept") ?? false)
        b.dismissed(["a"])
        XCTAssertNil(b.check(command("box 1 1 5 5 @c keep"), 0))
        b.release(n)
        XCTAssertEqual(b.keptAnonymous, 0)
        XCTAssertNil(b.check(command("box 1 1 5 5 @d keep"), 0))
        b.release(command("box 1 1 5 5 @x"))
        XCTAssertEqual(b.kept, ["c", "d"])
    }

    // -------------------------------------- tests/test_coordinates.py (draw)

    func one(_ text: String, _ w: Int, _ h: Int) throws -> Command {
        try STCommands.parseAll(text, width: w, height: h, space: STCommands.NORM1000)[0].command!
    }

    func testGridInkTracksTheSamePathAsAbsolutePoints() throws {
        for tool in ["pen", "marker"] {
            let line = "\(tool) 0 0" + String(repeating: " 1 1", count: 12) + " -12 -12 @path keep"
            let ink = try one(line, 320, 180)
            let stroke = try one("stroke " + (0..<13).map { "\($0) \($0)" }.joined(separator: " ") + " 0 0", 320, 180)
            var (x, y) = (ink.int("x"), ink.int("y"))
            var points: [STPyJSON] = [[.int(x), .int(y)]]
            for m in ink.args["moves"]!.array! {
                x += m.array![0].int!
                y += m.array![1].int!
                points.append([.int(x), .int(y)])
            }
            assertSame(.array(points), stroke.args["pts"]!)
            XCTAssertEqual(ink.asWritten, line)
            XCTAssertTrue(ink.raw.hasSuffix("@path keep"))
        }
    }

    func testGridDrawingsAtTheEdgeStillParseInPixels() throws {
        for line in ["pen 900 500 100 0 -1000 0", "marker 500 900 0 100 0 -1000", "box 990 990 11 11 \"Corner\"",
                     "highlight 999 500 2 200", "ellipse 990 990 11 11", "erase 999 500 2 200"]
        {
            let drawing = try one(line, 1280, 720)
            let parsed = STCommands.parseLine(drawing.raw, width: 1280, height: 720)?.command
            XCTAssertEqual(parsed?.args, drawing.args, line)
            XCTAssertEqual(drawing.asWritten, line)
        }
    }

    func testGridLinesAndInkThatCollapseToOnePixelAreRejected() throws {
        for tool in ["line", "arrow"] {
            let line = "\(tool) 100 100 101 100"
            let out = try STCommands.parseAll(line + "\nclick 500 500", width: 320, height: 180, space: STCommands.NORM1000)
            XCTAssertEqual(out[0].rejected?.raw, line)
            XCTAssertEqual(out[0].index, 0)
            XCTAssertEqual(out[1].command?.raw, "click 160 90 left")
            XCTAssertEqual(out[1].index, 1)
        }
        for (line, w, h) in [("pen 100 100 300 200 -100 50", 1, 1), ("marker 500 500 1 0 0 1", 320, 180)] {
            let out = try STCommands.parseAll(line + "\nclick 500 500", width: w, height: h, space: STCommands.NORM1000)
            XCTAssertTrue(out[0].rejected?.reason.contains("longer than one pixel") ?? false)
            XCTAssertEqual(out[0].rejected?.raw, line)
            XCTAssertEqual(out[1].command?.index, 1)
        }
    }
}
