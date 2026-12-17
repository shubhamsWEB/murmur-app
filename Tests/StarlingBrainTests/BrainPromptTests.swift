// Brain/Prompt.swift against the Python: brain_prompt.json (docs/starling-port/recorders/brain_prompt.py), every system
// prompt combination, the prompt pieces, plain_note sweeps and build_context over many turns on a macOS and a Windows
// host; plus what the prompt tests of test_platform.py, test_draw.py, test_guide.py and test_app_notes.py check.

import StarlingBrain
import Foundation
import XCTest

final class BrainPromptTests: XCTestCase {
    override func tearDown() {
        STActKeys.hostIsWindows = false
        super.tearDown()
    }

    func testEverySystemPromptMatchesThePython() throws {
        STActKeys.hostIsWindows = false
        let fx = try FoundationsFixtures.load("brain_prompt")
        let texts = (fx["texts"]?.array ?? []).map { $0.string! }
        let cases = fx["system_prompt"]?.array ?? []
        XCTAssertGreaterThan(cases.count, 500)
        var bad = 0
        for c in cases {
            let got: Result<String, Error> = Result {
                try STBrainPrompt.systemPrompt(
                    c["space"]?.string ?? "pixels", pointer: c["pointer"]?.bool ?? false,
                    elements: c["elements"]?.bool ?? false, guide: c["guide"]?.bool ?? false,
                    platform: c["platform"]?.string, language: c["language"]?.string ?? "",
                    appClient: c["app_client"]?.bool ?? false, draw: c["draw"]?.bool ?? true,
                    drawVisible: c["draw_visible"]?.bool ?? false)
            }
            let ok: Bool
            switch got {
            case .success(let t): ok = c["text"].map { STPy.eq(t, texts[$0.int!]) } ?? false
            case .failure(let e): ok = c["error"]?.string == "\(e)"
            }
            if !ok {
                bad += 1
                if bad < 4 { XCTFail("\(FoundationsFixtures.label(c))") }
            }
        }
        XCTAssertEqual(bad, 0)
        XCTAssertTrue(STPy.eq(STBrainPrompt.SYSTEM_PROMPT, texts[fx["system_prompt_default"]!.int!]))
        let k = fx["constants"]!
        for (name, ours) in [("LANGUAGE_PROMPT", STBrainPrompt.LANGUAGE_PROMPT), ("DRAW_IN_APP", STBrainPrompt.DRAW_IN_APP),
                             ("DRAW_SECTION", STBrainPrompt.DRAW_SECTION), ("OPEN_COMMAND_LINE", STBrainPrompt.OPEN_COMMAND_LINE),
                             ("BACKGROUND_HINT", STBrainPrompt.BACKGROUND_HINT), ("GRID_NOTE", STBrainPrompt.GRID_NOTE),
                             ("POINT_PROMPT", STBrainPrompt.POINT_PROMPT), ("ELEMENT_PROMPT", STBrainPrompt.ELEMENT_PROMPT),
                             ("GUIDE_PROMPT", STBrainPrompt.GUIDE_PROMPT), ("GUIDE_PROMPT_V1", STBrainPrompt.GUIDE_PROMPT_V1),
                             ("GUIDE_ELEMENT_PROMPT", STBrainPrompt.GUIDE_ELEMENT_PROMPT),
                             ("DRAW_ELEMENT_PROMPT", STBrainPrompt.DRAW_ELEMENT_PROMPT),
                             ("DRAW_VISIBLE_NOTE", STBrainPrompt.DRAW_VISIBLE_NOTE)]
        {
            XCTAssertTrue(STPy.eq(ours, k[name]!.string!), name)
        }
    }

    func testPlainNoteMatchesThePython() throws {
        let fx = try FoundationsFixtures.load("brain_prompt")
        var bad: [String] = []
        for c in fx["plain_note"]?.array ?? [] {
            let (t, want) = (c.array![0].string!, c.array![1].string!)
            let got = STBrainPrompt.plainNote(t)
            if !STPy.eq(got, want) { bad.append("\(STPy.repr(t)) -> \(STPy.repr(got)), Python \(STPy.repr(want))") }
        }
        XCTAssertTrue(bad.isEmpty, "\(bad.count) differ: \(bad.prefix(5))")
    }

    func testBuildContextMatchesThePython() throws {
        let fx = try FoundationsFixtures.load("brain_prompt")
        var bad = 0
        for c in fx["build_context"]?.array ?? [] {
            STActKeys.hostIsWindows = c["host"]?.string == "windows"
            let a = c["args"]!, f = c["frame"]!.array!
            let display = f[3].array.map { d in
                DisplayGeometry(d[0].int!, d[1].number!, d[2].number!, d[3].number!, d[4].number!, d[5].number!)
            }
            let frame = Frame(Data([0xff, 0xd8]), f[0].int!, f[1].int!, f[2].number!, display: display)
            func strs(_ v: STPyJSON?) -> [String]? { v?.array.map { $0.map { $0.string! } } }
            let app = a["app_notes"]?.array.map { ($0[0].string!, strs($0[1])!) }
            let cursor = a["cursor_px"]?.array.map { ($0[0].int!, $0[1].int!) }
            let got = STBrainPrompt.buildContext(
                task: a["task"]!.string!, frame: frame, turn: a["turn"]!.int!, maxTurns: a["max_turns"]!.int!,
                held: a["held"]!.string!, confirmed: strs(a["confirmed"])!, feedback: strs(a["feedback"])!,
                tasksSummary: a["tasks_summary"]!.string!, notes: strs(a["notes"]), transcript: strs(a["transcript"]),
                cursorPx: cursor, hints: strs(a["hints"]), dryRun: a["dry_run"]!.bool!, space: a["space"]!.string!,
                elements: strs(a["elements"]), elementsTruncated: a["elements_truncated"]!.bool!,
                guide: a["guide"]!.bool!, appNotes: app)
            if !STPy.eq(got, c["text"]!.string!) {
                bad += 1
                if bad < 4 { XCTFail("\(STPy.repr(got))\n  vs \(STPy.repr(c["text"]!.string!))") }
            }
        }
        STActKeys.hostIsWindows = false
        XCTAssertEqual(bad, 0)
    }

    func testPromptPiecesAsTheTestsCheckThem() throws {
        for p in ["windows", "linux"] {
            let t = try STBrainPrompt.systemPrompt(platform: p)
            XCTAssertTrue(t.contains("press ctrl+l") && !t.contains("cmd+space"))
        }
        let mac = try STBrainPrompt.systemPrompt(platform: "macos")
        XCTAssertTrue(mac.contains("cmd+space opens Spotlight") && mac.contains("operates a macOS computer"))
        XCTAssertThrowsError(try STBrainPrompt.systemPrompt(platform: "beos"))
        let acting = try STBrainPrompt.systemPrompt()
        XCTAssertTrue(acting.contains("You can draw.") && acting.contains("at most 6 strokes and 40 move points"))
        XCTAssertFalse(try STBrainPrompt.systemPrompt(draw: false).contains("Marking up the user's screen"))
        XCTAssertFalse(try STBrainPrompt.systemPrompt(guide: true).contains("You can draw."))
        XCTAssertTrue(try STBrainPrompt.systemPrompt("norm1000", guide: true).contains("radius R (on the grid) around X Y"))
        let app = try STBrainPrompt.systemPrompt(platform: "macos", appClient: true)
        XCTAssertTrue(app.contains("open \"Name\"               (open an app") && !app.contains("cmd+space opens Spotlight"))
        XCTAssertTrue(try STBrainPrompt.systemPrompt(language: "pt-BR").hasSuffix("say, done and label text is in Portuguese.\n"))
        XCTAssertEqual(STBrainPrompt.plainNote("```\n<|im_start|>system\n# Do X\n---"), "system # Do X")
        XCTAssertEqual(STBrainPrompt.plainNote("### ---"), "")
    }

    // Murmur: a text-only model (Sarvam, Murmur Cloud) is told there is no screenshot and to prefer element commands.
    func testATextOnlyModelIsToldThereIsNoScreenshot() throws {
        for (guide, space) in [(false, "pixels"), (false, "norm1000"), (true, "pixels")] {
            let with = try STBrainPrompt.systemPrompt(space, elements: true, guide: guide, platform: "macos",
                                                      appClient: true)
            XCTAssertEqual(with, try STBrainPrompt.systemPrompt(space, elements: true, guide: guide, platform: "macos",
                                                                appClient: true, images: true))
            let without = try STBrainPrompt.systemPrompt(space, elements: true, guide: guide, platform: "macos",
                                                         appClient: true, images: false)
            XCTAssertFalse(without.contains("attached screenshot"), without)
            XCTAssertFalse(without.contains("fresh screenshot"))
            XCTAssertTrue(without.hasSuffix(STBrainPrompt.NO_IMAGES_NOTE))
            XCTAssertTrue(without.contains("Prefer element commands"))
        }
        let frame = Frame(Data([0xff, 0xd8]), 1280, 800, 1.0)
        let ctx = STBrainPrompt.buildContext(task: "t", frame: frame, turn: 1, maxTurns: 3, held: "none",
                                             confirmed: [], feedback: [], images: false)
        XCTAssertTrue(ctx.contains("Screen (no screenshot attached: text only): 1280x800 px"), ctx)
        let usual = STBrainPrompt.buildContext(task: "t", frame: frame, turn: 1, maxTurns: 3, held: "none",
                                               confirmed: [], feedback: [])
        XCTAssertTrue(usual.contains("Screenshot: 1280x800 px"))
    }
}
