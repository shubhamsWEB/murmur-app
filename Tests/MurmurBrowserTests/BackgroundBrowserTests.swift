import XCTest
@testable import MurmurBrowser

/// Murmur's browser against a real Chromium and pages served from this machine: opening, reading, clicking, typing,
/// tabs, dialogs, downloads, and a sign-in that's still there after the browser has been closed and started again.
final class BackgroundBrowserTests: XCTestCase {
    static var server: Process?
    static var port = 0
    static var site: URL!

    override class func setUp() {
        super.setUp()
        site = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-site-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
        let pages: [String: String] = [
            "index.html": """
                <html><head><title>Home page</title></head><body><h1>Welcome</h1>
                <a id="next" href="/second.html">Go to the second page</a>
                <a id="tab" href="/second.html" target="_blank">Open in a new tab</a>
                <form action="/second.html"><input id="q" name="q" placeholder="Search"><button id="go">Search</button></form>
                <button id="ask" onclick="document.title = confirm('Sure?') ? 'yes' : 'no'">Ask</button>
                <button id="tell" onclick="alert('Saved'); document.title = 'told'">Tell</button>
                <a id="file" href="/report.txt" download="report.txt">Download the report</a>
                <div id="where" onclick="this.textContent = 'clicked'" style="position:fixed;left:400px;top:300px;width:100px;height:40px">here</div>
                </body></html>
                """,
            "second.html": "<html><head><title>Second page</title></head><body><p id='p'>Second</p><script>document.getElementById('p').textContent += ' ' + location.search</script></body></html>",
            "report.txt": "the report",
            "slow.html": "<html><head><title>Slow</title></head><body><script>setTimeout(() => { document.body.innerHTML = '<p id=late>arrived</p>' }, 300)</script></body></html>",
        ]
        for (name, body) in pages { try? body.write(to: site.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        guard let python = ["/usr/bin/python3", "/usr/local/bin/python3", "/opt/homebrew/bin/python3"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }
        port = 20_000 + Int.random(in: 0..<20_000)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-m", "http.server", "\(port)", "--bind", "127.0.0.1", "--directory", site.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        server = process
        Thread.sleep(forTimeInterval: 0.8)
    }

    override class func tearDown() {
        server?.terminate()
        try? FileManager.default.removeItem(at: site)
        super.tearDown()
    }

    private var home: String { "http://127.0.0.1:\(Self.port)/index.html" }

    private func start(profile: URL? = nil, downloads: URL? = nil) async throws -> (BrowserWorkspace, URL) {
        guard let chromium = BrowserPipeTests.chromium, Self.server?.isRunning == true else { throw XCTSkip("no Chromium or no Python here") }
        let folder = profile ?? FileManager.default.temporaryDirectory.appendingPathComponent("murmur-profile-\(UUID().uuidString)")
        var extra: [String] = []
        #if os(Linux)
        extra = ["--no-sandbox", "--disable-gpu"]
        #endif
        let browser = try await BackgroundBrowser.start(BrowserLaunch(executable: chromium, profile: folder, downloads: downloads, extra: extra))
        return (browser.workspace("test", downloads: downloads), folder)
    }

    func testNothingOnThisMachineIsFetchedWhenThatIsOff() async throws {
        guard let chromium = BrowserPipeTests.chromium, Self.server?.isRunning == true else { throw XCTSkip("no Chromium or no Python here") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-profile-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        var extra: [String] = []
        #if os(Linux)
        extra = ["--no-sandbox", "--disable-gpu"]
        #endif
        let browser = try await BackgroundBrowser.start(BrowserLaunch(executable: chromium, profile: folder, extra: extra, blocksLocal: true))
        let space = browser.workspace("test")
        // By its usual name, by another spelling of it, and by a page that sends the browser there.
        for address in [home, home.replacingOccurrences(of: "127.0.0.1", with: "0x7f.1"), home.replacingOccurrences(of: "127.0.0.1", with: "localhost"),
                        "data:text/html,<meta http-equiv=refresh content='0;url=\(home)'><title>Hop</title>"] {
            _ = try? await space.open(address)
            try? await Task.sleep(nanoseconds: 400_000_000)
            let page = try await space.page()
            XCTAssertNotEqual(page.title, "Home page", address)
            let text = (try? await space.evaluate("document.body ? document.body.innerText : ''")) ?? ""
            XCTAssertFalse(text.contains("Welcome"), address)
        }
        await browser.close()
    }

    func testOpensAPageAndReadsIt() async throws {
        let (browser, profile) = try await start()
        defer { try? FileManager.default.removeItem(at: profile) }
        let page = try await browser.open(home)
        XCTAssertEqual(page.title, "Home page")
        let got1 = try await browser.evaluate("document.querySelector('h1').textContent")
        XCTAssertEqual(got1, "Welcome")
        let got2 = try await browser.evaluate("1 + 2")
        XCTAssertEqual(got2, "3")
        let got3 = try await browser.evaluate("JSON.stringify({a: 1})")
        XCTAssertEqual(got3, "{\"a\":1}")
        let got4 = try await browser.evaluate("new Promise(r => setTimeout(() => r('later'), 50))")
        XCTAssertEqual(got4, "later")
        // A page that fills itself in after loading has by the time it's settled.
        try await browser.open("http://127.0.0.1:\(Self.port)/slow.html")
        let got5 = try await browser.evaluate("document.getElementById('late')?.textContent || ''")
        XCTAssertEqual(got5, "arrived")
        await browser.browser.close()
        XCTAssertFalse(browser.browser.isRunning)
    }

    func testAPageThatIsntThereAndAScriptThatFails() async throws {
        let (browser, profile) = try await start()
        defer { try? FileManager.default.removeItem(at: profile) }
        do {
            try await browser.open("http://127.0.0.1:1/")
            XCTFail("nothing listens there")
        } catch let failure as BrowserFailure {
            guard case .refused(let why) = failure else { return XCTFail("\(failure)") }
            XCTAssertTrue(why.contains("didn't open"), why)
        }
        try await browser.open(home)
        do {
            _ = try await browser.evaluate("nothingByThisName.at.all")
            XCTFail("that script can't work")
        } catch let failure as BrowserFailure {
            guard case .refused(let why) = failure else { return XCTFail("\(failure)") }
            XCTAssertTrue(why.contains("nothingByThisName"), why)
        }
        await browser.browser.close()
    }

    func testAClickThatGoesSomewhereAndBack() async throws {
        let (browser, profile) = try await start()
        defer { try? FileManager.default.removeItem(at: profile) }
        try await browser.open(home)
        var mark = browser.mark()
        _ = try await browser.evaluate("document.getElementById('next').click(); 'ok'")
        let went = await browser.settle(since: mark)
        XCTAssertTrue(went)
        let got6 = try await browser.page().title
        XCTAssertEqual(got6, "Second page")
        let got7 = try await browser.back()
        XCTAssertTrue(got7)
        let got8 = try await browser.page().title
        XCTAssertEqual(got8, "Home page")
        // A click that goes nowhere doesn't wait for a page that isn't coming.
        let began = Date()
        mark = browser.mark()
        try await browser.click(x: 450, y: 320)
        let nowhere = await browser.settle(since: mark)
        XCTAssertFalse(nowhere)
        XCTAssertLessThan(Date().timeIntervalSince(began), 3)
        let got9 = try await browser.evaluate("document.getElementById('where').textContent")
        XCTAssertEqual(got9, "clicked")
        await browser.browser.close()
    }

    func testTypingAndEnterSubmitAForm() async throws {
        let (browser, profile) = try await start()
        defer { try? FileManager.default.removeItem(at: profile) }
        try await browser.open(home)
        _ = try await browser.evaluate("document.getElementById('q').focus(); 'ok'")
        try await browser.type("flights to Raipur")
        let got10 = try await browser.evaluate("document.getElementById('q').value")
        XCTAssertEqual(got10, "flights to Raipur")
        let mark = browser.mark()
        let got11 = try await browser.press("enter")
        XCTAssertTrue(got11)
        let got12 = await browser.settle(since: mark)
        XCTAssertTrue(got12)
        let page = try await browser.page()
        XCTAssertEqual(page.title, "Second page")
        XCTAssertTrue(page.url.contains("q=flights"), page.url)
        let got13 = try await browser.press("no such key")
        XCTAssertFalse(got13)
        await browser.browser.close()
    }

    func testTabs() async throws {
        let (browser, profile) = try await start()
        defer { try? FileManager.default.removeItem(at: profile) }
        try await browser.open(home)
        XCTAssertEqual(browser.tabs.count, 1)
        // A link that opens a new tab: the task is in it afterwards.
        let mark = browser.mark()
        _ = try await browser.evaluate("document.getElementById('tab').click(); 'ok'")
        let got14 = await browser.settle(since: mark)
        XCTAssertTrue(got14)
        XCTAssertEqual(browser.tabs.count, 2)
        let got15 = try await browser.page().title
        XCTAssertEqual(got15, "Second page")
        let first = try await browser.switchTab(1)
        XCTAssertTrue(first.url.hasSuffix("index.html"), first.url)
        let got16 = try await browser.page().title
        XCTAssertEqual(got16, "Home page")
        try await browser.closeTab(2)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(browser.tabs.count, 1)
        do {
            try await browser.switchTab(5)
            XCTFail("there's no fifth tab")
        } catch {}
        try await browser.open(home, newTab: true)
        XCTAssertEqual(browser.tabs.count, 2)
        await browser.browser.close()
    }

    func testTwoTasksKeepTheirOwnTabs() async throws {
        let (one, profile) = try await start()
        defer { try? FileManager.default.removeItem(at: profile) }
        let two = one.browser.workspace("another task")
        // A browser with no window has no tab of its own: every tab is a task's.
        let own = one.browser.allTabs.count
        XCTAssertEqual(own, 0)
        try await one.open(home)
        try await two.open("http://127.0.0.1:\(Self.port)/second.html")
        XCTAssertEqual(one.tabs.count, 1)
        XCTAssertEqual(two.tabs.count, 1)
        let first = try await one.page().title
        let second = try await two.page().title
        XCTAssertEqual(first, "Home page")
        XCTAssertEqual(second, "Second page")
        // A tab one task's page opens is that task's, not the other's.
        let mark = one.mark()
        _ = try await one.evaluate("document.getElementById('tab').click(); 'ok'")
        let went = await one.settle(since: mark)
        XCTAssertTrue(went)
        XCTAssertEqual(one.tabs.count, 2)
        XCTAssertEqual(two.tabs.count, 1)
        XCTAssertEqual(one.browser.allTabs.count, own + 3)
        // Both tasks' pages answer a real click, though only one tab can be the one in front.
        _ = try await one.switchTab(1)
        try await one.click(x: 450, y: 320)
        let first1 = try await one.evaluate("document.getElementById('where').textContent")
        XCTAssertEqual(first1, "clicked")
        try await two.open(home)
        try await two.click(x: 450, y: 320)
        let second1 = try await two.evaluate("document.getElementById('where').textContent + ' ' + innerWidth + 'x' + innerHeight + ' ' + document.visibilityState")
        XCTAssertEqual(second1, "clicked 1280x900 visible")
        await two.close()
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(one.browser.allTabs.count, own + 2)
        XCTAssertEqual(one.tabs.count, 2)
        await one.browser.close()
    }

    func testDialogsDontHoldThePage() async throws {
        let (browser, profile) = try await start()
        defer { try? FileManager.default.removeItem(at: profile) }
        try await browser.open(home)
        _ = try await browser.evaluate("document.getElementById('tell').click(); 'ok'")
        let got17 = try await browser.evaluate("document.title")
        XCTAssertEqual(got17, "told")
        _ = try await browser.evaluate("document.getElementById('ask').click(); 'ok'")
        let got18 = try await browser.evaluate("document.title")
        XCTAssertEqual(got18, "no")
        let dialogs = browser.takeDialogs()
        XCTAssertEqual(dialogs, [PageDialog(kind: "alert", message: "Saved", accepted: true),
                                 PageDialog(kind: "confirm", message: "Sure?", accepted: false)])
        XCTAssertTrue(browser.takeDialogs().isEmpty)
        await browser.browser.close()
    }

    func testADownloadLandsUnderItsOwnName() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-downloads-\(UUID().uuidString)")
        let (browser, profile) = try await start(downloads: folder)
        defer {
            try? FileManager.default.removeItem(at: profile)
            try? FileManager.default.removeItem(at: folder)
        }
        try await browser.open(home)
        for _ in 0..<2 {
            _ = try await browser.evaluate("document.getElementById('file').click(); 'ok'")
            try? await Task.sleep(nanoseconds: 1_200_000_000)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        XCTAssertEqual(names, ["report 2.txt", "report.txt"])
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("report.txt"), encoding: .utf8), "the report")
        XCTAssertEqual(browser.downloads.filter(\.finished).count, 2)
        await browser.browser.close()
        XCTAssertEqual(BackgroundBrowser.safeName("../../etc/passwd"), "passwd")
        XCTAssertEqual(BackgroundBrowser.safeName("..\\..\\x.exe"), "x.exe")
        XCTAssertEqual(BackgroundBrowser.safeName("..."), "download")
    }

    func testASignInOutlivesTheBrowser() async throws {
        let (browser, profile) = try await start()
        defer { try? FileManager.default.removeItem(at: profile) }
        try await browser.open(home)
        _ = try await browser.evaluate("document.cookie = 'session=abc123; max-age=86400; path=/'; document.cookie = 'tonight=only; path=/'; localStorage.setItem('who', 'me'); 'ok'")
        let got19 = await browser.browser.sitesWithCookies()
        XCTAssertEqual(got19, ["127.0.0.1"])
        await browser.browser.close()
        // The same profile, started again: still signed in.
        let (again, _) = try await start(profile: profile)
        try await again.open(home)
        // A cookie given "for this session" is kept too: Murmur's browser closes between tasks, and many sign-ins are those.
        let kept = try await again.evaluate("document.cookie")
        XCTAssertTrue(kept.contains("tonight=only"), kept)
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(again.browser.allTabs.count, 1, "the tabs of last time don't come back")
        let got20 = try await again.evaluate("document.cookie").contains("session=abc123")
        XCTAssertTrue(got20)
        let got21 = try await again.evaluate("localStorage.getItem('who')")
        XCTAssertEqual(got21, "me")
        // Forgotten with none of its pages open: what the site stored goes all the same.
        try await again.open("about:blank")
        await again.browser.forget(site: "127.0.0.1", origins: ["http://127.0.0.1:\(Self.port)"])   // a port that isn't the usual one
        try await again.open(home)
        let got22 = try await again.evaluate("document.cookie").contains("session=abc123")
        XCTAssertFalse(got22)
        let got23 = try await again.evaluate("String(localStorage.getItem('who'))")
        XCTAssertEqual(got23, "null")
        await again.browser.close()
    }

    func testAScreenshot() async throws {
        let (browser, profile) = try await start()
        defer { try? FileManager.default.removeItem(at: profile) }
        try await browser.open(home)
        let picture = try await browser.screenshot()
        XCTAssertGreaterThan(picture.count, 2000)
        XCTAssertEqual([UInt8](picture.prefix(2)), [0xFF, 0xD8])  // a JPEG
        await browser.browser.close()
    }

    func testSites() {
        XCTAssertEqual(BackgroundBrowser.site(of: ".accounts.google.com"), "google.com")
        XCTAssertEqual(BackgroundBrowser.site(of: "www.bbc.co.uk"), "bbc.co.uk")
        XCTAssertEqual(BackgroundBrowser.site(of: "linkedin.com"), "linkedin.com")
        XCTAssertEqual(BackgroundBrowser.site(of: "irctc.co.in"), "irctc.co.in")
        XCTAssertEqual(BackgroundBrowser.site(of: "127.0.0.1"), "127.0.0.1")
    }
}
