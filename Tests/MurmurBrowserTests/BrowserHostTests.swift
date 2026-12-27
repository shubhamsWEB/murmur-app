import XCTest
@testable import MurmurBrowser

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func raise() { lock.lock(); count += 1; lock.unlock() }
    var raised: Int { lock.lock(); defer { lock.unlock() }; return count }
}

final class BrowserHostTests: XCTestCase {
    private func host(idle: Double = 90) throws -> (BrowserHost, URL) {
        guard let chromium = BrowserPipeTests.chromium else { throw XCTSkip("no Chromium here") }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-host-\(UUID().uuidString)")
        var flags: [String] = []
        #if os(Linux)
        flags = ["--no-sandbox", "--disable-gpu"]
        #endif
        var settings = BrowserHost.Settings(profile: home.appendingPathComponent("profile"), downloads: home.appendingPathComponent("downloads"),
                                            logFile: "/tmp/murmur-host-test.log", extra: flags, idleSeconds: idle, windowless: true)
        settings.blocksLocal = false   // the pages here are served from this machine
        return (BrowserHost(settings: settings, executable: { chromium }), home)
    }

    func testStartsForATaskAndClosesAfterTheLast() async throws {
        let (host, home) = try host(idle: 0.5)
        defer { try? FileManager.default.removeItem(at: home) }
        var mode = await host.mode
        XCTAssertEqual(mode, .off)
        let one = try await host.enter("one")
        let two = try await host.enter("two")
        XCTAssertTrue(one.browser === two.browser)
        mode = await host.mode
        XCTAssertEqual(mode, .background)
        try await one.open("data:text/html,<title>One</title>")
        await host.leave(one)
        try await Task.sleep(nanoseconds: 900_000_000)
        mode = await host.mode
        XCTAssertEqual(mode, .background)   // the other task is still in it
        await host.leave(two)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        mode = await host.mode
        XCTAssertEqual(mode, .off)
        XCTAssertFalse(two.browser.isRunning)
        // The next task starts it again.
        let three = try await host.enter("three")
        XCTAssertTrue(three.browser.isRunning)
        XCTAssertFalse(three.browser === two.browser)
        await host.shutDown()
    }

    func testTheWindowAndTheTasksTakeTurns() async throws {
        let (host, home) = try host()
        defer { try? FileManager.default.removeItem(at: home) }
        let closed = Flag(), waited = Flag()
        await host.onWindowClosed { closed.raise() }
        let task = try await host.enter("task")
        do {
            try await host.openWindow()
            XCTFail("a task is in the browser")
        } catch {
            XCTAssertEqual(error as? BrowserHost.WindowProblem, .busy(1))
        }
        await host.leave(task)
        try await host.openWindow(at: "data:text/html,<title>Sign in here</title>")
        var mode = await host.mode
        XCTAssertEqual(mode, .window)
        // Nothing connects Murmur to the window's browser.
        XCTAssertFalse(BrowserHost.windowArguments(profile: home, address: nil, windowless: false, extra: []).contains { $0.contains("remote-debugging") })
        let pid = await host.windowProcess
        XCTAssertNotNil(pid)
        try await host.openWindow(at: "data:text/html,<title>Another</title>")   // goes to the window that's open
        let same = await host.windowProcess
        XCTAssertEqual(pid, same)
        // A task that comes now waits for the window to close.
        let entering = Task { try await host.enter("late", waiting: { waited.raise() }) }
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(waited.raised, 1)
        mode = await host.mode
        XCTAssertEqual(mode, .window)
        await host.closeWindow()
        XCTAssertEqual(closed.raised, 1)
        let late = try await entering.value
        mode = await host.mode
        XCTAssertEqual(mode, .background)
        XCTAssertTrue(late.browser.isRunning)
        // Asked for the window anyway: the task is put out, and finds its browser gone.
        try await host.openWindow(stoppingTasks: true)
        XCTAssertFalse(late.browser.isRunning)
        let count = await host.activeTasks
        XCTAssertEqual(count, 0)
        await host.shutDown()
    }

    func testWhatItIsSignedInToIsKeptAndCanBeForgotten() async throws {
        let (host, home) = try host(idle: 0.3)
        defer { try? FileManager.default.removeItem(at: home) }
        guard let site = TestSite(pages: ["index.html": "<html><head><title>A site</title></head><body>hello</body></html>"]) else {
            throw XCTSkip("no Python here")
        }
        defer { site.stop() }
        let task = try await host.enter("task")
        try await task.open(site.base + "/index.html")
        _ = try await task.evaluate("document.cookie = 'session=abc; max-age=86400; path=/'; 'ok'")
        await host.leave(task)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        var mode = await host.mode
        XCTAssertEqual(mode, .off)
        // Asked while it's off: started for the question, and closed again after.
        var sites = await host.sites()
        XCTAssertEqual(sites, ["127.0.0.1"])
        // The window is the same profile; while it's open Murmur isn't connected to the browser, so it says what it
        // knew, and forgets nothing.
        try await host.openWindow()
        sites = await host.sites()
        XCTAssertEqual(sites, ["127.0.0.1"])
        let refused = await host.forgetEverything()
        XCTAssertFalse(refused)
        let notNow = await host.forget(site: "127.0.0.1")
        XCTAssertFalse(notNow)
        await host.closeWindow()
        sites = await host.sites()
        XCTAssertEqual(sites, ["127.0.0.1"], "still signed in after the window")
        await host.forget(site: "127.0.0.1")
        sites = await host.sites()
        XCTAssertEqual(sites, [])
        mode = await host.mode
        XCTAssertEqual(mode, .background)
        let forgot = await host.forgetEverything()
        XCTAssertTrue(forgot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("profile").path))
        await host.shutDown()
    }
}

/// A few pages served from this machine.
final class TestSite {
    let base: String
    private let process: Process
    let folder: URL

    init?(pages: [String: String]) {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-test-site-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, body) in pages { try? body.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        guard let python = ["/usr/bin/python3", "/usr/local/bin/python3", "/opt/homebrew/bin/python3"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let port = 20_000 + Int.random(in: 0..<20_000)
        base = "http://127.0.0.1:\(port)"
        process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-m", "http.server", "\(port)", "--bind", "127.0.0.1", "--directory", folder.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        Thread.sleep(forTimeInterval: 0.8)
    }

    func stop() {
        if process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: folder)
    }
}

final class RunStoreTests: XCTestCase {
    func testRunsAreKeptAndWhatWasUnderWayIsEnded() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-runs-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = RunStore(file: file)
        store.keep = 3
        var ids: [String] = []
        for n in 0..<5 {
            let run = BackgroundRun(request: "task \(n)")
            ids.append(run.id)
            store.add(run)
            store.update(run.id) { $0.state = .done; $0.report = "done \(n)"; $0.title = "Task \(n)" }
        }
        let running = BackgroundRun(request: "still going", jobID: "job1")
        store.add(running)
        store.update(running.id) { $0.state = .running }
        store.update(running.id, persist: false) { $0.progress = "Opening example.com" }
        let asking = BackgroundRun(request: "wants a yes")
        store.add(asking)
        store.update(asking.id) { $0.state = .asking(.approval(kind: .money, what: "Pay ₹10", site: "shop.in")) }
        XCTAssertEqual(store.runs.count, 5)   // three finished kept, two under way
        XCTAssertEqual(store.runs.first?.need, .approval(kind: .money, what: "Pay ₹10", site: "shop.in"))
        XCTAssertNil(store.remove(running.id))   // not while it's under way
        XCTAssertEqual(store.remove(ids[4])?.report, "done 4")

        // Murmur starts again: what was under way didn't finish.
        let again = RunStore(file: file)
        XCTAssertEqual(again.runs.count, 4)
        XCTAssertEqual(again.run(running.id)?.state, .failed("Murmur quit before this finished."))
        XCTAssertEqual(again.run(running.id)?.jobID, "job1")
        XCTAssertEqual(again.run(ids[3])?.name, "Task 3")
        XCTAssertFalse(again.runs.contains { $0.isActive })

        // A run this version can't read doesn't lose the others.
        var text = try String(contentsOf: file, encoding: .utf8)
        text = text.replacingOccurrences(of: "\"done\" : {", with: "\"teleported\" : {", options: [], range: text.range(of: "\"done\" : {"))
        try text.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(RunStore(file: file).runs.count, 3)
    }
}
