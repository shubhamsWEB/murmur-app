// Murmur's own browser: a Chromium with its own profile that Murmur starts with no window and drives for a task
// in the background, so nothing happens on the screen you're working on. One instance is one running browser on one
// profile folder; its tabs are what the task has open.
//
// Everything here is the protocol's own: pages are opened, read and acted on as the browser's debugger would.
// Nothing is done to look like something else. A site that turns a windowless browser away is told to the task,
// which tells you.

import Foundation

#if !os(Windows)
/// How Murmur's browser is started.
public struct BrowserLaunch: Sendable {
    /// The Chromium to run.
    public var executable: String
    /// Its profile folder: cookies and sign-ins live here and nowhere else.
    public var profile: URL
    /// With no window (a background task), or with one (you, signing in to a site).
    public var headless: Bool
    /// Where files a page downloads go; nil: downloads are refused.
    public var downloads: URL?
    public var width: Int
    public var height: Int
    /// More switches (the tests' Linux sandbox ones).
    public var extra: [String]
    /// The browser's own log; nil: thrown away.
    public var logFile: String?
    /// Nothing is fetched from this computer or its own network: not a page, not a picture in one, not by a link or
    /// a redirect. (A name that only resolves to such an address isn't caught: this goes by how the address reads.)
    public var blocksLocal: Bool

    /// What `blocksLocal` refuses: any address with one of these in it.
    static let localAddresses: [String] = ["://localhost", ".localhost/", ".localhost:", "://127.", "://10.", "://192.168.", "://169.254.",
                                           "://0.0.0.0", "://0/", "://[", ".local/", ".local:", ".internal/", ".internal:", ".lan/", ".lan:"]
        + (16...31).map { "://172.\($0)." } + (64...127).map { "://100.\($0)." }

    public init(executable: String, profile: URL, headless: Bool = true, downloads: URL? = nil,
                width: Int = 1280, height: Int = 900, extra: [String] = [], logFile: String? = nil, blocksLocal: Bool = false) {
        self.executable = executable
        self.profile = profile
        self.headless = headless
        self.downloads = downloads
        self.width = width
        self.height = height
        self.extra = extra
        self.logFile = logFile
        self.blocksLocal = blocksLocal
    }

    /// "Continue where you left off", with which Chrome keeps the cookies sites give for "this session" when it closes.
    /// Many sign-ins are those, and Murmur's browser closes between tasks. It's a switch and not only the setting
    /// (`prepare(profile:)`) because on a Mac Chrome guards that setting, and drops one it didn't write itself.
    static let keepsSessions = "--restore-last-session"

    /// The switches the browser is started with.
    public var arguments: [String] {
        var out = [
            "--remote-debugging-pipe",
            "--user-data-dir=\(profile.path)",
            "--no-first-run",
            "--no-default-browser-check",
            "--window-size=\(width),\(height)",
            // No "Restore pages?" bubble after a run that was stopped, no offers to translate, sync or sign in to
            // the browser itself, and no reaching out to component servers for a browser that lives for a task.
            "--hide-crash-restore-bubble",
            BrowserLaunch.keepsSessions,
            "--disable-features=Translate,MediaRouter,OptimizationHints,DialMediaRouteProvider",
            "--disable-sync",
            "--disable-component-update",
            "--disable-background-timer-throttling",
            "--disable-backgrounding-occluded-windows",
            "--disable-renderer-backgrounding",
        ]
        #if os(macOS)
        // Chrome for Testing is signed ad hoc, so the Keychain would ask about its cookie key again with every new
        // build. With this the key isn't in the Keychain at all: nobody is ever asked, and what protects the
        // profile's cookies is that the folder is yours alone (as with any browser profile on an unlocked Mac).
        out.append("--use-mock-keychain")
        #endif
        // With no window there's no first tab either: every tab is one a task opened.
        if headless { out += ["--headless=new", "--no-startup-window"] }
        out += extra
        if !headless { out.append("about:blank") }
        return out
    }
}

/// One tab.
public struct BrowserTab: Equatable, Sendable {
    public let id: String
    public var url: String
    public var title: String
}

/// A dialog a page put up (alert, confirm, prompt, "leave this page?"), and what was done with it.
public struct PageDialog: Equatable, Sendable {
    public let kind: String
    public let message: String
    public let accepted: Bool
}

/// A file a page downloaded.
public struct PageDownload: Equatable, Sendable {
    public let url: String
    public let file: URL
    public var finished: Bool
}

/// Where a tab's page was when a task was about to act on it, to tell afterwards whether the action went anywhere.
public struct PageMark: Sendable {
    let changes: Int
}

/// The running browser: one Chromium on one profile. Tasks don't share tabs: each works in its own `BrowserWorkspace`.
public final class BackgroundBrowser: @unchecked Sendable {
    public let launch: BrowserLaunch
    fileprivate let connection: BrowserConnection
    private let lock = NSLock()
    private var state = State()
    public var log: @Sendable (String) -> Void = { _ in }
    /// Called when the last tab has closed (in a window: you closed it).
    public var onNoTabs: (@Sendable () -> Void)?
    /// Called once when the browser has gone, however it went.
    public var onGone: (@Sendable () -> Void)? {
        get { connection.onGone }
        set { connection.onGone = newValue }
    }

    fileprivate struct Tab {
        var id: String
        var session: String
        var url: String
        var title: String
        /// The workspace it belongs to; nil for a tab nobody here opened (the window you browse in).
        var owner: String?
        var opener: String?
        var mainFrame: String?
        /// Lifecycle marks seen for each load of the main frame ("load", "networkIdle"…), by loader.
        var marks: [String: Set<String>] = [:]
        var domReadyAt: Date?
        var loading = false
        var ready = false
        var crashed = false
        /// Made by the browser's own housekeeping here (not a task's, not a stray).
        var kept = false
        /// Murmur's own place to run scripts in this page: the page's scripts can't reach into it, so they can't
        /// change what Murmur's scripts see or say. Gone with each new page.
        var world: Int?
    }

    fileprivate struct Space {
        var order: [String] = []
        var active: String?
        var dialogs: [PageDialog] = []
        var downloads: [String: PageDownload] = [:]
        var folder: URL?
        /// Counts what its tabs did that an action could have caused: a page change, a new tab.
        var changes = 0
    }

    fileprivate struct State {
        var tabs: [String: Tab] = [:]
        var spaces: [String: Space] = [:]
        var downloadOwner: [String: String] = [:]
        /// Tabs being made for someone right now (their "attached" can come before the answer that says whose).
        var expected = 0
        var names: [String: String] = [:]
        var everHadTab = false
        var closed = false
    }

    fileprivate func with<T>(_ body: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&state)
    }

    // MARK: starting and stopping

    private init(launch: BrowserLaunch, connection: BrowserConnection) {
        self.launch = launch
        self.connection = connection
    }

    /// Starts the browser and waits until it answers.
    public static func start(_ launch: BrowserLaunch, log: @escaping @Sendable (String) -> Void = { _ in }) async throws -> BackgroundBrowser {
        try FileManager.default.createDirectory(at: launch.profile, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        if let downloads = launch.downloads {
            // What an earlier run left there half-done or unclaimed goes.
            try? FileManager.default.removeItem(at: downloads)
            try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        }
        Self.prepare(profile: launch.profile)
        guard FileManager.default.isExecutableFile(atPath: launch.executable) else {
            throw BrowserFailure.launch("there's no browser at \(launch.executable)")
        }
        let pipe = try BrowserPipe(executable: launch.executable, arguments: launch.arguments, logFile: launch.logFile)
        let connection = BrowserConnection(pipe: pipe)
        let browser = BackgroundBrowser(launch: launch, connection: connection)
        browser.log = log
        _ = connection.listen { [weak browser] event in browser?.heard(event) }
        do {
            let version = try await connection.send("Browser.getVersion", timeout: 20)
            log("browser: started \(version.string("product") ?? "a browser") (\(launch.headless ? "no window" : "with a window"), process \(connection.processID))")
            // Pages only (not the browser's own workers), and each new one held until it's been made ready (`prepare`):
            // a pop-up let run before that can leave the page that opened it waiting for ever.
            let pages: [[String: Any]] = [["type": "page"]]
            _ = try await connection.send("Target.setDiscoverTargets", ["discover": true, "filter": pages])
            _ = try await connection.send("Target.setAutoAttach",
                                          ["autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true, "filter": pages])
            if let downloads = launch.downloads {
                _ = try? await connection.send("Browser.setDownloadBehavior", [
                    "behavior": "allowAndName", "downloadPath": downloads.path, "eventsEnabled": true,
                ])
            } else if launch.headless {
                _ = try? await connection.send("Browser.setDownloadBehavior", ["behavior": "deny", "eventsEnabled": true])
            }
        } catch {
            connection.closeNow()
            throw error
        }
        return browser
    }

    /// A new profile starts with the browser's own password saving and form filling off: Murmur's browser keeps the
    /// sign-ins sites give it (cookies), never the passwords you type.
    static func prepare(profile: URL) {
        let folder = profile.appendingPathComponent("Default")
        let file = folder.appendingPathComponent("Preferences")
        guard !FileManager.default.fileExists(atPath: file.path) else { return }
        let start: [String: Any] = [
            "credentials_enable_service": false,
            "credentials_enable_autosignin": false,
            "profile": ["password_manager_enabled": false, "password_manager_leak_detection": false],
            "autofill": ["credit_card_enabled": false, "profile_enabled": false],
            "browser": ["check_default_browser": false],
            // "Continue where you left off": the one setting with which Chrome keeps the cookies sites give for
            // "this session" when it closes. Many sign-ins are those, and Murmur's browser closes between tasks.
            "session": ["restore_on_startup": 1],
        ]
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let data = try? JSONSerialization.data(withJSONObject: start) { try? data.write(to: file) }
    }

    public var isRunning: Bool { connection.isAlive && !with { $0.closed } }
    public var processID: Int32 { connection.processID }

    /// Closes the browser, which writes its cookies down first.
    public func close() async {
        guard !with({ state in
            let was = state.closed
            state.closed = true
            return was
        }) else { return }
        await connection.close()
        log("browser: closed")
    }

    /// A task's own set of tabs in this browser. The same name gives the same workspace.
    public func workspace(_ name: String, downloads: URL? = nil) -> BrowserWorkspace {
        with { state in
            if state.spaces[name] == nil { state.spaces[name] = Space() }
            if let downloads { state.spaces[name]?.folder = downloads }
        }
        return BrowserWorkspace(name: name, browser: self)
    }

    /// Every tab the browser has open, whoever opened it.
    public var allTabs: [BrowserTab] {
        with { state in state.tabs.values.map { BrowserTab(id: $0.id, url: $0.url, title: $0.title) } }
    }

    // MARK: what the browser says

    private func tabID(session: String?, _ state: State) -> String? {
        guard let session else { return nil }
        return state.tabs.values.first { $0.session == session }?.id
    }

    private func heard(_ event: BrowserEvent) {
        switch event.method {
        case "Target.attachedToTarget":
            guard let info = event.params["targetInfo"] as? [String: Any], info["type"] as? String == "page",
                  let id = info["targetId"] as? String, let session = event.params["sessionId"] as? String else { return }
            let fresh = with { state -> Bool in
                guard state.tabs[id] == nil else { return false }
                var tab = Tab(id: id, session: session, url: (info["url"] as? String) ?? "",
                              title: (info["title"] as? String) ?? "")
                tab.opener = info["openerId"] as? String
                // A tab a page opened (a link in a new tab, a pop-up) belongs to the task whose page opened it,
                // and is where that task is now.
                if let opener = tab.opener, let owner = state.tabs[opener]?.owner {
                    tab.owner = owner
                    state.spaces[owner]?.order.append(id)
                    state.spaces[owner]?.active = id
                    state.spaces[owner]?.changes += 1
                }
                state.tabs[id] = tab
                state.everHadTab = true
                return true
            }
            guard fresh else { return }
            // A tab a task's page opened is made ready at once. Any other is either one being made for someone right
            // now (who makes it ready when the browser says which it is) or one the browser brought back from last
            // time (it keeps its session, so that sign-ins "for this session" last): those are held, never let load,
            // and closed once nobody is in the middle of making a tab.
            if with({ $0.tabs[id]?.owner != nil }) {
                Task { await self.prepare(id, session) }
            } else {
                Task { await self.sweep() }
            }
        case "Target.targetInfoChanged":
            guard let info = event.params["targetInfo"] as? [String: Any], let id = info["targetId"] as? String else { return }
            with { state in
                guard var tab = state.tabs[id] else { return }
                tab.url = (info["url"] as? String) ?? tab.url
                tab.title = (info["title"] as? String) ?? tab.title
                state.tabs[id] = tab
            }
        case "Target.targetDestroyed", "Target.detachedFromTarget":
            let none = with { state -> Bool in
                guard let id = (event.params["targetId"] as? String) ?? tabID(session: event.params["sessionId"] as? String, state),
                      let tab = state.tabs[id] else { return false }
                state.tabs[id] = nil
                if let owner = tab.owner, var space = state.spaces[owner] {
                    space.order.removeAll { $0 == id }
                    if space.active == id { space.active = space.order.last }
                    space.changes += 1
                    state.spaces[owner] = space
                }
                return state.tabs.isEmpty && state.everHadTab && !state.closed
            }
            if none { onNoTabs?() }
        case "Target.targetCrashed", "Inspector.targetCrashed":
            with { state in
                guard let id = (event.params["targetId"] as? String) ?? tabID(session: event.session, state) else { return }
                state.tabs[id]?.crashed = true
                state.tabs[id]?.world = nil
            }
        case "Page.lifecycleEvent":
            guard let name = event.params["name"] as? String, let loader = event.params["loaderId"] as? String,
                  let frame = event.params["frameId"] as? String else { return }
            with { state in
                guard let id = tabID(session: event.session, state), var tab = state.tabs[id],
                      tab.mainFrame == nil || tab.mainFrame == frame else { return }
                tab.marks[loader, default: []].insert(name)
                if name == "DOMContentLoaded" { tab.domReadyAt = Date() }
                if name == "init" { tab.domReadyAt = nil }
                state.tabs[id] = tab
            }
        case "Page.frameNavigated", "Page.navigatedWithinDocument":
            let frameID: String?
            if event.method == "Page.frameNavigated" {
                guard let frame = event.params["frame"] as? [String: Any], frame["parentId"] == nil else { return }
                frameID = frame["id"] as? String
            } else {
                frameID = event.params["frameId"] as? String
            }
            with { state in
                guard let id = tabID(session: event.session, state), var tab = state.tabs[id] else { return }
                if event.method == "Page.frameNavigated" {
                    tab.mainFrame = frameID
                    tab.crashed = false
                    tab.world = nil
                    if let frame = event.params["frame"] as? [String: Any] { tab.url = (frame["url"] as? String) ?? tab.url }
                } else {
                    guard tab.mainFrame == nil || tab.mainFrame == frameID else { return }
                    tab.url = (event.params["url"] as? String) ?? tab.url
                }
                state.tabs[id] = tab
                if let owner = tab.owner { state.spaces[owner]?.changes += 1 }
            }
        case "Page.frameStartedLoading", "Page.frameStoppedLoading":
            guard let frame = event.params["frameId"] as? String else { return }
            with { state in
                guard let id = tabID(session: event.session, state), var tab = state.tabs[id],
                      tab.mainFrame == nil || tab.mainFrame == frame else { return }
                tab.loading = event.method == "Page.frameStartedLoading"
                state.tabs[id] = tab
                if tab.loading, let owner = tab.owner { state.spaces[owner]?.changes += 1 }
            }
        case "Fetch.requestPaused":
            // Only addresses on this computer or its network are stopped (the patterns asked for): refused.
            guard let session = event.session, let request = event.params["requestId"] as? String else { return }
            connection.post("Fetch.failRequest", ["requestId": request, "errorReason": "BlockedByClient"], session: session)
        case "Page.javascriptDialogOpening":
            guard let session = event.session else { return }
            let kind = (event.params["type"] as? String) ?? "alert"
            let message = (event.params["message"] as? String) ?? ""
            // A page waits for its dialog, and so would everything asked of it. An alert is read and closed; leaving
            // a page is allowed; a question (confirm, prompt) is answered "no": the task hears of it and decides.
            // In a window that's yours, the dialog is yours to answer.
            let owner = with { state in tabID(session: session, state).flatMap { state.tabs[$0]?.owner } }
            guard let owner else { return }
            let accept = kind == "alert" || kind == "beforeunload"
            with { state in
                state.spaces[owner]?.dialogs.append(PageDialog(kind: kind, message: String(message.prefix(500)), accepted: accept))
                if (state.spaces[owner]?.dialogs.count ?? 0) > 20 { state.spaces[owner]?.dialogs.removeFirst() }
            }
            log("browser: a page asked (\(kind), \(message.count) characters) → \(accept ? "closed" : "answered no")")
            Task { _ = try? await self.connection.send("Page.handleJavaScriptDialog", ["accept": accept], session: session) }
        case "Browser.downloadWillBegin":
            guard let guid = event.params["guid"] as? String, let folder = launch.downloads else { return }
            let name = Self.safeName((event.params["suggestedFilename"] as? String) ?? "download")
            let frame = event.params["frameId"] as? String
            with { state in
                // Whose download: the task whose page asked for it; a frame inside a page can't be told, so then
                // the only task there is, if there's one.
                let owner = state.tabs.values.first { $0.mainFrame == frame && frame != nil }?.owner
                    ?? (state.spaces.count == 1 ? state.spaces.keys.first : nil)
                state.names[guid] = name
                guard let owner else { return }
                state.downloadOwner[guid] = owner
                state.spaces[owner]?.downloads[guid] = PageDownload(url: (event.params["url"] as? String) ?? "",
                                                                    file: folder.appendingPathComponent(guid), finished: false)
            }
        case "Browser.downloadProgress":
            guard let guid = event.params["guid"] as? String, event.params["state"] as? String == "completed",
                  let folder = launch.downloads else { return }
            // Saved under its number; given its own name now it's whole (a second "report.pdf" doesn't replace the first).
            let (name, owner, into) = with { state -> (String, String?, URL?) in
                let owner = state.downloadOwner[guid]
                return (state.names[guid] ?? "download", owner, owner.flatMap { state.spaces[$0]?.folder })
            }
            let home = into ?? folder
            try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            var target = home.appendingPathComponent(name)
            var n = 2
            while FileManager.default.fileExists(atPath: target.path) {
                let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
                target = home.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
                n += 1
            }
            try? FileManager.default.moveItem(at: folder.appendingPathComponent(guid), to: target)
            with { state in
                guard let owner, let url = state.spaces[owner]?.downloads[guid]?.url else { return }
                state.spaces[owner]?.downloads[guid] = PageDownload(url: url, file: target, finished: true)
            }
            log("browser: downloaded \(target.lastPathComponent)")
        default:
            break
        }
    }

    /// A file name with nothing in it that could leave the downloads folder.
    static func safeName(_ suggested: String) -> String {
        let last = (suggested.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
        let clean = last.filter { !$0.isNewline && $0 != "/" && $0 != ":" && $0 != "\0" }
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return clean.isEmpty ? "download" : String(clean.prefix(120))
    }

    /// A new tab is made ready to be watched: its loads, its dialogs.
    /// Closes the tabs nobody asked for, when nobody is in the middle of making one.
    private func sweep() async {
        try? await Task.sleep(nanoseconds: 300_000_000)
        let strays = with { state -> [String] in
            guard state.expected == 0 else { return [] }
            return state.tabs.values.filter { $0.owner == nil && !$0.kept && !$0.ready }.map(\.id)
        }
        for id in strays { _ = try? await connection.send("Target.closeTarget", ["targetId": id]) }
    }

    /// A new tab is held by the browser until it's told to run, and answers nothing before that. So what it must
    /// hear before its page starts is sent ahead, then it's let run, and it's used only once it has answered: a page
    /// told to go somewhere while these are still on their way can crash.
    fileprivate func prepare(_ id: String, _ session: String) async {
        connection.post("Page.enable", session: session)
        connection.post("Page.setLifecycleEventsEnabled", ["enabled": true], session: session)
        if launch.blocksLocal {
            // Requests to such addresses stop here and are refused ("Fetch.requestPaused", below): pages, what's in
            // them, and where a redirect leads.
            connection.post("Fetch.enable", ["patterns": BrowserLaunch.localAddresses.map { ["urlPattern": "*" + $0 + "*"] }], session: session)
        }
        // The page is the size asked for whatever the window's own, and counts as in front even when another tab is
        // (a page that thinks it's hidden doesn't answer the mouse or draw): tasks work side by side.
        connection.post("Emulation.setDeviceMetricsOverride", [
            "width": launch.width, "height": launch.height, "deviceScaleFactor": 1, "mobile": false,
        ], session: session)
        connection.post("Emulation.setFocusEmulationEnabled", ["enabled": true], session: session)
        _ = try? await connection.send("Runtime.runIfWaitingForDebugger", session: session)
        _ = try? await connection.send("Emulation.setFocusEmulationEnabled", ["enabled": true], session: session)
        if let tree = try? await connection.send("Page.getFrameTree", session: session),
           let frame = (tree.object("frameTree")?["frame"]) as? [String: Any] {
            with { state in
                guard var tab = state.tabs[id] else { return }
                tab.mainFrame = frame["id"] as? String
                if let url = frame["url"] as? String, !url.isEmpty { tab.url = url }
                state.tabs[id] = tab
            }
        }
        with { $0.tabs[id]?.ready = true }
    }

    fileprivate func ready(_ id: String) async throws -> Tab {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            guard connection.isAlive else { throw BrowserFailure.gone }
            if let tab = with({ $0.tabs[id] }), tab.ready { return tab }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        throw BrowserFailure.timeout("a new tab")
    }

    // MARK: what the profile holds

    /// The sites this profile holds cookies for: what "signed in to" can mean from outside.
    public func sitesWithCookies() async -> [String] {
        guard let reply = try? await connection.send("Storage.getCookies"),
              let cookies = reply["cookies"] as? [[String: Any]] else { return [] }
        var sites = Set<String>()
        for cookie in cookies {
            guard let domain = cookie["domain"] as? String else { continue }
            sites.insert(Self.site(of: domain))
        }
        return sites.sorted()
    }

    /// "accounts.google.com" and ".google.com" are google.com; "bbc.co.uk" stays whole; an address of numbers is itself.
    public static func site(of domain: String) -> String {
        let host = domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let parts = host.split(separator: ".").map(String.init)
        guard parts.count > 2, !parts.allSatisfy({ Int($0) != nil }), !host.contains(":") else { return host }
        let second = parts[parts.count - 2]
        let short = ["co", "com", "org", "net", "gov", "ac", "edu", "nic", "res", "gen", "ind", "firm"].contains(second)
            && parts[parts.count - 1].count == 2
        return parts.suffix(short ? 3 : 2).joined(separator: ".")
    }

    /// Forgets what a site left in this profile: signed out of it, for good. Its cookies, on every address of the
    /// site; and what its pages stored, at the addresses its cookies name and any page of it that's open (plus
    /// `origins`, for an address known some other way).
    public func forget(site: String, origins more: [String] = []) async {
        guard let reply = try? await connection.send("Storage.getCookies"),
              let cookies = reply["cookies"] as? [[String: Any]] else { return }
        var kept: [[String: Any]] = []
        var hosts = Set([site, "www." + site])
        for cookie in cookies {
            guard let domain = cookie["domain"] as? String else { continue }
            if Self.site(of: domain) == site {
                hosts.insert(domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")))
            } else {
                kept.append(cookie)
            }
        }
        // The browser has no "forget this site's cookies" for a whole profile: clear them all and put the others back.
        guard (try? await connection.send("Storage.clearCookies")) != nil else { return }
        if !kept.isEmpty { _ = try? await connection.send("Storage.setCookies", ["cookies": kept]) }
        var origins = Set(hosts.flatMap { ["https://" + $0, "http://" + $0] }).union(more)
        // A site's stored data is cleared through a page (the browser itself refuses): any tab, or one made for it.
        var through = with { $0.tabs.values.first { $0.ready }?.session }
        var made: String?
        if through == nil {
            with { $0.expected += 1 }
            if let target = (try? await connection.send("Target.createTarget", ["url": "about:blank"]))?.string("targetId") {
                made = target
                let deadline = Date().addingTimeInterval(5)
                while with({ $0.tabs[target] == nil }), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
                if let session = with({ state -> String? in
                    state.tabs[target]?.kept = true
                    return state.tabs[target]?.session
                }) {
                    await prepare(target, session)
                    through = session
                }
            }
            with { $0.expected -= 1 }
        }
        // A page of that site that's open now says exactly where its data is kept (a port that isn't the usual one).
        // And the page keeps its own copy of what it stored while it's open: emptied there too.
        for tab in with({ Array($0.tabs.values) }) {
            guard let parts = URLComponents(string: tab.url), let scheme = parts.scheme, let host = parts.host,
                  Self.site(of: host) == site else { continue }
            origins.insert(scheme + "://" + host + (parts.port.map { ":\($0)" } ?? ""))
            _ = try? await connection.send("Runtime.evaluate", [
                "expression": "try { localStorage.clear(); sessionStorage.clear() } catch (e) {}; 'ok'",
            ], session: tab.session, timeout: 5)
        }
        for origin in origins {
            _ = try? await connection.send("Storage.clearDataForOrigin", ["origin": origin, "storageTypes": "all"], session: through)
        }
        if let made { _ = try? await connection.send("Target.closeTarget", ["targetId": made]) }
        log("browser: forgot \(site)")
    }
}

/// A task's own tabs in Murmur's browser: what it has open, which one it's on, and everything it does to a page.
public final class BrowserWorkspace: @unchecked Sendable {
    public let name: String
    public let browser: BackgroundBrowser
    private var connection: BrowserConnection { browser.connection }

    fileprivate init(name: String, browser: BackgroundBrowser) {
        self.name = name
        self.browser = browser
    }

    private func space<T>(_ body: (inout BackgroundBrowser.Space, inout BackgroundBrowser.State) -> T) -> T {
        browser.with { state in
            var space = state.spaces[name] ?? BackgroundBrowser.Space()
            defer { state.spaces[name] = space }
            return body(&space, &state)
        }
    }

    // MARK: tabs

    public var tabs: [BrowserTab] {
        browser.with { state in
            (state.spaces[name]?.order ?? []).compactMap { id in state.tabs[id].map { BrowserTab(id: $0.id, url: $0.url, title: $0.title) } }
        }
    }

    public var activeTab: BrowserTab? {
        browser.with { state in
            state.spaces[name]?.active.flatMap { state.tabs[$0] }.map { BrowserTab(id: $0.id, url: $0.url, title: $0.title) }
        }
    }

    /// The number (from 1) of the tab the task is on.
    public var activeNumber: Int? {
        browser.with { state in
            guard let space = state.spaces[name], let active = space.active else { return nil }
            return space.order.firstIndex(of: active).map { $0 + 1 }
        }
    }

    /// The tab the task is on, made if there's none.
    private func current() async throws -> BackgroundBrowser.Tab {
        guard browser.isRunning else { throw BrowserFailure.gone }
        if let id = browser.with({ $0.spaces[name]?.active }) {
            let tab = try await browser.ready(id)
            if tab.crashed { throw BrowserFailure.refused("The page crashed. Open it again.") }
            return tab
        }
        return try await newTab()
    }

    @discardableResult
    private func newTab() async throws -> BackgroundBrowser.Tab {
        guard browser.isRunning else { throw BrowserFailure.gone }
        browser.with { $0.expected += 1 }
        defer { browser.with { $0.expected -= 1 } }
        let made = try await connection.send("Target.createTarget", ["url": "about:blank", "newWindow": true])
        guard let id = made.string("targetId") else { throw BrowserFailure.refused("the browser made no tab") }
        // Its "attached" may have come before this answer or come after: wait for it, then it's this task's.
        let deadline = Date().addingTimeInterval(10)
        while browser.with({ $0.tabs[id] == nil }), Date() < deadline, connection.isAlive {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let session = browser.with { state -> String? in
            guard state.tabs[id] != nil else { return nil }
            state.tabs[id]?.owner = name
            var space = state.spaces[name] ?? BackgroundBrowser.Space()
            if !space.order.contains(id) { space.order.append(id) }
            space.active = id
            state.spaces[name] = space
            return state.tabs[id]?.session
        }
        guard let session else { throw BrowserFailure.timeout("a new tab") }
        await browser.prepare(id, session)
        return try await browser.ready(id)
    }

    /// Goes to another tab, by its place in `tabs` (from 1).
    @discardableResult
    public func switchTab(_ number: Int) async throws -> BrowserTab {
        let id = browser.with { state -> String? in
            guard let order = state.spaces[name]?.order, number >= 1, number <= order.count else { return nil }
            state.spaces[name]?.active = order[number - 1]
            return order[number - 1]
        }
        guard let id else { throw BrowserFailure.refused("There's no tab \(number): \(tabs.count) open.") }
        let tab = try await browser.ready(id)
        return BrowserTab(id: tab.id, url: tab.url, title: tab.title)
    }

    /// Closes a tab, by its place in `tabs` (from 1); the one the task is on when none is given.
    public func closeTab(_ number: Int? = nil) async throws {
        let id = browser.with { state -> String? in
            guard let space = state.spaces[name] else { return nil }
            if let number { return number >= 1 && number <= space.order.count ? space.order[number - 1] : nil }
            return space.active
        }
        guard let id else { return }
        _ = try await connection.send("Target.closeTarget", ["targetId": id])
        let deadline = Date().addingTimeInterval(3)
        while browser.with({ $0.tabs[id] != nil }), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    /// Closes every tab the task had open: it's done.
    public func close() async {
        let ids = browser.with { $0.spaces[name]?.order ?? [] }
        for id in ids { _ = try? await connection.send("Target.closeTarget", ["targetId": id]) }
        browser.with { $0.spaces[name] = nil }
    }

    // MARK: going places

    /// Opens `url` (in the tab the task is on, or a new one) and waits for the page to settle. The page's address
    /// and title once it has (a site can send you elsewhere).
    @discardableResult
    public func open(_ url: String, newTab inNewTab: Bool = false, timeout: Double = 30) async throws -> BrowserTab {
        let tab = inNewTab ? try await newTab() : try await current()
        browser.with { $0.tabs[tab.id]?.marks = [:] }
        let reply: BrowserReply
        do {
            reply = try await connection.send("Page.navigate", ["url": url], session: tab.session, timeout: timeout)
        } catch BrowserFailure.timeout {
            throw BrowserFailure.refused("The page didn't open (the site didn't answer in \(Int(timeout)) seconds): \(url)")
        }
        if let problem = reply.string("errorText"), !problem.isEmpty {
            // A download in place of a page isn't a failure of the page.
            if problem.contains("ERR_ABORTED"), !downloads.isEmpty {
                return BrowserTab(id: tab.id, url: tab.url, title: tab.title)
            }
            throw BrowserFailure.refused("The page didn't open (\(Self.plain(problem))): \(url)")
        }
        await settled(tab.id, loader: reply.string("loaderId"), timeout: timeout)
        return try await page(tab.id)
    }

    /// Chromium's error names, said plainly.
    static func plain(_ error: String) -> String {
        switch error {
        case let e where e.contains("NAME_NOT_RESOLVED"): return "no such site, or no internet"
        case let e where e.contains("INTERNET_DISCONNECTED"): return "no internet"
        case let e where e.contains("CONNECTION_REFUSED"): return "the site refused the connection"
        case let e where e.contains("TIMED_OUT"): return "the site didn't answer"
        case let e where e.contains("CERT"): return "the site's certificate isn't valid"
        case let e where e.contains("ABORTED"): return "it was stopped"
        default: return error.replacingOccurrences(of: "net::", with: "")
        }
    }

    /// Waits until the page in a tab has loaded and gone quiet: its "load" (or five seconds after its content was
    /// there, for a page that never finishes loading), then no network for half a second or two seconds more,
    /// whichever comes first. With no `loader` (a click that may or may not go somewhere), any load that's under way.
    private func settled(_ id: String, loader: String?, timeout: Double) async {
        let deadline = Date().addingTimeInterval(timeout)
        var loadedAt: Date?
        while Date() < deadline, connection.isAlive {
            let seen = browser.with { state -> (marks: Set<String>, loading: Bool, dom: Date?)? in
                guard let tab = state.tabs[id] else { return nil }
                if let loader { return (tab.marks[loader] ?? [], tab.loading, tab.domReadyAt) }
                return (tab.marks.values.reduce(into: Set<String>()) { $0.formUnion($1) }, tab.loading, tab.domReadyAt)
            }
            guard let seen else { return }
            let stuck = seen.dom.map { Date().timeIntervalSince($0) >= 5 } ?? false
            let loaded = seen.marks.contains("load") || (loader == nil && !seen.loading) || stuck
            if loaded {
                if loadedAt == nil { loadedAt = Date() }
                if seen.marks.contains("networkIdle") || Date().timeIntervalSince(loadedAt!) >= 2 || stuck { return }
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Taken before something that may send the tab somewhere (a click, Enter); `settle(since:)` after it.
    public func mark() -> PageMark {
        browser.with { state in
            if let active = state.spaces[name]?.active { state.tabs[active]?.marks = [:] }
            return PageMark(changes: state.spaces[name]?.changes ?? 0)
        }
    }

    /// After an action: waits a moment to see whether it went anywhere (a new page, a new tab), and if so for
    /// that page to settle. Whether it went somewhere.
    @discardableResult
    public func settle(since mark: PageMark, timeout: Double = 20) async -> Bool {
        // A page takes a moment to start going anywhere.
        let look = Date().addingTimeInterval(0.7)
        var went = false
        while Date() < look, connection.isAlive {
            if browser.with({ ($0.spaces[name]?.changes ?? 0) != mark.changes }) { went = true; break }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        guard went, let now = browser.with({ $0.spaces[name]?.active }) else { return false }
        _ = try? await browser.ready(now)
        // Give a load that's about to start the time to start, so "not loading" isn't read as "done".
        try? await Task.sleep(nanoseconds: 150_000_000)
        await settled(now, loader: nil, timeout: timeout)
        return true
    }

    /// The page the task is on: its address and title as they are now.
    public func page() async throws -> BrowserTab {
        try await page(try await current().id)
    }

    private func page(_ id: String) async throws -> BrowserTab {
        guard let tab = browser.with({ $0.tabs[id] }) else { throw BrowserFailure.refused("That tab has closed.") }
        let title = (try? await evaluate("document.title", in: tab)) ?? tab.title
        // The address is the browser's own record of where the tab is, never what a page says of itself.
        let url = browser.with { $0.tabs[id]?.url } ?? tab.url
        browser.with { $0.tabs[id]?.title = title }
        return BrowserTab(id: id, url: url, title: title)
    }

    /// Murmur's own script world in a tab's page, made when first needed.
    private func world(in tab: BackgroundBrowser.Tab) async throws -> Int {
        if let have = browser.with({ $0.tabs[tab.id]?.world }) { return have }
        let frame = browser.with { $0.tabs[tab.id]?.mainFrame } ?? tab.id
        let made = try await connection.send("Page.createIsolatedWorld", ["frameId": frame, "worldName": "murmur"],
                                             session: tab.session, timeout: 10)
        guard let id = made["executionContextId"] as? Int else { throw BrowserFailure.refused("the page gave no place to run in") }
        browser.with { $0.tabs[tab.id]?.world = id }
        return id
    }

    /// Back one page in the tab's history. False when there's nowhere to go back to.
    @discardableResult
    public func back() async throws -> Bool {
        let tab = try await current()
        let history = try await connection.send("Page.getNavigationHistory", session: tab.session)
        guard let index = history["currentIndex"] as? Int, index > 0,
              let entries = history["entries"] as? [[String: Any]], let entry = entries[index - 1]["id"] as? Int else { return false }
        let before = mark()
        _ = try await connection.send("Page.navigateToHistoryEntry", ["entryId": entry], session: tab.session)
        await settle(since: before)
        return true
    }

    // MARK: in the page

    /// Runs JavaScript on the page the task is on and gives back what it comes to, as text. It runs in a world of
    /// Murmur's own: the same page, its text and controls, but none of the page's own scripts or what they changed.
    public func evaluate(_ script: String, timeout: Double = 20) async throws -> String {
        try await evaluate(script, in: try await current(), timeout: timeout)
    }

    private func evaluate(_ script: String, in tab: BackgroundBrowser.Tab, timeout: Double = 20) async throws -> String {
        var last: Error = BrowserFailure.timeout("the page")
        // A page that's just going somewhere has no place to run anything for a moment: once more, when it has.
        for attempt in 0..<3 {
            do {
                let world = try await world(in: tab)
                let reply = try await connection.send("Runtime.evaluate", [
                    "expression": script, "returnByValue": true, "awaitPromise": true, "userGesture": true,
                    "timeout": Int(timeout * 1000), "contextId": world,
                ], session: tab.session, timeout: timeout + 5)
                if let details = reply.object("exceptionDetails") {
                    let exception = details["exception"] as? [String: Any]
                    let text = (exception?["description"] as? String) ?? (details["text"] as? String) ?? "the page's script failed"
                    throw BrowserFailure.refused(String(text.prefix(400)))
                }
                guard let result = reply.object("result") else { return "" }
                if let text = result["value"] as? String { return text }
                if let value = result["value"] {
                    if let number = value as? NSNumber { return number.stringValue }
                    if let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
                       let text = String(data: data, encoding: .utf8) { return text }
                }
                return result["type"] as? String == "undefined" ? "" : ((result["description"] as? String) ?? "")
            } catch let failure as BrowserFailure {
                last = failure
                guard case .refused(let why) = failure, attempt < 2,
                      why.contains("context") || why.contains("navigat") || why.contains("Inspected target")
                        || why.contains("No frame") else { throw failure }
                browser.with { $0.tabs[tab.id]?.world = nil }
                try? await Task.sleep(nanoseconds: 300_000_000)
                await settled(tab.id, loader: nil, timeout: 10)
            }
        }
        throw last
    }

    /// A real click at a point of the page's view (as the mouse would: the page can't tell it from yours).
    public func click(x: Double, y: Double) async throws {
        let tab = try await current()
        for (kind, buttons) in [("mouseMoved", 0), ("mousePressed", 1), ("mouseReleased", 0)] {
            var params: [String: Any] = ["type": kind, "x": x, "y": y, "buttons": buttons]
            if kind != "mouseMoved" {
                params["button"] = "left"
                params["clickCount"] = 1
            }
            _ = try await connection.send("Input.dispatchMouseEvent", params, session: tab.session)
        }
    }

    /// Types into whatever has the keyboard, as typing would.
    public func type(_ text: String) async throws {
        let tab = try await current()
        _ = try await connection.send("Input.insertText", ["text": text], session: tab.session)
    }

    /// Keys with a name: enter, tab, escape, backspace, delete, space, the arrows, home, end, page up and down.
    static let keys: [String: (key: String, code: String, number: Int, text: String?)] = [
        "enter": ("Enter", "Enter", 13, "\r"), "return": ("Enter", "Enter", 13, "\r"),
        "tab": ("Tab", "Tab", 9, nil), "escape": ("Escape", "Escape", 27, nil), "esc": ("Escape", "Escape", 27, nil),
        "backspace": ("Backspace", "Backspace", 8, nil), "delete": ("Delete", "Delete", 46, nil),
        "space": (" ", "Space", 32, " "),
        "up": ("ArrowUp", "ArrowUp", 38, nil), "down": ("ArrowDown", "ArrowDown", 40, nil),
        "left": ("ArrowLeft", "ArrowLeft", 37, nil), "right": ("ArrowRight", "ArrowRight", 39, nil),
        "home": ("Home", "Home", 36, nil), "end": ("End", "End", 35, nil),
        "pageup": ("PageUp", "PageUp", 33, nil), "pagedown": ("PageDown", "PageDown", 34, nil),
    ]

    /// Presses a named key. False for a key that has no name here.
    @discardableResult
    public func press(_ key: String) async throws -> Bool {
        let wanted = key.lowercased().replacingOccurrences(of: " ", with: "")
        guard let key = Self.keys[wanted] else { return false }
        let tab = try await current()
        var down: [String: Any] = ["type": key.text == nil ? "rawKeyDown" : "keyDown", "key": key.key, "code": key.code,
                                   "windowsVirtualKeyCode": key.number, "nativeVirtualKeyCode": key.number]
        if let text = key.text {
            down["text"] = text
            down["unmodifiedText"] = text
        }
        _ = try await connection.send("Input.dispatchKeyEvent", down, session: tab.session)
        _ = try await connection.send("Input.dispatchKeyEvent", [
            "type": "keyUp", "key": key.key, "code": key.code,
            "windowsVirtualKeyCode": key.number, "nativeVirtualKeyCode": key.number,
        ], session: tab.session)
        return true
    }

    /// A picture of the page as it is now (JPEG).
    public func screenshot(quality: Int = 70) async throws -> Data {
        let tab = try await current()
        let reply = try await connection.send("Page.captureScreenshot", ["format": "jpeg", "quality": quality],
                                              session: tab.session, timeout: 30)
        guard let text = reply.string("data"), let data = Data(base64Encoded: text) else {
            throw BrowserFailure.refused("the browser gave no picture")
        }
        return data
    }

    // MARK: what happened meanwhile

    /// Dialogs its pages put up since the last look (and what was done with each).
    public func takeDialogs() -> [PageDialog] {
        browser.with { state in
            let seen = state.spaces[name]?.dialogs ?? []
            state.spaces[name]?.dialogs = []
            return seen
        }
    }

    public var downloads: [PageDownload] { browser.with { Array(($0.spaces[name]?.downloads ?? [:]).values) } }
}
#endif
