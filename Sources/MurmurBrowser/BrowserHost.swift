// Murmur's browser as the app keeps it: started when a background task first needs it, shared by the tasks running
// at once (each in its own tabs), closed a little after the last one leaves. And shown in a window when you want to
// sign in to a site: the same profile, so what you sign in to there is what the tasks find later. A profile is used
// by one browser at a time, so it's one or the other: with a window open, tasks wait; with tasks running, the
// window waits (or they're stopped for it).
//
// The window is a plain browser: Murmur starts it and can close it, and that is all. No debugging connection goes
// into it, so while you type a password there, Murmur has no way to see it.

import Foundation

#if !os(Windows)
public actor BrowserHost {
    public struct Settings: Sendable {
        /// Cookies and sign-ins live here.
        public var profile: URL
        /// Where the browser puts a download before it's moved to its task's folder.
        public var downloads: URL
        public var logFile: String?
        public var extra: [String]
        /// How long the browser stays up with no task in it.
        public var idleSeconds: Double
        /// The window's browser starts with no window too (the tests, on a machine with no screen).
        public var windowless: Bool
        /// Background tasks fetch nothing from this computer or its own network (off for the tests, whose pages are
        /// served from this machine).
        public var blocksLocal = true

        public init(profile: URL, downloads: URL, logFile: String? = nil, extra: [String] = [], idleSeconds: Double = 90, windowless: Bool = false) {
            self.profile = profile
            self.downloads = downloads
            self.logFile = logFile
            self.extra = extra
            self.idleSeconds = idleSeconds
            self.windowless = windowless
        }
    }

    public enum Mode: Sendable, Equatable { case off, background, window }

    private let settings: Settings
    /// Where the browser to run is (installing it first, if that's still to do).
    private let executable: @Sendable () async throws -> String
    private let log: @Sendable (String) -> Void
    private var browser: BackgroundBrowser?
    private var window: Process?
    private var lastSites: [String] = []
    public private(set) var mode = Mode.off
    private var tasks = Set<String>()
    private var starting: Task<BackgroundBrowser, Error>?
    private var idle: Task<Void, Never>?
    private var generation = 0
    private var windowClosed: (@Sendable () -> Void)?

    public init(settings: Settings, executable: @escaping @Sendable () async throws -> String,
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.settings = settings
        self.executable = executable
        self.log = log
    }

    /// How many tasks are in the browser now.
    public var activeTasks: Int { tasks.count }

    /// Called when the window has closed (you closed it, or quit the browser).
    public func onWindowClosed(_ handler: (@Sendable () -> Void)?) { windowClosed = handler }

    private func start() async throws -> BackgroundBrowser {
        if let browser, browser.isRunning { return browser }
        if let starting { return try await starting.value }
        let settings = self.settings, executable = self.executable, log = self.log
        await profileFree()
        let task = Task { () throws -> BackgroundBrowser in
            let path = try await executable()
            let launch = BrowserLaunch(executable: path, profile: settings.profile, headless: true,
                                       downloads: settings.downloads, extra: settings.extra, logFile: settings.logFile,
                                       blocksLocal: settings.blocksLocal)
            do {
                return try await BackgroundBrowser.start(launch, log: log)
            } catch {
                // A browser that was killed can leave its lock on the profile; the next start takes it over. Once more.
                try? await Task.sleep(nanoseconds: 700_000_000)
                return try await BackgroundBrowser.start(launch, log: log)
            }
        }
        starting = task
        defer { starting = nil }
        let started = try await task.value
        generation += 1
        let mine = generation
        browser = started
        mode = .background
        started.onGone = { [weak self] in Task { await self?.gone(mine) } }
        return started
    }

    /// The background browser went without being asked to (it crashed).
    private func gone(_ which: Int) {
        guard which == generation, browser != nil, mode == .background else { return }
        log("browser: gone on its own")
        browser = nil
        mode = .off
        tasks = []
    }

    /// The window's browser ended: you quit it, or Murmur closed it.
    private func windowEnded(_ which: Int) {
        guard which == generation, mode == .window else { return }
        log("browser: its window closed")
        window = nil
        mode = .off
        windowClosed?()
    }

    // MARK: tasks

    /// A task comes in: its own tabs in the browser (started if it isn't running). With the window open, waits for
    /// it to close; `waiting` is told once if so.
    public func enter(_ name: String, downloads: URL? = nil, waiting: (@Sendable () -> Void)? = nil) async throws -> BrowserWorkspace {
        var told = false
        while mode == .window {
            if !told { waiting?(); told = true }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        idle?.cancel()
        idle = nil
        tasks.insert(name)
        do {
            let browser = try await start()
            // The window may have been asked for while this was starting: a task doesn't work in your window.
            guard mode == .background else {
                tasks.remove(name)
                return try await enter(name, downloads: downloads, waiting: told ? nil : waiting)
            }
            return browser.workspace(name, downloads: downloads)
        } catch {
            tasks.remove(name)
            throw error
        }
    }

    /// A task is done: its tabs close, and the browser with them a little after the last task has left.
    public func leave(_ space: BrowserWorkspace) async {
        guard tasks.remove(space.name) != nil else { return }
        if space.browser.isRunning { await space.close() }
        guard tasks.isEmpty, mode == .background else { return }
        idle?.cancel()
        let wait = settings.idleSeconds
        idle = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.closeIfIdle()
        }
    }

    private func closeIfIdle() async {
        guard tasks.isEmpty, mode == .background, let browser else { return }
        self.browser = nil
        mode = .off
        await browser.close()
    }

    // MARK: the window

    public enum WindowProblem: Error, Equatable {
        /// Tasks are working in the browser: it can't show a window until they're done (or stopped).
        case busy(Int)
    }

    /// The switches the window's browser is started with: the profile, and nothing that connects Murmur to it.
    static func windowArguments(profile: URL, address: String?, windowless: Bool, extra: [String]) -> [String] {
        var out = ["--user-data-dir=\(profile.path)", "--no-first-run", "--no-default-browser-check",
                   "--hide-crash-restore-bubble", BrowserLaunch.keepsSessions, "--disable-features=Translate", "--disable-sync"]
        #if os(macOS)
        out.append("--use-mock-keychain")   // the same cookie key the background browser uses, or its sign-ins wouldn't read
        #endif
        if windowless { out.append("--headless=new") }
        out += extra
        if let address { out.append(address) }
        return out
    }

    /// Shows the browser in a window, on `url` if given, for you to sign in to sites. Tasks have to be out of it
    /// first (`stoppingTasks`: they're put out, and each ends saying its browser closed).
    public func openWindow(at url: String? = nil, stoppingTasks: Bool = false) async throws {
        let path = try await executable()
        if mode == .window, let window, window.isRunning {
            // Started again on the same profile with an address, the browser hands it to the window that's open.
            if let url {
                let again = Process()
                again.executableURL = URL(fileURLWithPath: path)
                again.arguments = Self.windowArguments(profile: settings.profile, address: url, windowless: settings.windowless, extra: settings.extra)
                again.standardOutput = FileHandle.nullDevice
                again.standardError = FileHandle.nullDevice
                try? again.run()
            }
            return
        }
        if !tasks.isEmpty {
            guard stoppingTasks else { throw WindowProblem.busy(tasks.count) }
            tasks = []
        }
        idle?.cancel()
        idle = nil
        if let browser {
            self.browser = nil
            mode = .off
            await browser.close()
        }
        BackgroundBrowser.prepare(profile: settings.profile)
        await profileFree()
        var process = try launchWindow(path, url)
        // A browser that was just leaving the profile can still make this one give way at once: once more.
        try? await Task.sleep(nanoseconds: 700_000_000)
        if !process.isRunning {
            log("browser: its window didn't stay (the profile was still in use); once more")
            await profileFree()
            process = try launchWindow(path, url)
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard process.isRunning else { throw BrowserFailure.launch("its profile is in use by another browser") }
        }
        generation += 1
        let mine = generation
        process.terminationHandler = { [weak self] _ in Task { await self?.windowEnded(mine) } }
        // It may have ended between the look and the handler being set.
        if !process.isRunning { throw BrowserFailure.launch("its window closed as it opened") }
        window = process
        mode = .window
        log("browser: open in a window (process \(process.processIdentifier)); Murmur isn't connected to it")
    }

    private func launchWindow(_ path: String, _ url: String?) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = Self.windowArguments(profile: settings.profile, address: url, windowless: settings.windowless, extra: settings.extra)
        process.standardOutput = FileHandle.nullDevice
        // What the browser says about itself goes to its log, as the background one's does.
        var errors = FileHandle.nullDevice
        if let logFile = settings.logFile {
            _ = FileManager.default.createFile(atPath: logFile, contents: nil)
            if let handle = FileHandle(forWritingAtPath: logFile) { errors = handle }
        }
        process.standardError = errors
        do {
            try process.run()
        } catch {
            throw BrowserFailure.launch(error.localizedDescription)
        }
        return process
    }

    /// Waits (a few seconds at most) until no running browser holds the profile: the one that just closed can take
    /// a moment to let go, and a browser started meanwhile would give way to it and exit.
    private func profileFree() async {
        let lock = settings.profile.appendingPathComponent("SingletonLock").path
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            // The lock is a link named "<host>-<process>": free when there's none, or that process has gone.
            guard let holder = try? FileManager.default.destinationOfSymbolicLink(atPath: lock),
                  let pid = Int32(holder.split(separator: "-").last ?? ""), kill(pid, 0) == 0 else { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Closes the window (what you signed in to is kept): the browser is asked to quit, which writes its cookies down.
    public func closeWindow() async {
        guard mode == .window, let window else { return }
        if window.isRunning {
            window.terminate()
            let deadline = Date().addingTimeInterval(8)
            while window.isRunning, Date() < deadline { try? await Task.sleep(nanoseconds: 100_000_000) }
            if window.isRunning { kill(window.processIdentifier, SIGKILL) }
        }
        // Its ending is noticed on its own (windowEnded); wait for that, so what follows finds the profile free.
        let deadline = Date().addingTimeInterval(3)
        while mode == .window, Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
        if mode == .window {
            self.window = nil
            mode = .off
            windowClosed?()
        }
    }

    /// The window's browser process, for the app to bring to the front.
    public var windowProcess: Int32? { mode == .window ? window?.processIdentifier : nil }

    // MARK: what it's signed in to

    /// The sites the browser holds cookies for. Starts it for a moment if it isn't running. While its window is
    /// open, what was known before it opened (Murmur can't ask a browser it isn't connected to).
    public func sites() async -> [String] {
        guard mode != .window, let browser = try? await borrowed() else { return lastSites }
        lastSites = await browser.sitesWithCookies()
        await returned()
        return lastSites
    }

    /// False while the window is open: close it first.
    @discardableResult
    public func forget(site: String) async -> Bool {
        guard mode != .window, let browser = try? await borrowed() else { return false }
        await browser.forget(site: site)
        lastSites.removeAll { $0 == site }
        await returned()
        return true
    }

    /// Forgets every site: the profile is deleted. False when the browser is in use (tasks, or its window).
    @discardableResult
    public func forgetEverything() async -> Bool {
        guard tasks.isEmpty, mode != .window else { return false }
        idle?.cancel()
        if let browser {
            self.browser = nil
            mode = .off
            await browser.close()
        }
        try? FileManager.default.removeItem(at: settings.profile)
        lastSites = []
        log("browser: forgot everything (its profile is deleted)")
        return true
    }

    private func borrowed() async throws -> BackgroundBrowser {
        if let browser, browser.isRunning { return browser }
        idle?.cancel()
        return try await start()
    }

    private func returned() async {
        guard tasks.isEmpty, mode == .background, idle == nil || idle?.isCancelled == true else { return }
        idle = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.closeIfIdle()
        }
    }

    /// The app is quitting.
    public func shutDown() async {
        idle?.cancel()
        tasks = []
        if mode == .window { await closeWindow() }
        guard let browser else { return }
        self.browser = nil
        mode = .off
        await browser.close()
    }
}
#endif
