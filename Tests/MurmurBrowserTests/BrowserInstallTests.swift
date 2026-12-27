import XCTest
@testable import MurmurBrowser

final class BrowserInstallTests: XCTestCase {
    func testVersions() {
        XCTAssertTrue(BrowserInstaller.newer("159.0.8154.112", than: "159.0.8154.99"))
        XCTAssertTrue(BrowserInstaller.newer("160.0.1.0", than: "159.9.9999.999"))
        XCTAssertFalse(BrowserInstaller.newer("159.0.8154.112", than: "159.0.8154.112"))
        XCTAssertFalse(BrowserInstaller.newer("9.0", than: "10.0"))
    }

    /// A made-up build served from this machine: a zip with a "chrome" that's a script.
    private func site(version: String, good: Bool = true, platform: String = "linux64") throws -> (TestSite, URL) {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-build-\(UUID().uuidString)")
        let inner = work.appendingPathComponent("chrome-\(platform)")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let program = inner.appendingPathComponent(good ? "chrome" : "something-else")
        try "#!/bin/sh\necho \(version)\n".write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        let zip = work.appendingPathComponent("build.zip")
        let made = Process()
        made.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        made.arguments = ["-q", "-r", zip.path, "chrome-\(platform)"]
        made.currentDirectoryURL = work
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/zip"), (try? made.run()) != nil else { throw XCTSkip("no zip here") }
        made.waitUntilExit()
        guard let site = TestSite(pages: [:]) else { throw XCTSkip("no Python here") }
        try FileManager.default.copyItem(at: zip, to: site.folder.appendingPathComponent("build.zip"))
        let list = #"{"channels":{"Stable":{"version":"\#(version)","downloads":{"chrome":[{"platform":"\#(platform)","url":"\#(site.base)/build.zip"}]}}}}"#
        try list.write(to: site.folder.appendingPathComponent("list.json"), atomically: true, encoding: .utf8)
        return (site, work)
    }

    func testInstallsOnceAndThenOnlyANewerOne() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-browser-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let (first, work1) = try site(version: "150.0.1.5")
        defer { first.stop(); try? FileManager.default.removeItem(at: work1) }
        var settings = BrowserInstaller.Settings(home: home, list: URL(string: first.base + "/list.json")!, platform: "linux64", checkEvery: 0, downloadHost: nil)
        var installer = BrowserInstaller(settings: settings)
        XCTAssertNil(installer.installed())
        let path = try await installer.executable()
        XCTAssertTrue(path.hasSuffix("versions/150.0.1.5/chrome-linux64/chrome"), path)
        XCTAssertEqual(installer.installed()?.version, "150.0.1.5")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("downloads").path))
        // Asked again: the same one, nothing downloaded (the server is gone).
        first.stop()
        let again = try await installer.executable()
        XCTAssertEqual(again, path)
        await installer.refresh()   // can't reach the list: keeps what it has
        XCTAssertEqual(installer.installed()?.version, "150.0.1.5")

        // A newer build is out: installed beside the old one, which goes at the next clean-up.
        let (second, work2) = try site(version: "151.0.0.1")
        defer { second.stop(); try? FileManager.default.removeItem(at: work2) }
        settings.list = URL(string: second.base + "/list.json")!
        installer = BrowserInstaller(settings: settings)
        await installer.refresh()
        XCTAssertEqual(installer.installed()?.version, "151.0.0.1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        await installer.cleanUp()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("versions").path), ["151.0.0.1"])
    }

    func testABuildThatIsntOneLeavesNothingBehind() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-browser-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let (bad, work) = try site(version: "150.0.1.5", good: false)
        defer { bad.stop(); try? FileManager.default.removeItem(at: work) }
        let installer = BrowserInstaller(settings: .init(home: home, list: URL(string: bad.base + "/list.json")!, platform: "linux64", downloadHost: nil))
        do {
            _ = try await installer.executable()
            XCTFail("that archive has no browser in it")
        } catch let problem as BrowserInstaller.Problem {
            guard case .unpack = problem else { return XCTFail("\(problem)") }
        }
        XCTAssertNil(installer.installed())
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("versions").path)) ?? [], [])
        // No build for this kind of computer, and no list at all.
        let other = BrowserInstaller(settings: .init(home: home, list: URL(string: bad.base + "/list.json")!, platform: "mac-arm64", downloadHost: nil))
        do { _ = try await other.executable(); XCTFail() } catch { XCTAssertEqual(error as? BrowserInstaller.Problem, .noBuild("mac-arm64")) }
        // As the app runs it, a build may only come from Google's storage: a list pointing anywhere else is refused.
        let strict = BrowserInstaller(settings: .init(home: home, list: URL(string: bad.base + "/list.json")!, platform: "linux64"))
        do { _ = try await strict.executable(); XCTFail() } catch {
            XCTAssertEqual(error as? BrowserInstaller.Problem, .badDownload("the list points somewhere other than Google’s storage"))
        }
        let nowhere = BrowserInstaller(settings: .init(home: home, list: URL(string: "http://127.0.0.1:1/list.json")!, platform: "linux64"))
        do { _ = try await nowhere.executable(); XCTFail() } catch let problem as BrowserInstaller.Problem {
            guard case .offline = problem else { return XCTFail("\(problem)") }
        }
    }

    /// The real thing, from Google: downloaded, checked, unpacked, started, asked its version. Only when asked for
    /// (MURMUR_TEST_REAL_INSTALL=1): it's a 200 MB download.
    func testTheRealBrowserInstallsAndRuns() async throws {
        guard ProcessInfo.processInfo.environment["MURMUR_TEST_REAL_INSTALL"] == "1" else { throw XCTSkip("set MURMUR_TEST_REAL_INSTALL=1") }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-browser-real-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let installer = BrowserInstaller(settings: .init(home: home.appendingPathComponent("Browser")), log: { print($0) })
        let began = Date()
        let path = try await installer.executable()
        print("installed in \(Int(Date().timeIntervalSince(began))) s: \(path)")
        var flags: [String] = []
        #if os(Linux)
        flags = ["--no-sandbox", "--disable-gpu"]
        #endif
        let host = BrowserHost(settings: .init(profile: home.appendingPathComponent("profile"), downloads: home.appendingPathComponent("downloads"),
                                               extra: flags, windowless: true), executable: { try await installer.executable() })
        let space = try await host.enter("check")
        try await space.open("data:text/html,<title>It runs</title>")
        let title = try await space.page().title
        XCTAssertEqual(title, "It runs")
        let agent = try await space.evaluate("navigator.userAgent")
        print("user agent: \(agent)")
        XCTAssertTrue(agent.contains(installer.installed()!.version.split(separator: ".").first!))
        await host.shutDown()
    }
}
