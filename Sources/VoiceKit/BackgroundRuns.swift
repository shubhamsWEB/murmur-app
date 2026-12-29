import AgentKit
import AppKit
import Foundation
import MurmurBrowser
import MurmurScreenAgent
@preconcurrency import UserNotifications

/// The app's model for commands, as the background worker asks it.
struct RouterModel: BackgroundModel {
    let router: Router

    func reply(system: String, turns: [AgentTurn], tools: [AgentTool]) async throws -> AgentReply {
        let asked: [RouterTurn] = turns.map { turn in
            switch turn {
            case .user(let text):
                return .user(text)
            case .assistant(let text, let calls):
                return .assistant(text: text, calls: calls.map { call in
                    RouterCall(id: call.id, name: call.name, arguments: call.arguments.mapValues { AgentKit.JSONValue.string($0) })
                })
            case .toolResult(let id, let name, let content):
                return .toolResult(callID: id, name: name, content: content)
            }
        }
        let specs = tools.map { ToolSpec(name: $0.name, description: $0.description, parameters: $0.parameters) }
        let reply = try await router.chat(system: system, turns: asked, tools: specs)
        return AgentReply(text: reply.text, calls: reply.calls.map { call in
            AgentCall(id: call.id, name: call.name, arguments: call.arguments.mapValues(\.description))
        })
    }
}

/// Murmur's background tasks: a request done in Murmur's own browser, off the screen, while you carry on, ending in
/// a report. A scheduled task set to run "in the background" comes here when it's due; so does "do this in the
/// background" said to Murmur. Two run at once at most, each in its own tabs; the rest wait their turn.
///
/// The browser is Murmur's own (Chrome for Testing, which Murmur downloads and keeps up to date by itself) with its
/// own profile: it's signed in only to what you signed it in to, in its window (`openBrowser`), and never touches the
/// browser you use.
@MainActor
public final class BackgroundRuns: ObservableObject {
    public static let shared = BackgroundRuns()

    public enum BrowserState: Equatable {
        case unknown
        /// Downloading or unpacking; how far the download is (0 to 1) once known.
        case installing(Double?)
        case ready(version: String)
        case problem(String)
    }

    /// Newest first.
    @Published public private(set) var runs: [BackgroundRun] = []
    @Published public private(set) var browser = BrowserState.unknown
    /// Murmur's browser is open in a window (for signing in to sites).
    @Published public private(set) var windowOpen = false
    /// The sites the browser holds sign-ins or other cookies for; nil until asked for.
    @Published public private(set) var sites: [String]?
    /// Goes up with every change above, for views that poll instead of observing.
    @Published public private(set) var revision = 0
    /// The run a clicked notification is about: the Scheduled page opens it, then clears this.
    @Published public var focus: String?

    public var log: (String) -> Void = { _ in }
    /// The model on this Mac, for when commands use it.
    public var localModel: () -> String = { "" }
    /// A run finished, or wants something of you: for the app to say so on screen.
    public var onNews: ((BackgroundRun) -> Void)?

    /// How many run at once.
    public static let atOnce = 2
    /// How long a run waits for a yes or an answer before going on without it.
    static let answerWait: TimeInterval = 15 * 60

    private let folder: URL
    private let store: RunStore
    private let installer: BrowserInstaller
    private let host: BrowserHost
    private var agents: [String: BackgroundAgent] = [:]
    private var work: [String: Task<Void, Never>] = [:]
    private var asking: [String: (token: Int, continuation: CheckedContinuation<NeedAnswer, Never>)] = [:]
    private var asks = 0
    private var stopping = Set<String>()
    private var started = false
    private var installWatch: Task<Void, Never>?
    private var windowWatch: Task<Void, Never>?
    private var windowPID: Int32?
    /// Your sites: the ones you've been to in the browser's window, where you sign in (they got their cookies while
    /// it was open). A task's request names one of these by its name alone ("my LinkedIn"); on any other site a
    /// task asks before it presses anything; and what a task reads on one counts as yours, like your calendar.
    public private(set) var yourSites: Set<String> = []
    /// The sites with cookies when the window was opened, to tell which ones it added.
    private var sitesBeforeWindow: Set<String>?
    private var yourSitesFile: URL { folder.appendingPathComponent("your-sites.json") }

    private func saveYourSites() {
        guard let data = try? JSONEncoder().encode(yourSites.sorted()) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: yourSitesFile, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: yourSitesFile.path)
    }

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let base = support.appendingPathComponent("Murmur")
        folder = base.appendingPathComponent("Background")
        store = RunStore(file: folder.appendingPathComponent("runs.json"))
        if let data = try? Data(contentsOf: folder.appendingPathComponent("your-sites.json")),
           let sites = try? JSONDecoder().decode([String].self, from: data) {
            yourSites = Set(sites)
        }
        let say: @Sendable (String) -> Void = { line in Task { @MainActor in BackgroundRuns.shared.log(line) } }
        let installer = BrowserInstaller(settings: .init(home: base.appendingPathComponent("Browser")), log: say)
        self.installer = installer
        host = BrowserHost(
            settings: .init(profile: base.appendingPathComponent("BrowserProfile"), downloads: folder.appendingPathComponent("downloads"),
                            logFile: folder.appendingPathComponent("browser.log").path),
            executable: { try await installer.executable() }, log: say)
        runs = store.runs
        if let have = installer.installed() { browser = .ready(version: have.version) }
    }

    // MARK: starting up

    /// Once, when Murmur starts: gets Murmur's browser if it isn't there yet (or a newer one is out), a little after
    /// launch so it doesn't compete with it. Nobody is asked anything.
    public func start() {
        guard !started else { return }
        started = true
        Task { [weak self] in
            await self?.host.onWindowClosed { Task { @MainActor in BackgroundRuns.shared.windowClosed() } }
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            await self?.prepareBrowser()
        }
    }

    private func prepareBrowser() async {
        watchInstall()
        await installer.refresh()
        installWatch?.cancel()
        installWatch = nil
        if let have = installer.installed() {
            set(browser: .ready(version: have.version))
            // Older builds go once nothing is using them.
            if await host.mode == .off { await installer.cleanUp() }
        } else if case .installing = browser {
            set(browser: .unknown)
        }
    }

    /// While the browser is being got, how far along it is.
    private func watchInstall() {
        guard installWatch == nil else { return }
        installWatch = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if await self.installer.isInstalling {
                    self.set(browser: .installing(await self.installer.downloaded))
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    private func set(browser state: BrowserState) {
        guard browser != state else { return }
        browser = state
        revision += 1
    }

    private func changed() {
        runs = store.runs
        revision += 1
    }

    // MARK: runs

    /// Runs with something for you to answer or do, that you haven't looked at.
    public var needingYou: Int { runs.filter { $0.need != nil && !$0.seen }.count }
    /// Reports you haven't opened.
    public var unread: Int { runs.filter { !$0.isActive && !$0.seen }.count }

    /// Starts a task in the background (after the ones already waiting). `job`: the scheduled task it's for.
    @discardableResult
    public func run(_ request: String, job: ScheduledJob? = nil) -> BackgroundRun {
        let run = BackgroundRun(request: request, jobID: job?.id)
        store.add(run)
        log("background \(run.id): queued\(job.map { " for scheduled task [\($0.id)]" } ?? ""): \(request.prefix(120))")
        changed()
        pump()
        return run
    }

    /// The same request again (after you signed in, or said yes to what it was waiting on).
    @discardableResult
    public func again(_ id: String) -> BackgroundRun? {
        guard let old = store.run(id), !old.isActive else { return nil }
        let job = old.jobID.flatMap { id in TaskSchedule.shared.jobs.first { $0.id == id } }
        let run = BackgroundRun(request: old.request, jobID: job?.id)
        store.add(run)
        store.update(id) { $0.seen = true }
        log("background \(run.id): queued again (was \(id)): \(run.request.prefix(120))")
        changed()
        pump()
        return run
    }

    public func stop(_ id: String) {
        guard let run = store.run(id), run.isActive else { return }
        log("background \(id): stopped by the user")
        stopping.insert(id)
        agents[id]?.stop()
        resume(id, with: .refused)
        if agents[id] == nil {
            // Still waiting its turn, or for the browser (its window is open, or it's being got): it never starts.
            store.update(id) { $0.state = .stopped; $0.finished = Date(); $0.progress = ""; $0.report = "Stopped before it started."; $0.seen = true }
            if work[id] == nil { stopping.remove(id) }
            changed()
        }
    }

    /// Your answer to what a run is asking (a yes, a no, the answer to its question).
    public func answer(_ id: String, _ answer: NeedAnswer) {
        // Which kind of answer, never its words (an answer to a question is the user's own).
        let kind: String
        switch answer {
        case .allowed: kind = "yes, once"
        case .always: kind = "always for this task"
        case .refused: kind = "no"
        case .answer: kind = "an answer"
        case .noAnswer: kind = "nothing"
        }
        log("background \(id): answered: \(kind)")
        resume(id, with: answer)
    }

    private func resume(_ id: String, with answer: NeedAnswer, token: Int? = nil) {
        guard let waiting = asking[id], token == nil || token == waiting.token else { return }
        asking[id] = nil
        waiting.continuation.resume(returning: answer)
    }

    public func markSeen(_ id: String) {
        guard store.run(id)?.seen == false else { return }
        store.update(id) { $0.seen = true }
        changed()
    }

    /// Removes a finished run and the files it saved.
    public func remove(_ id: String) {
        guard store.remove(id) != nil else { return }
        try? FileManager.default.removeItem(at: files(for: id))
        changed()
    }

    /// Where a run's saved files and downloads are.
    public func files(for id: String) -> URL { folder.appendingPathComponent("files").appendingPathComponent(id) }

    private func pump() {
        var free = Self.atOnce - work.count
        // Oldest first.
        for run in store.runs.reversed() where free > 0 && run.state == .queued && work[run.id] == nil {
            free -= 1
            let id = run.id
            work[id] = Task { [weak self] in
                await self?.carryOut(id)
                self?.work[id] = nil
                self?.stopping.remove(id)
                self?.pump()
            }
        }
    }

    private func set(_ id: String, progress line: String) {
        store.update(id, persist: false) { $0.progress = line }
        changed()
    }

    /// The model for a background task: the one commands use. On Murmur Cloud, the model that suits the size of the
    /// request (never the quickest: this is many steps of reading).
    private func model(for request: String) -> (router: Router, onCloud: Bool, name: String) {
        let choice = CommandChoice.forCommands
        if choice == .cloud, RouterChoice.cloud.hasKey {
            let tier = TaskRouter.tier(for: request)
            let picked = CloudRoute.pick(tier == .quick ? .standard : tier, available: ModelCatalog.cached(.cloud).map(\.id))
            return (OpenAIRouter(.cloud(model: picked)), true, "\(picked) on Murmur Cloud")
        }
        let router = Routers.router(for: choice, localModel: localModel())
        return (router, false, router.name)
    }

    /// A few lines every background task's model is given: when it is, where, who for.
    static func context(now: Date = Date()) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "EEEE d MMMM yyyy, HH:mm"
        var lines = ["It's \(format.string(from: now)) (24-hour), time zone \(TimeZone.current.identifier)."]
        if let region = Locale.current.region?.identifier, let name = Locale(identifier: "en").localizedString(forRegionCode: region) {
            lines.append("The user is in \(name): prices, dates and sources as people there would expect, unless the task says otherwise.")
        }
        let name = NSFullUserName()
        if !name.isEmpty { lines.append("The user's name is \(name).") }
        return lines.joined(separator: "\n")
    }

    private func carryOut(_ id: String) async {
        guard let run = store.run(id), !stopping.contains(id) else { return }
        let home = files(for: id)
        store.update(id) { $0.state = .running; $0.started = Date(); $0.progress = "Starting" }
        changed()
        if installer.installed() == nil {
            set(id, progress: "Getting Murmur’s browser ready (a one-time download)")
            watchInstall()
        }
        let space: BrowserWorkspace
        do {
            space = try await host.enter(id, downloads: home, waiting: {
                Task { @MainActor in BackgroundRuns.shared.set(id, progress: "Waiting for Murmur’s browser window to close") }
            })
        } catch {
            installWatch?.cancel()
            installWatch = nil
            if installer.installed() == nil { set(browser: .problem(error.localizedDescription)) }
            finish(id, BackgroundResult(state: .failed(error.localizedDescription), title: "Couldn’t start",
                                        report: "Murmur’s browser didn’t start, so this wasn’t done: \(error.localizedDescription)"))
            return
        }
        installWatch?.cancel()
        installWatch = nil
        if let have = installer.installed() { set(browser: .ready(version: have.version)) }
        guard !stopping.contains(id) else {
            // Stopped while it waited for the browser: its row already says so.
            await host.leave(space)
            return
        }
        let (router, onCloud, name) = model(for: run.request)
        log("background \(id): on \(name)")
        let web = WebTools(space: space)
        web.pdfText = { url in await PDFText.read(url.absoluteString)?.text }
        let job = run.jobID.flatMap { id in TaskSchedule.shared.jobs.first { $0.id == id } }
        let saved = job?.allowed ?? []
        var task = BackgroundTask(id: id, request: run.request, folder: home, context: Self.context(),
                                  allowed: Set(saved.compactMap { Risk(rawValue: $0) }).subtracting([.acting]))
        // "Always" for a site is kept beside the kinds, as "site:linkedin.com".
        task.allowedSites = Set(saved.filter { $0.hasPrefix("site:") }.map { String($0.dropFirst(5)) })
        task.knownSites = yourSites
        let extra = BackgroundData.tools(onMurmurCloud: onCloud).map { tool in
            ExtraTool(tool: AgentTool(tool.name, tool.description, tool.properties, required: tool.required),
                      isPrivate: tool.isPrivate, changes: tool.changes, run: tool.run)
        }
        let agent = BackgroundAgent(
            model: RouterModel(router: router), web: web, task: task, extra: extra,
            searchWeb: { query in await BackgroundData.webSearch(query) },
            needs: { need in await BackgroundRuns.shared.ask(id, need) },
            progress: { line in Task { @MainActor in BackgroundRuns.shared.set(id, progress: line) } },
            log: { line in Task { @MainActor in BackgroundRuns.shared.log(line) } })
        agents[id] = agent
        let result = await agent.run()
        agents[id] = nil
        await host.leave(space)
        finish(id, result)
    }

    /// A run asks for a yes or an answer and waits for it (a while; then it goes on without).
    private func ask(_ id: String, _ need: Need) async -> NeedAnswer {
        guard !stopping.contains(id) else { return .refused }
        store.update(id) { $0.state = .asking(need); $0.seen = false }
        changed()
        if let run = store.run(id) {
            let title: String
            if case .question = need { title = "Murmur has a question" } else { title = "Murmur needs your yes" }
            Self.notify(title, body: need.line, key: "needs:\(id)")
            onNews?(run)
        }
        asks += 1
        let token = asks
        let answer: NeedAnswer = await withCheckedContinuation { continuation in
            self.asking[id] = (token, continuation)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(Self.answerWait * 1_000_000_000))
                self.resume(id, with: .noAnswer, token: token)
            }
        }
        store.update(id) { run in
            if case .asking = run.state { run.state = .running }
        }
        changed()
        return answer
    }

    private func finish(_ id: String, _ result: BackgroundResult) {
        let state: BackgroundRun.State
        switch result.state {
        case .done: state = .done
        case .needsYou(let need): state = .needsYou(need)
        case .failed(let why): state = .failed(why)
        case .stopped: state = .stopped
        }
        let updated = store.update(id) { run in
            run.state = state
            run.finished = Date()
            run.progress = ""
            run.title = result.title
            run.report = result.report
            run.files = result.files.map(\.path)
            run.sites = result.sites
            run.steps = result.steps
            // You stopped it yourself: nothing to tell you.
            run.seen = state == .stopped
        }
        // What you said "always" to stays with a repeating task.
        if !(result.nowAllowed.isEmpty && result.nowAllowedSites.isEmpty), let jobID = updated?.jobID {
            TaskSchedule.shared.update(jobID) { job in
                job.allowed = Array(Set(job.allowed ?? []).union(result.nowAllowed.map(\.rawValue))
                    .union(result.nowAllowedSites.map { "site:" + $0 })).sorted()
            }
        }
        changed()
        guard let run = updated, state != .stopped else { return }
        switch state {
        case .needsYou(let need):
            Self.notify("Murmur needs you: \(run.name)", body: need.line, key: "report:\(id)")
        case .failed:
            Self.notify("Murmur couldn’t finish: \(run.name)", body: run.report, key: "report:\(id)")
        default:
            Self.notify(run.name, body: run.report, key: "report:\(id)")
        }
        onNews?(run)
    }

    // MARK: the browser's window

    /// Shows Murmur's browser in a window, for you to sign in to the sites its tasks should use. What to tell you
    /// when it can't: tasks are working in it (`stoppingTasks` puts them out), or it couldn't start.
    @discardableResult
    public func openBrowser(at address: String? = nil, stoppingTasks: Bool = false) async -> String? {
        if installer.installed() == nil { watchInstall() }
        // Which sites it already has, so the ones this window adds are known as yours.
        let before: Set<String> = installer.installed() == nil ? [] : Set(await host.sites())
        do {
            try await host.openWindow(at: address ?? welcomePage(), stoppingTasks: stoppingTasks)
            sitesBeforeWindow = before
        } catch BrowserHost.WindowProblem.busy(let count) {
            endInstallWatch()
            return "Murmur is working in its browser now (\(count) task\(count == 1 ? "" : "s")). It can open in a window when "
                + "\(count == 1 ? "it’s" : "they’re") done, or stop \(count == 1 ? "it" : "them") to open it now."
        } catch {
            endInstallWatch()
            return "Murmur’s browser didn’t open: \(error.localizedDescription)"
        }
        installWatch?.cancel()
        installWatch = nil
        if let have = installer.installed() { set(browser: .ready(version: have.version)) }
        windowOpen = true
        revision += 1
        if let pid = await host.windowProcess {
            windowPID = pid
            // It takes a moment to become an app that can come forward.
            try? await Task.sleep(nanoseconds: 800_000_000)
            NSRunningApplication(processIdentifier: pid)?.activate()
            watchWindow(of: pid)
        }
        log("background: Murmur's browser is open in a window")
        return nil
    }

    /// On a Mac, closing a browser's last window leaves the browser running: when its windows are gone, Murmur quits
    /// it, so tasks can have the browser back without you having to say you're done.
    private func watchWindow(of pid: Int32) {
        #if os(macOS)
        windowWatch?.cancel()
        windowWatch = Task { [weak self] in
            var seen = false
            var misses = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self, self.windowOpen else { return }
                let has = BrowserWindows.hasWindow(pid)
                if has {
                    seen = true
                    misses = 0
                } else if seen {
                    misses += 1
                    if misses >= 2 {
                        self.log("background: Murmur's browser has no window left; closing it")
                        await self.host.closeWindow()
                        return
                    }
                }
            }
        }
        #endif
    }

    private func endInstallWatch() {
        installWatch?.cancel()
        installWatch = nil
        if case .installing = browser {
            set(browser: installer.installed().map { .ready(version: $0.version) } ?? .unknown)
        }
    }

    public func closeBrowser() {
        Task { await host.closeWindow() }
    }

    private func windowClosed() {
        windowPID = nil
        windowWatch?.cancel()
        windowWatch = nil
        windowOpen = false
        revision += 1
        log("background: Murmur's browser window closed")
        let before = sitesBeforeWindow
        sitesBeforeWindow = nil
        refreshSites(learningFrom: before)
    }

    /// The page the window opens on: what this browser is, in a few lines. A file of Murmur's own.
    private func welcomePage() -> String? {
        let page = """
            <!doctype html><meta charset="utf-8"><title>Murmur’s browser</title>
            <body style="font: 16px/1.5 -apple-system, sans-serif; max-width: 560px; margin: 14vh auto; padding: 0 24px; color: #1d1d1f">
            <h1 style="font-size: 26px; margin-bottom: 8px">This is Murmur’s browser</h1>
            <p>Murmur uses it for tasks it does in the background, with no window. It’s separate from the browser you use: nothing of yours is in it.</p>
            <p><b>Sign in here to the sites you want those tasks to use</b> (type the address above), then close this window. Murmur keeps the sign-in the site gives, never your password: while this window is open, Murmur isn’t connected to it at all.</p>
            <p style="color: #6e6e73; font-size: 14px">Some sites, Google among them, may refuse a sign-in here or sign Murmur out later, because background tasks say honestly that they’re automated. You can see and forget the sites it’s signed in to on Murmur’s Scheduled page.</p>
            </body>
            """
        let file = folder.appendingPathComponent("welcome.html")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard (try? page.write(to: file, atomically: true, encoding: .utf8)) != nil else { return nil }
        return file.absoluteString
    }

    // MARK: what it's signed in to

    /// Asks the browser which sites it holds sign-ins for (starting it for a moment if it isn't running).
    public func refreshSites() { refreshSites(learningFrom: nil) }

    private func refreshSites(learningFrom before: Set<String>?) {
        guard installer.installed() != nil else {
            // No browser yet, so nothing it's signed in to.
            sites = []
            revision += 1
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let found = await self.host.sites()
            self.sites = found
            if let before {
                let new = Set(found).subtracting(before)
                if !new.isEmpty {
                    self.yourSites.formUnion(new)
                    self.saveYourSites()
                    self.log("background: \(new.count) site\(new.count == 1 ? "" : "s") now count as yours")
                }
            }
            // A site that's been forgotten isn't yours any more.
            let gone = self.yourSites.subtracting(found)
            if !gone.isEmpty { self.yourSites.subtract(gone); self.saveYourSites() }
            self.revision += 1
        }
    }

    public func forget(site: String) {
        Task { [weak self] in
            guard let self else { return }
            guard await self.host.forget(site: site) else { return }   // its window is open: close it first
            self.log("background: forgot \(site) in Murmur's browser")
            if self.yourSites.remove(site) != nil { self.saveYourSites() }
            self.sites = await self.host.sites()
            self.revision += 1
        }
    }

    /// Forgets every site. False when the browser is in use (a task, or its window).
    public func forgetEverything() async -> Bool {
        let done = await host.forgetEverything()
        if done {
            sites = []
            yourSites = []
            saveYourSites()
            revision += 1
        }
        return done
    }

    /// Murmur is quitting: the browser goes with it. The background one ends by itself when Murmur does (its pipe
    /// closes); the window's is a browser of its own, so it's asked to quit here, at once.
    public func shutDown() {
        if let windowPID { kill(windowPID, SIGTERM) }
        Task { await host.shutDown() }
    }

    // MARK: telling you

    /// A notification; clicking it opens the run on the Scheduled page (the app routes on the key).
    static func notify(_ title: String, body: String, key: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = String(title.prefix(120))
            content.body = String(body.prefix(300))
            content.sound = .default
            center.add(UNNotificationRequest(identifier: key + ":" + String(UUID().uuidString.prefix(6)), content: content, trigger: nil))
        }
    }
}

#if os(macOS)
/// Whether a process has a window of its own up (shown or minimized).
enum BrowserWindows {
    static func hasWindow(_ pid: Int32) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return true   // can't tell: assume it's still there
        }
        return list.contains { window in
            guard (window[kCGWindowOwnerPID as String] as? Int32) == pid, (window[kCGWindowLayer as String] as? Int) == 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any] else { return false }
            let width = (bounds["Width"] as? Double) ?? 0, height = (bounds["Height"] as? Double) ?? 0
            return width > 200 && height > 150
        }
    }
}
#endif
