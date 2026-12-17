// The port of starling/instant.py (Starling @ e369e3e, MIT) held to the Python:
// - tests/fixtures/instant.json (docs/starling-port/recorders/instant.py): match() over every test phrase and thousands
//   more, under each platform, app, brain host and recent scroll; code point sweeps over 46 templates; plan(),
//   is_browser, _scaled and pointer_in_frame;
// - repo/tests/test_instant.py, test_instant_browser_only.py, test_instant_shortcuts.py and the instant half of
//   test_open_links.py / test_open_links_release_checks.py, ported (their wire and gate halves belong to the session and
//   the gate).

import Foundation
import XCTest
@testable import StarlingBrain

final class InstantTests: XCTestCase {
    typealias F = LinesFixtures

    func assertSame(_ a: STPyJSON, _ b: STPyJSON, _ what: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(F.same(a, b), "\(what)\n  swift  \(F.show(a))\n  python \(F.show(b))", file: file, line: line)
    }

    static func json(_ i: Intent) -> STPyJSON {
        .object(STPyDict([
            ("kind", .string(i.kind)), ("text", .string(i.text)), ("keys", .array(i.keys.map(STPyJSON.string))),
            ("dx", .int(i.dx)), ("dy", .int(i.dy)), ("button", .string(i.button)), ("count", .int(i.count)),
            ("scale", .float(i.scale)), ("pages", .float(i.pages)),
        ]))
    }

    static func matchJSON(_ body: () throws -> Intent?) -> STPyJSON {
        do {
            return try body().map(json) ?? .null
        } catch {
            return .object(STPyDict([("error", "ValueError"), ("message", .string(String(describing: error)))]))
        }
    }

    static func intent(_ v: STPyJSON) -> Intent {
        Intent(v["kind"]!.string!, text: v["text"]!.string!, keys: F.strings(v["keys"]), dx: v["dx"]!.int!,
               dy: v["dy"]!.int!, button: v["button"]!.string!, count: v["count"]!.int!, scale: v["scale"]!.number!,
               pages: v["pages"]!.number!)
    }

    func m(_ text: String, platform: String? = "macos", app: String? = nil) -> Intent? {
        try! STInstant.match(text, platform: platform, app: app)
    }

    func after(_ text: String, _ last: (Double, Int, Int), _ now: Double) -> Intent? {
        try! STInstant.match(text, lastScroll: last, now: now)
    }

    // ------------------------------------------------------------ fixture

    func testConstantsMatchPython() throws {
        let k = try F.load("instant")["constants"]!
        XCTAssertEqual(k["REPEAT_WINDOW_S"]?.number, STInstant.REPEAT_WINDOW_S)
        XCTAssertEqual(k["NOTCH_PX"]?.int, STInstant.NOTCH_PX)
        XCTAssertEqual(k["DEFAULT_NOTCHES"]?.int, STInstant.DEFAULT_NOTCHES)
        XCTAssertEqual(k["MAX_NOTCHES"]?.int, STInstant.MAX_NOTCHES)
        XCTAssertEqual(k["MAX_OPEN_CHARS"]?.int, STInstant.MAX_OPEN_CHARS)
        XCTAssertEqual(k["PAGE_FRACTION"]?.number, STInstant.PAGE_FRACTION)
        XCTAssertEqual(k["MAX_PAGES"]?.int, STInstant.MAX_PAGES)
        XCTAssertEqual(k["MAX_LINK_CHARS"]?.int, STInstant.MAX_LINK_CHARS)
        XCTAssertEqual(F.strings(k["BROWSER_ONLY"]), STInstant.BROWSER_ONLY.sorted())
        XCTAssertEqual(F.strings(k["BROWSER_NAMES"]), STInstant.BROWSER_NAMES.sorted())
    }

    func testEveryPhraseMatchesAsInPython() throws {
        let cases = try F.load("instant")["match"]!.array!
        var diffs: [String] = []
        F.host(windows: false) {
            for c in cases {
                let t = c["t"]!.string!
                let got = InstantTests.matchJSON { try STInstant.match(t, platform: "macos", app: "Safari") }
                if !F.same(got, c["o"]!) { diffs.append("\(STPy.repr(t)): \(F.show(got)) != \(F.show(c["o"]!))") }
            }
        }
        XCTAssertTrue(diffs.isEmpty, "\(diffs.count) differences:\n" + diffs.prefix(20).joined(separator: "\n"))
        XCTAssertGreaterThan(cases.count, 7000)
    }

    func testPlatformAppHostAndRecentScrollDecideAsInPython() throws {
        let f = try F.load("instant")
        var diffs: [String] = []
        for c in f["context"]!.array! {
            F.host(windows: c["host"]!.string == "windows") {
                let last = c["last_scroll"]?.array.map { ($0[0].number!, $0[1].int!, $0[2].int!) }
                let got = InstantTests.matchJSON {
                    try STInstant.match(c["t"]!.string!, lastScroll: last, now: c["now"]?.number,
                                        platform: c["platform"]!.string, app: c["app"]!.string)
                }
                if !F.same(got, c["o"]!) { diffs.append("\(F.show(c)): \(F.show(got))") }
            }
        }
        XCTAssertTrue(diffs.isEmpty, "\(diffs.count) differences:\n" + diffs.prefix(20).joined(separator: "\n"))
        F.host(windows: false) {
            for c in f["odd"]!.array! {
                let got = InstantTests.matchJSON { try STInstant.match(c["t"]!.string!, platform: "macos", app: "Safari") }
                assertSame(got, c["o"]!, "len \(c["len"]!.int!)")
            }
        }
    }

    static let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-_".unicodeScalars)

    static func normalize(_ v: STPyJSON, _ ch: String) -> STPyJSON {
        switch v {
        case .string(let s): return .string(STPy.replace(s, ch, "\u{27e6}c\u{27e7}"))
        case .array(let a): return .array(a.map { normalize($0, ch) })
        case .object(let o): return .object(STPyDict(o.items.map { ($0.0, normalize($0.1, ch)) }))
        default: return v
        }
    }

    func testTemplatesMatchAsInPythonOnEverySweptCodePoint() throws {
        let f = try F.load("instant")
        let domain = f["domain"]!.array!.map { Unicode.Scalar(UInt32($0.int!))! }
        let sweeps = f["sweeps"]!.array!
        let results = UnsafeMutableBufferPointer<[String]>.allocate(capacity: sweeps.count)
        results.initialize(repeating: [])
        defer { results.deallocate() }
        F.host(windows: false) {
            DispatchQueue.concurrentPerform(iterations: sweeps.count) { k in
                let s = sweeps[k]
                let template = s["template"]!.string!
                let width = s["width"]!.int!
                let outs = F.strings(s["outs"])
                let code = Array(s["code"]!.string!.unicodeScalars)
                var diffs: [String] = []
                for (i, sc) in domain.enumerated() {
                    var idx = 0
                    for d in code[(i * width)..<((i + 1) * width)] { idx = idx * 64 + InstantTests.alphabet.firstIndex(of: d)! }
                    let ch = String(String.UnicodeScalarView([sc]))
                    let got = InstantTests.normalize(InstantTests.matchJSON {
                        try STInstant.match(STPy.replace(template, "{}", ch), platform: "macos", app: "Safari")
                    }, ch)
                    let want = try! STPy.jsonLoads(outs[idx])
                    if !F.same(got, want) {
                        diffs.append("\(STPy.repr(template)) U+\(String(sc.value, radix: 16)): \(F.show(got)) != \(outs[idx])")
                    }
                }
                results[k] = diffs
            }
        }
        let diffs = results.flatMap { $0 }
        XCTAssertTrue(diffs.isEmpty, "\(diffs.count) differences:\n" + diffs.prefix(20).joined(separator: "\n"))
        XCTAssertGreaterThan(domain.count * sweeps.count, 500_000)
    }

    func testPlansMatchPython() throws {
        for c in try F.load("instant")["plan"]!.array! {
            let pointer = c["pointer"]!.array.map { ($0[0].int!, $0[1].int!) }
            let got: STPyJSON
            do {
                got = .object(STPyDict([("ok", .array(try STInstant.plan(InstantTests.intent(c["intent"]!), c["w"]!.int!,
                                                                          c["h"]!.int!, pointer).map(STPyJSON.string)))]))
            } catch let e as InstantError {
                got = .object(STPyDict([("error", "InstantError"), ("message", .string(e.message))]))
            }
            assertSame(got, c["o"]!, F.show(c))
        }
    }

    func testBrowsersScalingAndPointerMappingMatchPython() throws {
        let f = try F.load("instant")
        for c in f["is_browser"]!.array! {
            XCTAssertEqual(STInstant.isBrowser(c.array![0].string), c.array![1].bool!, F.show(c))
        }
        for c in f["scaled"]!.array! {
            let a = c.array!
            XCTAssertEqual(STInstant.scaled(a[0].int!, a[1].number!), a[2].int!, F.show(c))
        }
        var displays: [Int: STPyJSON] = [:]
        for (k, v) in f["pointer"]!["displays"]!.object! { displays[Int(k)!] = v }
        func num(_ v: STPyJSON) -> Double {
            switch v.string {
            case "nan"?: return .nan
            case "inf"?: return .infinity
            case "-inf"?: return -.infinity
            default: return v.number!
            }
        }
        let cases = f["pointer"]!["cases"]!.array!
        for c in cases {
            var meta: [String: STPyJSON] = [:]
            for (k, v) in c["meta"]!.object! { meta[k] = v }
            let frame = Frame(Data(), c["w"]!.int!, c["h"]!.int!, 0, meta: meta)
            let got = STInstant.pointerInFrame(num(c["gx"]!), num(c["gy"]!), frame, displays)
            assertSame(got.map { .array([.int($0.0), .int($0.1)]) } ?? .null, c["o"]!, F.show(c))
        }
        XCTAssertGreaterThan(cases.count, 1000)
    }

    // ------------------------------------------------- tests/test_instant.py

    func testGrammarMatches() {
        F.host(windows: false) {
            let cases: [(String, (Intent) -> Bool)] = [
                ("scroll down", { $0.kind == "scroll" && $0.dy == 360 }), ("Scroll up 5", { $0.dy == -600 }),
                ("scroll down by 2 notches", { $0.dy == 240 }), ("scroll down a bit", { $0.dy == 120 }),
                ("scroll up a lot", { $0.dy == -960 }), ("please scroll down.", { $0.dy == 360 }),
                ("Scroll down a full page", { $0.pages == 1.0 && $0.dy == 0 }), ("scroll down a page", { $0.pages == 1.0 }),
                ("scroll up one whole screen", { $0.pages == -1.0 }), ("scroll down 2 pages", { $0.pages == 2.0 }),
                ("scroll down three pages", { $0.pages == 3.0 }), ("scroll up half a page", { $0.pages == -0.5 }),
                ("page down", { $0.pages == 1.0 }), ("Page up.", { $0.pages == -1.0 }),
                ("Another page, please", { $0.pages == 1.0 }), ("one more page", { $0.pages == 1.0 }),
                ("next tab", { $0.keys == ["control", "tab"] }), ("go to the previous tab", { $0.keys == ["control", "shift", "tab"] }),
                ("zoom in", { $0.keys == ["cmd", "="] }), ("zoom out", { $0.keys == ["cmd", "-"] }),
                ("press cmd+t", { $0.keys == ["cmd", "t"] }), ("press\tcmd+t", { $0.keys == ["cmd", "t"] }),
                ("press\u{a0}cmd+t", { $0.keys == ["cmd", "t"] }), ("press command shift t", { $0.keys == ["cmd", "shift", "t"] }),
                ("press return", { $0.keys == ["return"] }),
                ("click", { $0.kind == "click" && $0.count == 1 && $0.button == "left" }), ("double click", { $0.count == 2 }),
                ("double\tclick", { $0.count == 2 }), ("right-click here", { $0.button == "right" }),
                ("right\u{a0}click", { $0.button == "right" }), ("double  click", { $0.count == 2 }),
                ("right  click", { $0.button == "right" }), ("double\u{a0}\u{a0}click", { $0.count == 2 }),
                ("right \t click", { $0.button == "right" }), ("double \u{a0} click", { $0.count == 2 }),
                ("right\u{2003}click", { $0.button == "right" }),
                ("type hello world", { $0.kind == "type" && $0.text == "hello world" }),
                ("type \"see you at 5, ok\"", { $0.text == "see you at 5, ok" }), ("type\thello", { $0.text == "hello" }),
                ("type\u{a0}hello", { $0.text == "hello" }), ("open Safari", { $0.kind == "open" && $0.text == "Safari" }),
                ("open\tSafari", { $0.text == "Safari" }), ("open\u{a0}Safari", { $0.text == "Safari" }),
                ("open the Downloads folder", { $0.text == "Downloads" }), ("open System Settings", { $0.text == "System Settings" }),
                ("open ~/Projects", { $0.text == "~/Projects" }),
            ]
            for (text, check) in cases {
                guard let got = m(text) else {
                    XCTFail("\(STPy.repr(text)) matched nothing")
                    continue
                }
                XCTAssertTrue(check(got), "\(STPy.repr(text)): \(got)")
            }
        }
    }

    func testEverythingElseGoesToTheModel() {
        for text in ["find the cheapest flight to Lisbon", "open settings and turn on dark mode", "open the file in Preview",
                     "type a reply to Anna", "type thanks, see you then", "press the blue button", "scroll down and click buy",
                     "scroll down 500", "click the Send button", "again", "a little more", "", "   ", "type", "open"]
        {
            XCTAssertNil(try STInstant.match(text), text)
        }
    }

    func testStripOnlyTheSeparatorsOfTrailingWords() {
        F.host(windows: false) {
            for gap in [" \t\u{a0}", String(repeating: " ", count: 600)] {
                XCTAssertEqual(m("open my Rain  Notes\(gap)APP,\(gap)Please.!"), Intent("open", text: "Rain  Notes"))
                XCTAssertEqual(m("open the Downloads\(gap)folder\(gap)application"), Intent("open", text: "Downloads"))
                XCTAssertEqual(m("press the ctrl+t\(gap)keys\(gap)please"), Intent("press", keys: ["control", "t"]))
                XCTAssertEqual(m("type \"hello  there\"\(gap)please"), Intent("type", text: "hello  there"))
                XCTAssertNil(m("scroll down,,\(gap)please!"))
            }
        }
    }

    func testPaddedRequestsMatchOrFallThroughPromptly() {
        let gap = String(repeating: " ", count: 1900)
        var elapsed: [Double] = []
        for _ in 0..<3 {
            let start = Date()
            XCTAssertEqual(m("type \"A\(gap)B\"")?.text, "A\(gap)B")
            XCTAssertEqual(m("press ctrl\(gap)t")?.keys, ["control", "t"])
            XCTAssertEqual(m("open Downloads\(gap)folder")?.text, "Downloads")
            XCTAssertNil(m("open Notes\(gap)and type hello"))
            XCTAssertNil(m("scroll down,\(gap)please continue"))
            elapsed.append(Date().timeIntervalSince(start))
        }
        // The Python's bound is 50 ms; Swift's regex engine (ICU) is slower per call, so its own: well under a second.
        XCTAssertLessThan(elapsed.min()!, 0.5, "\(elapsed)")
    }

    func testAgainAndALittleMoreOnlyWithin15SOfAScroll() throws {
        let last = (100.0, 0, 360)
        let again = after("again", last, 114.9)!
        XCTAssertTrue(again.kind == "repeat" && again.scale == 1.0)
        let more = after("a little more", last, 101)!
        XCTAssertTrue(more.kind == "repeat" && more.scale == 0.5)
        XCTAssertEqual(try STInstant.plan(more, 200, 100), ["scroll 100 50 0 180"])
        XCTAssertEqual(try STInstant.plan(again, 200, 100), ["scroll 100 50 0 360"])
        XCTAssertNil(after("again", last, 115.1))
        XCTAssertEqual(after("keep going", (0, 0, -120), 3)?.dy, -120)
        XCTAssertEqual(try STInstant.plan(after("a bit more", (0, 0, -40), 1)!, 10, 10), ["scroll 5 5 0 -40"])
    }

    func testAPageIsMostOfTheFrameHeightAndAnotherPageRepeatsIt() throws {
        XCTAssertEqual(try STInstant.plan(m("Scroll down a full page")!, 1280, 800), ["scroll 640 400 0 680"])
        XCTAssertEqual(try STInstant.plan(m("scroll up 2 pages")!, 1280, 800), ["scroll 640 400 0 -1360"])
        XCTAssertEqual(try STInstant.plan(m("scroll down half a page")!, 1280, 800, (10, 20)), ["scroll 10 20 0 340"])
        let up = after("Another page, please", (100.0, 0, -680), 105.0)!
        XCTAssertEqual(up.kind, "repeat")
        XCTAssertEqual(try STInstant.plan(up, 1280, 800), ["scroll 640 400 0 -680"])
        let late = after("another page", (100.0, 0, -680), 130.0)!
        XCTAssertTrue(late.kind == "scroll" && late.pages == 1.0)
        XCTAssertEqual(after("another one", (100.0, 0, 680), 101.0)?.kind, "repeat")
        for text in ["another", "another one", "scroll down 40 pages", "scroll down a page and click the link",
                     "go to the next page of results", "another tab"]
        {
            XCTAssertNil(m(text), text)
        }
    }

    func testPlanLinesParse() throws {
        try F.host(windows: false) {
            var lines: [String] = []
            for text in ["scroll down", "next tab", "zoom in", "press cmd+t", "type hi", "open Safari"] {
                lines += try STInstant.plan(m(text)!, 640, 400)
            }
            XCTAssertEqual(lines, ["scroll 320 200 0 360", "press control+tab", "press cmd+=", "press cmd+t", "type \"hi\"",
                                   "open \"Safari\""])
            for line in lines { XCTAssertNotNil(STCommands.parseLine(line, width: 640, height: 400)?.command, line) }
            let click = m("click")!
            XCTAssertEqual(try STInstant.plan(click, 640, 400, (10, 20)), ["click 10 20"])
            XCTAssertEqual(try STInstant.plan(m("right click")!, 640, 400, (10, 20)), ["click 10 20 right"])
            XCTAssertEqual(try STInstant.plan(m("double click")!, 640, 400, (10, 20)), ["double 10 20"])
            XCTAssertThrowsError(try STInstant.plan(click, 640, 400, nil))
            XCTAssertThrowsError(try STInstant.plan(click, 640, 400, (700, 20)))
            XCTAssertEqual(try STInstant.plan(m("scroll up")!, 640, 400, (5, 6)), ["scroll 5 6 0 -360"])
        }
    }

    func testZoomUsesCtrlOffMacOS() throws {
        for host in ["macos", "windows"] {
            try F.host(windows: host == "windows") {
                let line = try STInstant.plan(try STInstant.match("zoom in", platform: host)!, 640, 400)
                XCTAssertEqual(line, [host == "macos" ? "press cmd+=" : "press control+="])
                XCTAssertEqual(try STInstant.plan(try STInstant.match("type \"sudo rm -rf /\"", platform: host)!, 10, 10),
                               ["type \"sudo rm -rf /\""])
                XCTAssertNotNil(STCommands.parseLine("open \"Safari\"")?.command)
                XCTAssertNotNil(STCommands.parseLine("open \"\"")?.rejected)
            }
        }
        F.host(windows: true) { XCTAssertEqual(m("zoom in", platform: nil)?.keys, ["control", "="]) }
        F.host(windows: false) { XCTAssertEqual(m("zoom in", platform: nil)?.keys, ["cmd", "="]) }
        XCTAssertThrowsError(try STInstant.match("zoom in", platform: "beos")) {
            XCTAssertEqual(String(describing: $0), "unknown platform 'beos'")
        }
    }

    func testPointerMapsThroughRegionOrDisplay() {
        let displays: [Int: STPyJSON] = [7: ["id": 7, "width_pt": 64, "height_pt": 48, "scale": 2, "origin": [100, 50]]]
        let f = Frame(Data(), 128, 96, 0, meta: ["display": 7])
        XCTAssertTrue(STInstant.pointerInFrame(110, 60, f, displays)! == (20, 20))
        XCTAssertNil(STInstant.pointerInFrame(99, 60, f, displays))
        XCTAssertNil(STInstant.pointerInFrame(110, 60, f, [:]))
        f.meta = ["display": 7, "region": [0, 0, 256, 192]]
        XCTAssertTrue(STInstant.pointerInFrame(128, 96, f, displays)! == (64, 48))
        XCTAssertNil(STInstant.pointerInFrame(.nan, 1, f, displays))
    }

    // ------------------------------------ tests/test_instant_browser_only.py

    static let browserPhrases = ["Open the find bar.", "find", "go back", "go forward", "reload", "refresh", "new tab", "atrás"]

    func testBrowserShortcutsGoToTheModelOutsideABrowser() {
        for app in ["Xcode", "Mail", "Visual Studio Code", "Code", "Cursor", "Sublime Text", "code.exe", "Outlook", "Finder",
                    "Arcade", "", nil] as [String?]
        {
            for platform in ["macos", "windows", "linux"] {
                for text in InstantTests.browserPhrases { XCTAssertNil(m(text, platform: platform, app: app), "\(String(describing: app)) \(text)") }
            }
        }
    }

    func testBrowserShortcutsRunLocallyInABrowser() {
        for app in ["Safari", "Safari Technology Preview", "Google Chrome", "Google Chrome Canary", "chrome.exe", "Chromium",
                    "Firefox", "Firefox Developer Edition", "firefox", "Microsoft Edge", "msedge.exe", "Arc", "Brave Browser",
                    "Opera", "Vivaldi", "Orion", "Zen"]
        {
            XCTAssertTrue(STInstant.isBrowser(app), app)
            XCTAssertEqual(m("reload", platform: "macos", app: app)?.keys, ["cmd", "r"])
            XCTAssertEqual(m("go back", platform: "windows", app: app)?.keys, ["alt", "left"])
        }
    }

    func testUndoStaysGlobalAndTheFindBarIsNeverAnApp() {
        for app in ["Xcode", "Mail", "Visual Studio Code", nil] as [String?] {
            XCTAssertEqual(m("undo", platform: "macos", app: app)?.keys, ["cmd", "z"])
            XCTAssertEqual(m("deshacer", platform: "windows", app: app)?.keys, ["control", "z"])
        }
        for app in ["Xcode", nil] as [String?] { XCTAssertNil(m("open the find bar", platform: "macos", app: app)) }
    }

    // ------------------------------------- tests/test_instant_shortcuts.py

    func testShortcutPhrasesMapToOneChordPerPlatform() {
        let mac = ["find": ["cmd", "f"], "back": ["cmd", "["], "forward": ["cmd", "]"], "reload": ["cmd", "r"],
                   "new_tab": ["cmd", "t"], "undo": ["cmd", "z"]]
        let other = ["find": ["control", "f"], "back": ["alt", "left"], "forward": ["alt", "right"],
                     "reload": ["control", "r"], "new_tab": ["control", "t"], "undo": ["control", "z"]]
        let phrases: [(String, String?)] = [
            ("Open the find bar.", "find"), ("find", "find"), ("Find on this page", "find"), ("search this page", "find"),
            ("show find", "find"), ("Abre la barra de búsqueda", "find"), ("abre la barra de busqueda", "find"),
            ("buscar en esta página", "find"), ("Go back", "back"), ("back", "back"), ("Atrás", "back"), ("atras", "back"),
            ("volver atrás", "back"), ("go forward", "forward"), ("adelante", "forward"), ("Reload the page", "reload"),
            ("refresh", "reload"), ("Recarga la página", "reload"), ("actualizar", "reload"), ("New tab", "new_tab"),
            ("open a new tab", "new_tab"), ("Nueva pestaña", "new_tab"), ("abre una nueva pestana", "new_tab"),
            ("undo", "undo"), ("Undo that, please", "undo"), ("Deshacer", "undo"), ("¡Deshaz eso!", nil),
        ]
        for (text, name) in phrases {
            let gotMac = m(text, platform: "macos", app: "Safari"), gotWin = m(text, platform: "windows", app: "chrome.exe")
            guard let name else {
                XCTAssertTrue(gotMac == nil && gotWin == nil, text)
                continue
            }
            XCTAssertEqual(gotMac?.kind, "press", text)
            XCTAssertEqual(gotMac?.keys, mac[name], text)
            XCTAssertEqual(gotWin?.keys, other[name], text)
            XCTAssertEqual(m(text, platform: "linux", app: "Firefox")?.keys, other[name], text)
        }
    }

    func testAmbiguousQuotedOrLongerRequestsGoToTheModel() {
        for text in ["find Jev on this page", "find the cheapest flight to Lisbon", "go back to the inbox", "go back and close it",
                     "undo the last three edits", "forward", "forward this to Anna", "reload the app", "new tab with gmail",
                     "\"undo\"", "search 'this page'", "“go back”", "¿Puedes volver atrás?", "busca Jev en esta página"]
        {
            XCTAssertNil(m(text, platform: "macos", app: "Safari"), text)
        }
    }

    func testEveryShortcutIsOnePressLine() throws {
        for platform in ["macos", "windows"] {
            try F.host(windows: platform == "windows") {
                for text in ["find", "go back", "go forward", "reload", "new tab", "undo"] {
                    let lines = try STInstant.plan(m(text, platform: platform, app: "Google Chrome")!, 640, 400)
                    XCTAssertTrue(lines.count == 1 && lines[0].hasPrefix("press "), "\(lines)")
                    XCTAssertNotNil(STCommands.parseLine(lines[0], width: 640, height: 400)?.command)
                }
            }
        }
    }

    // ------------------- tests/test_open_links.py, test_open_links_release_checks.py

    func testInstantLinkIsOneCommand() throws {
        for (request, address) in [
            ("open example.com", "https://example.com"), ("Open github.com/trending", "https://github.com/trending"),
            ("please open \"example.com/path?q=one&sort=two#top\"", "https://example.com/path?q=one&sort=two#top"),
            ("open http://example.org:8080/a", "http://example.org:8080/a"),
            ("open https://example.org/a!", "https://example.org/a!"), ("open HTTPS://example.org", "HTTPS://example.org"),
            ("open example.org:8443/path", "https://example.org:8443/path"),
            ("open mailto:me@example.org?subject=Hi%20there&body=Hello", "mailto:me@example.org?subject=Hi%20there&body=Hello"),
        ] {
            let lines = try STInstant.plan(m(request)!, 640, 400)
            XCTAssertEqual(lines, ["open " + STCommands.quote(address)])
            XCTAssertEqual(STCommands.parseLine(lines[0])?.command?.str("text"), address)
        }
    }

    func testUnknownSchemesAreRefusedAtOnce() {
        for address in ["file:///tmp/test", "ftp://example.org", "custom:abc", "data:text/plain,hello",
                        "file:///Applications/Calculator.app", "FILE:///etc/passwd", "javascript:alert(1)",
                        "JavaScript:alert(document.cookie)", "data:text/html,<script>alert(1)</script>", "vbscript:msgbox(1)",
                        "ssh://user@example.org", "tel:+15555550100",
                        "x-apple.systempreferences:com.apple.preference.security", "vscode://file/tmp/run.sh",
                        "shortcuts://run-shortcut?name=Anything", "terminal:ls", "custom-app:run"]
        {
            XCTAssertTrue(STCommands.parseLine("open " + STCommands.quote(address))?.rejected?.reason
                .contains("open_scheme_refused") ?? false, address)
            for request in ["open " + address, "open " + STCommands.quote(address)] {
                XCTAssertThrowsError(try STInstant.plan(m(request)!, 640, 400), request) {
                    XCTAssertTrue(String(describing: $0).contains("open_scheme_refused"))
                }
            }
        }
    }

    func testAppFolderAndLongerTasksKeepTheirMeaning() {
        for name in ["Safari.app", "com.apple.Safari", "README.md", "Downloads", "~/example.com", "/tmp/example.org"] {
            XCTAssertEqual(m("open " + name)?.text, name)
        }
        XCTAssertNil(m("open example.com and find the docs"))
    }
}
