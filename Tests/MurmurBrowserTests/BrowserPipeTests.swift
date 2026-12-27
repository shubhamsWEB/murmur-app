import XCTest
@testable import MurmurBrowser

/// The pipe and the protocol against a real Chromium, when one is here (the tests are skipped when it isn't).
final class BrowserPipeTests: XCTestCase {
    static let chromium: String? = {
        // Murmur's own browser when it's installed on this Mac, else Google Chrome; always with a throwaway profile.
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let own = support.flatMap { BrowserInstaller(settings: .init(home: $0.appendingPathComponent("Murmur/Browser"))).installed()?.executable }
        let candidates = [ProcessInfo.processInfo.environment["MURMUR_TEST_CHROMIUM"], own,
                          "/opt/pw-browsers/chromium-1243/chrome-linux64/chrome",
                          "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"].compactMap { $0 }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    func testTheBrowserAnswersOverThePipe() async throws {
        guard let chromium = Self.chromium else { throw XCTSkip("no Chromium here") }
        let profile = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-pipe-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: profile) }
        let pipe = try BrowserPipe(executable: chromium, arguments: [
            "--remote-debugging-pipe", "--user-data-dir=\(profile)", "--headless=new", "--no-sandbox", "--disable-gpu",
            "--no-first-run", "about:blank",
        ])
        let browser = BrowserConnection(pipe: pipe)
        let version = try await browser.send("Browser.getVersion")
        XCTAssertTrue((version.string("product") ?? "").contains("Chrome"), "\(version.fields)")
        do {
            _ = try await browser.send("No.suchMethod")
            XCTFail("an unknown method should be refused")
        } catch let failure as BrowserFailure {
            guard case .refused = failure else { return XCTFail("\(failure)") }
        }
        await browser.close()
        XCTAssertFalse(browser.isAlive)
        do {
            _ = try await browser.send("Browser.getVersion")
            XCTFail("a closed browser can't answer")
        } catch let failure as BrowserFailure {
            XCTAssertEqual(failure, .gone)
        }
    }

    func testABrowserThatIsntThere() {
        XCTAssertThrowsError(try BrowserPipe(executable: "/nonexistent/chromium", arguments: []))
    }
}
