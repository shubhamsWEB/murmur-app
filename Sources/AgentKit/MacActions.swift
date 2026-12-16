import AppKit
import Carbon.HIToolbox
import UniformTypeIdentifiers

/// The things Murmur can do on this Mac. Each returns a short result the router (or you) can read.
@MainActor
public enum MacActions {
    // MARK: Apps

    public static func openApp(_ spoken: String) async -> String {
        await openAppReturningApp(spoken).0
    }

    /// Opens an app and returns it too (so a following web search can use it when it's a browser).
    static func openAppReturningApp(_ spoken: String) async -> (String, AppCatalog.App?) {
        guard let app = AppCatalog.shared.resolve(spoken) else {
            return ("No app called \"\(spoken)\" is installed.", nil)
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            _ = try await NSWorkspace.shared.openApplication(at: app.url, configuration: configuration)
            return ("Opened \(app.name).", app)
        } catch {
            return ("Couldn't open \(app.name): \(error.localizedDescription)", nil)
        }
    }

    /// Opens the app, waits until it's in front, and starts a new document (⌘N) when asked, so what's pasted next
    /// lands in it. Returns what happened and whether it's ready for typing.
    static func prepareToWrite(in spoken: String, newDocument: Bool) async -> (String, Bool) {
        let (result, app) = await openAppReturningApp(spoken)
        guard let app else { return (result, false) }
        for _ in 0..<50 {
            let front = NSWorkspace.shared.frontmostApplication
            if front?.bundleIdentifier == app.bundleID || front?.localizedName == app.name { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        try? await Task.sleep(nanoseconds: 500_000_000)   // its window comes up
        if newDocument {
            postKey(CGKeyCode(kVK_ANSI_N), flags: .maskCommand)
            try? await Task.sleep(nanoseconds: 700_000_000)   // the new note or document takes the cursor
        }
        return (result, true)
    }

    static let browserIDs: Set<String> = [
        "com.google.Chrome", "com.apple.Safari", "org.mozilla.firefox", "com.brave.Browser", "com.microsoft.edgemac",
        "company.thebrowser.Browser", "ai.perplexity.comet", "com.operasoftware.Opera", "com.vivaldi.Vivaldi",
    ]

    static func isBrowser(_ app: AppCatalog.App?) -> Bool {
        guard let id = app?.bundleID else { return false }
        return browserIDs.contains(id)
    }

    /// The running app matching a spoken name (running apps first, then installed ones by bundle id).
    static func running(_ spoken: String) -> NSRunningApplication? {
        let key = AppCatalog.key(spoken)
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        if let hit = apps.max(by: { score(key, $0) < score(key, $1) }), score(key, hit) > 0 { return hit }
        if let installed = AppCatalog.shared.resolve(spoken), let id = installed.bundleID {
            return apps.first { $0.bundleIdentifier == id }
        }
        return nil
    }

    private static func score(_ key: String, _ app: NSRunningApplication) -> Int {
        AppCatalog.score(key, AppCatalog.key(app.localizedName ?? ""))
    }

    public static func quitApp(_ spoken: String) -> String {
        guard let app = running(spoken) else { return "\"\(spoken)\" isn't running." }
        let name = app.localizedName ?? spoken
        if app.bundleIdentifier == Bundle.main.bundleIdentifier { return "Murmur won't quit itself from a command." }
        // A normal quit: the app asks about unsaved work, as with ⌘Q.
        return app.terminate() ? "Asked \(name) to quit." : "\(name) didn't accept the quit request."
    }

    public static func hideApp(_ spoken: String) -> String {
        guard let app = running(spoken) else { return "\"\(spoken)\" isn't running." }
        app.hide()
        return "Hid \(app.localizedName ?? spoken)."
    }

    public static func findApps(_ spoken: String) -> String {
        let hits = AppCatalog.shared.matches(spoken, limit: 6)
        return hits.isEmpty ? "No installed app matches \"\(spoken)\"."
            : "Installed apps matching \"\(spoken)\": " + hits.map(\.name).joined(separator: ", ")
    }

    public static func runningApps() -> String {
        let names = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
            .compactMap(\.localizedName)
        return "Running: " + names.joined(separator: ", ")
    }

    // MARK: Files and folders

    public static func openFolder(_ spoken: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let folders: [String: URL] = [
            "downloads": home.appendingPathComponent("Downloads"),
            "documents": home.appendingPathComponent("Documents"),
            "desktop": home.appendingPathComponent("Desktop"),
            "pictures": home.appendingPathComponent("Pictures"),
            "music": home.appendingPathComponent("Music"),
            "movies": home.appendingPathComponent("Movies"),
            "home": home,
            "applications": URL(fileURLWithPath: "/Applications"),
        ]
        let key = AppCatalog.key(spoken).replacingOccurrences(of: "folder", with: "")
        guard let url = folders.first(where: { key.contains($0.key) })?.value else {
            return "I only know the standard folders (Downloads, Documents, Desktop, Pictures, Music, Movies, home)."
        }
        NSWorkspace.shared.open(url)
        return "Opened \(url.lastPathComponent)."
    }

    // MARK: System Settings

    /// System Settings panes by what you'd call them (macOS 13+ pane IDs).
    static let settingsPanes: [String: String] = [
        "software update": "com.apple.Software-Update-Settings.extension",
        "update": "com.apple.Software-Update-Settings.extension",
        "updates": "com.apple.Software-Update-Settings.extension",
        "wifi": "com.apple.wifi-settings-extension", "wi-fi": "com.apple.wifi-settings-extension",
        "bluetooth": "com.apple.BluetoothSettings", "network": "com.apple.Network-Settings.extension",
        "display": "com.apple.Displays-Settings.extension", "displays": "com.apple.Displays-Settings.extension",
        "sound": "com.apple.Sound-Settings.extension", "battery": "com.apple.Battery-Settings.extension",
        "notifications": "com.apple.Notifications-Settings.extension", "focus": "com.apple.Focus-Settings.extension",
        "privacy": "com.apple.settings.PrivacySecurity.extension",
        "privacy and security": "com.apple.settings.PrivacySecurity.extension",
        "security": "com.apple.settings.PrivacySecurity.extension",
        "accessibility": "com.apple.Accessibility-Settings.extension",
        "keyboard": "com.apple.Keyboard-Settings.extension", "trackpad": "com.apple.Trackpad-Settings.extension",
        "mouse": "com.apple.Mouse-Settings.extension", "general": "com.apple.systempreferences.GeneralSettings",
        "storage": "com.apple.settings.Storage", "appearance": "com.apple.Appearance-Settings.extension",
        "dark mode": "com.apple.Appearance-Settings.extension",
        "desktop": "com.apple.Desktop-Settings.extension", "dock": "com.apple.Desktop-Settings.extension",
        "desktop and dock": "com.apple.Desktop-Settings.extension",
        "wallpaper": "com.apple.Wallpaper-Settings.extension",
        "users": "com.apple.Users-Groups-Settings.extension", "passwords": "com.apple.Passwords-Settings.extension",
        "time machine": "com.apple.Time-Machine-Settings.extension", "backup": "com.apple.Time-Machine-Settings.extension",
        "date and time": "com.apple.Date-Time-Settings.extension", "time": "com.apple.Date-Time-Settings.extension",
        "login items": "com.apple.LoginItems-Settings.extension", "screen time": "com.apple.Screen-Time-Settings.extension",
        "lock screen": "com.apple.Lock-Screen-Settings.extension", "touch id": "com.apple.Touch-ID-Settings.extension",
        "control center": "com.apple.ControlCenter-Settings.extension", "siri": "com.apple.Siri-Settings.extension",
        "night shift": "com.apple.Displays-Settings.extension", "microphone": "com.apple.settings.PrivacySecurity.extension",
    ]

    /// Opens a System Settings pane ("software update", "wifi", "battery"…), or the App Store's updates.
    public static func openSettings(_ spoken: String) -> String {
        let key = spoken.lowercased()
            .replacingOccurrences(of: #"\b(settings?|preferences|pane|page|the|my)\b"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "&", with: "and")
            .split(separator: " ").joined(separator: " ")
        if key.contains("app store") || key == "app updates" || key == "apps" {
            NSWorkspace.shared.open(URL(string: "macappstore://showUpdatesPage")!)
            return "Opened the App Store's updates."
        }
        let pane = settingsPanes[key] ?? settingsPanes.first { key.contains($0.key) }?.value
        let url = URL(string: pane.map { "x-apple.systempreferences:\($0)" } ?? "x-apple.systempreferences:")!
        NSWorkspace.shared.open(url)
        if pane == "com.apple.Software-Update-Settings.extension" {
            return "Opened Software Update. It checks for updates as it opens."
        }
        return pane == nil ? "Opened System Settings." : "Opened \(spoken.capitalized) settings."
    }

    // MARK: Web

    public static func openURL(_ text: String) -> String {
        openURL(text, in: nil)
    }

    static func openURL(_ text: String, in browser: AppCatalog.App?) -> String {
        guard let url = webAddress(text) else { return "That doesn't look like a web address." }
        open(url, in: browser)
        return "Opened \(url.host ?? url.absoluteString)."
    }

    /// The address a spoken or typed web address stands for ("saleshq dot ai"), if it is one.
    static func webAddress(_ text: String) -> URL? {
        var raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.contains("://") { raw = "https://" + raw.replacingOccurrences(of: " dot ", with: ".") }
        guard let url = URL(string: raw), let scheme = url.scheme, ["http", "https"].contains(scheme) else { return nil }
        return url
    }

    /// The page that searches the web for `query`.
    static func webSearchAddress(_ query: String) -> URL? {
        var components = URLComponents(string: "https://www.google.com/search")!
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        return components.url
    }

    /// The page that searches `site` for `query` (a web search limited to the site, for sites without a search page).
    static func siteSearchAddress(_ site: String, _ query: String) -> URL? {
        let key = site.lowercased().trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: #"\.(com|in|org)$"#, with: "", options: .regularExpression)
        guard let base = siteSearches[key] else { return webSearchAddress("\(query) site:\(site)") }
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(["&", "+", "=", "?", "/"])) ?? query
        return URL(string: base + encoded)
    }

    /// Search pages that take the query in their address, so a search on a site is one step, not typing into it.
    static let siteSearches: [String: String] = [
        "youtube": "https://www.youtube.com/results?search_query=",
        "google": "https://www.google.com/search?q=",
        "google images": "https://www.google.com/search?tbm=isch&q=", "images": "https://www.google.com/search?tbm=isch&q=",
        "google maps": "https://www.google.com/maps/search/", "maps": "https://www.google.com/maps/search/",
        "amazon": "https://www.amazon.in/s?k=", "flipkart": "https://www.flipkart.com/search?q=",
        "github": "https://github.com/search?q=", "wikipedia": "https://en.wikipedia.org/w/index.php?search=",
        "reddit": "https://www.reddit.com/search/?q=", "twitter": "https://x.com/search?q=", "x": "https://x.com/search?q=",
        "linkedin": "https://www.linkedin.com/search/results/all/?keywords=",
        "stack overflow": "https://stackoverflow.com/search?q=", "stackoverflow": "https://stackoverflow.com/search?q=",
        "spotify": "https://open.spotify.com/search/", "netflix": "https://www.netflix.com/search?q=",
        "chatgpt": "https://chatgpt.com/?q=", "perplexity": "https://www.perplexity.ai/search?q=",
    ]

    static func siteSearch(_ site: String, _ query: String, in browser: AppCatalog.App?) -> String {
        let key = site.lowercased().trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: #"\.(com|in|org)$"#, with: "", options: .regularExpression)
        guard let base = siteSearches[key] else { return webSearch("\(query) site:\(site)", in: browser) }
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(["&", "+", "=", "?", "/"])) ?? query
        guard let url = URL(string: base + encoded) else { return "Couldn't build the search." }
        open(url, in: browser)
        return "Searching \(site) for \"\(query)\"\(browser.map { " in \($0.name)" } ?? "")."
    }

    public static func webSearch(_ query: String) -> String {
        webSearch(query, in: nil)
    }

    static func webSearch(_ query: String, in browser: AppCatalog.App?) -> String {
        var components = URLComponents(string: "https://www.google.com/search")!
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = components.url else { return "Couldn't build the search." }
        open(url, in: browser)
        return "Searching the web for \"\(query)\"\(browser.map { " in \($0.name)" } ?? "")."
    }

    /// Opens a web address in a new tab of the given browser, or the default one.
    static func open(_ url: URL, in browser: AppCatalog.App?) {
        if let browser, isBrowser(browser) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.open([url], withApplicationAt: browser.url, configuration: configuration)
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: System

    public static func setVolume(_ percent: Int) -> String {
        let value = max(0, min(100, percent))
        _ = appleScript("set volume output volume \(value) without output muted")
        return "Volume \(value)%."
    }

    public static func changeVolume(by delta: Int) -> String {
        let current = Int(appleScript("output volume of (get volume settings)") ?? "") ?? 50
        return setVolume(current + delta)
    }

    public static func mute(_ on: Bool) -> String {
        _ = appleScript("set volume output muted \(on)")
        return on ? "Muted." : "Unmuted."
    }

    public static func brightness(up: Bool, steps: Int = 2) -> String {
        for _ in 0..<max(1, steps) { postMediaKey(up ? 2 : 3) }   // NX_KEYTYPE_BRIGHTNESS_UP / _DOWN
        return up ? "Brighter." : "Dimmer."
    }

    /// The built-in display's brightness, 0–100 (DisplayServices, what the brightness keys use). Where that isn't
    /// available (an external display), the brightness keys step it there: all the way down, then up.
    public static func setBrightness(_ percent: Int) async -> String {
        let level = Float(min(100, max(0, percent))) / 100
        typealias SetLevel = @convention(c) (UInt32, Float) -> Int32
        if let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
           let symbol = dlsym(handle, "DisplayServicesSetBrightness") {
            let set = unsafeBitCast(symbol, to: SetLevel.self)
            if set(CGMainDisplayID(), level) == 0 { return "Set the brightness to \(Int(level * 100))%." }
        }
        for _ in 0..<16 { postMediaKey(3); try? await Task.sleep(nanoseconds: 15_000_000) }   // 16 steps to dark
        for _ in 0..<Int((level * 16).rounded()) { postMediaKey(2); try? await Task.sleep(nanoseconds: 15_000_000) }
        return "Set the brightness to about \(Int(level * 100))%."
    }

    /// The media keys: whatever is playing (YouTube in Chrome or Safari, Spotify, Music, a podcast) answers them,
    /// as it would the keys on the keyboard. Play/pause toggles.
    public static func media(_ action: String) -> String {
        switch action {
        case "next":
            postMediaKey(17)                 // NX_KEYTYPE_NEXT
            return "Skipped to the next one."
        case "previous":
            postMediaKey(18)                 // NX_KEYTYPE_PREVIOUS
            return "Went back to the previous one."
        default:
            postMediaKey(16)                 // NX_KEYTYPE_PLAY
            return action == "play" ? "Pressed play." : "Pressed pause."
        }
    }

    public static func lockScreen() -> String {
        postKey(CGKeyCode(kVK_ANSI_Q), flags: [.maskCommand, .maskControl])
        return "Locked the screen."
    }

    /// macOS's own screenshot toolbar, for the user to pick an area or a recording themselves.
    public static func screenshotToolbar() -> String {
        postKey(CGKeyCode(kVK_ANSI_5), flags: [.maskCommand, .maskShift])
        return "Opened the screenshot toolbar: the user picks what to capture there. Nothing was captured yet."
    }

    // MARK: Shortcuts

    public static func listShortcuts() async -> String {
        let output = await run("/usr/bin/shortcuts", ["list"], timeout: 15)
        let names = output.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        return names.isEmpty ? "No Shortcuts found." : "Your Shortcuts: " + names.joined(separator: ", ")
    }

    public static func runShortcut(_ name: String, input: String?) async -> String {
        var arguments = ["run", name]
        var inputFile: URL?
        if let input, !input.isEmpty {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-shortcut-input.txt")
            try? input.write(to: file, atomically: true, encoding: .utf8)
            arguments += ["--input-path", file.path]
            inputFile = file
        }
        let output = await run("/usr/bin/shortcuts", arguments, timeout: 120)
        if let inputFile { try? FileManager.default.removeItem(at: inputFile) }
        return output.isEmpty ? "Ran the shortcut \"\(name)\"." : "Shortcut \"\(name)\" said: \(output.prefix(500))"
    }

    // MARK: Scripting apps

    /// Words that make an AppleScript worth asking about first: it sends, deletes, quits, empties or runs a command.
    static let riskyScript = #"(?i)\b(delete|send|erase|empty|remove|quit|shut ?down|restart|log ?out|do shell script|move\b[^\n]*\bto (the )?trash|close\b[^\n]*saving)\b"#

    public static func scriptIsRisky(_ source: String) -> Bool {
        source.range(of: riskyScript, options: .regularExpression) != nil
    }

    /// Runs an AppleScript (in osascript, so a "Murmur wants to control …" question never blocks Murmur) and returns
    /// its result or error.
    public static func appleScript(source: String) async -> String {
        await Permissions.automation(forScript: source)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-\(UUID().uuidString).applescript")
        do { try source.write(to: file, atomically: true, encoding: .utf8) } catch { return "Couldn't write the script." }
        defer { try? FileManager.default.removeItem(at: file) }
        let output = await run("/usr/bin/osascript", [file.path], timeout: 45)
        if output.contains("-1743") || output.localizedCaseInsensitiveContains("not authorized to send apple events") {
            return "macOS hasn't allowed Murmur to control that app. The user can allow it in System Settings → Privacy & "
                + "Security → Automation."
        }
        if output.contains("execution error") || output.contains("syntax error") { return "Script error: \(output.prefix(600))" }
        return output.isEmpty ? "Done (no result)." : "Result: \(output.prefix(4000))"
    }

    // MARK: Bluetooth and Wi-Fi

    /// Bluetooth on or off, the way System Settings and `blueutil` do it (IOBluetooth's power preference). macOS
    /// asks once for Bluetooth permission.
    public static func setBluetooth(_ on: Bool) async -> String {
        typealias GetPower = @convention(c) () -> Int32
        typealias SetPower = @convention(c) (Int32) -> Void
        guard let handle = dlopen("/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth", RTLD_LAZY),
              let getSymbol = dlsym(handle, "IOBluetoothPreferenceGetControllerPowerState"),
              let setSymbol = dlsym(handle, "IOBluetoothPreferenceSetControllerPowerState") else {
            return "Couldn't reach Bluetooth from here. Use open_settings bluetooth, then read_screen and click."
        }
        let power = unsafeBitCast(getSymbol, to: GetPower.self)
        let setPower = unsafeBitCast(setSymbol, to: SetPower.self)
        let word = on ? "on" : "off"
        if (power() != 0) == on { return "Bluetooth is already \(word)." }
        setPower(on ? 1 : 0)
        for _ in 0..<20 {            // it takes a moment to switch
            try? await Task.sleep(nanoseconds: 150_000_000)
            if (power() != 0) == on { return "Turned Bluetooth \(word)." }
        }
        return "Bluetooth didn't switch \(word). Murmur may need Bluetooth permission (System Settings → Privacy & "
            + "Security → Bluetooth)."
    }

    /// Wi-Fi on or off (`networksetup`, no password needed).
    public static func setWiFi(_ on: Bool) async -> String {
        let ports = await run("/usr/sbin/networksetup", ["-listallhardwareports"], timeout: 10)
        // "Hardware Port: Wi-Fi\nDevice: en0"
        var device: String?
        let lines = ports.components(separatedBy: "\n")
        for (index, line) in lines.enumerated() where line.contains("Wi-Fi") || line.contains("AirPort") {
            if index + 1 < lines.count, lines[index + 1].hasPrefix("Device: ") {
                device = String(lines[index + 1].dropFirst("Device: ".count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        guard let device else { return "This Mac has no Wi-Fi." }
        let output = await run("/usr/sbin/networksetup", ["-setairportpower", device, on ? "on" : "off"], timeout: 15)
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Turned Wi-Fi \(on ? "on" : "off")." : "Wi-Fi: \(trimmed.prefix(200))"
    }

    // MARK: Helpers

    @discardableResult
    /// A video or a song (by its extension).
    static func isPlayable(_ path: String) -> Bool {
        UTType(filenameExtension: (path as NSString).pathExtension)?.conforms(to: .audiovisualContent) ?? false
    }

    static let quickTime = "com.apple.QuickTimePlayerX"

    /// Opens a video or song in the app that plays it, and starts it (QuickTime opens paused; other players start on
    /// their own).
    static func play(file path: String) async -> String {
        let url = URL(fileURLWithPath: path)
        let opener = NSWorkspace.shared.urlForApplication(toOpen: url).flatMap { Bundle(url: $0)?.bundleIdentifier }
        NSWorkspace.shared.open(url)
        if opener == quickTime {
            await Permissions.automation(quickTime)
            for _ in 0..<4 {
                try? await Task.sleep(nanoseconds: 700_000_000)
                if runs("tell application id \"\(quickTime)\" to play front document") { break }
            }
        }
        return "Playing \(url.lastPathComponent)."
    }

    /// An app that plays video or audio: a known player, or any app (not a browser) that opens movies or sound files.
    static func isMediaPlayer(_ app: NSRunningApplication) -> Bool {
        guard let id = app.bundleIdentifier, let url = app.bundleURL, BrowserControl.browser(for: app) == nil else { return false }
        let known: Set<String> = [quickTime, "com.colliderli.iina", "org.videolan.vlc", "io.mpv", "com.apple.Music",
                                  "com.apple.TV", "com.spotify.client", "com.apple.podcasts", "com.firecore.infuse",
                                  "com.movist.MovistPro", "com.Eltima.ElmediaPlayer"]
        if known.contains(id) { return true }
        let players = NSWorkspace.shared.urlsForApplications(toOpen: .movie) + NSWorkspace.shared.urlsForApplications(toOpen: .audio)
        return players.contains { $0.standardizedFileURL == url.standardizedFileURL }
    }

    /// Play or pause in the player you're in (QuickTime, IINA, VLC, Music, Spotify, TV), if it's one.
    static func controlPlayer(_ app: NSRunningApplication, _ action: String) async -> String? {
        guard let id = app.bundleIdentifier, action == "play" || action == "pause" else { return nil }
        if [quickTime, "com.apple.Music", "com.spotify.client", "com.apple.TV"].contains(id) { await Permissions.automation(id) }
        let name = app.localizedName ?? "the player"
        switch id {
        case quickTime:
            // The document in the window you're looking at, not QuickTime's "front document" (the last one opened).
            let script = """
            function run(argv) {
              const qt = Application(argv[0]), want = argv[1], act = argv[2];
              const ws = qt.windows();
              if (ws.length === 0) return "none";
              let w = ws[0];
              if (want) {
                const [x, y, wd, h] = want.split(",").map(Number);
                for (const c of ws) {
                  try { const b = c.bounds(); if (Math.abs(b.x - x) < 10 && Math.abs(b.y - y) < 10 && Math.abs(b.width - wd) < 10) { w = c; break; } } catch (e) {}
                }
              }
              const d = w.document();
              if (act === "pause") qt.pause(d); else qt.play(d);
              return "ok";
            }
            """
            let output = await run("/usr/bin/osascript", ["-l", "JavaScript", "-e", script, "--", quickTime,
                                                           ScreenControl.viewedWindowArgument(of: app.processIdentifier), action],
                                   timeout: 10)
            guard output.trimmingCharacters(in: .whitespacesAndNewlines) == "ok" else { return nil }
        case "com.apple.Music", "com.spotify.client", "com.apple.TV":
            guard runs("tell application id \"\(id)\" to \(action)") else { return nil }
        case "com.colliderli.iina", "org.videolan.vlc", "io.mpv":
            ScreenControl.raiseViewedWindow(of: app)
            app.activate()
            try? await Task.sleep(nanoseconds: 250_000_000)
            _ = ScreenControl.press("space")
        default:
            return nil
        }
        return action == "play" ? "Playing in \(name)." : "Paused \(name)."
    }

    /// A file with exactly this name ("interview.mp4") in your home folder, through Spotlight.
    static func findByName(_ name: String) async -> String? {
        guard !name.contains("/"), !(name as NSString).pathExtension.isEmpty else { return nil }
        let output = await run("/usr/bin/mdfind", ["-onlyin", NSHomeDirectory(), "-name", name], timeout: 8)
        return output.split(separator: "\n").map(String.init)
            .first { ($0 as NSString).lastPathComponent.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// The files selected in Finder, one path a line, when Finder is the app you're in.
    static func finderSelection() -> String? {
        guard ScreenControl.workingApp()?.bundleIdentifier == "com.apple.finder" else { return nil }
        let script = """
        tell application "Finder" to set picked to selection as alias list
        set out to ""
        repeat with f in picked
            set out to out & POSIX path of f & linefeed
        end repeat
        return out
        """
        guard let out = appleScript(script)?.trimmingCharacters(in: .whitespacesAndNewlines), !out.isEmpty else { return nil }
        return String(out.prefix(2000))
    }

    /// Whether a script ran without an error (a command like "play" succeeds without returning anything).
    static func runs(_ source: String) -> Bool {
        guard let script = NSAppleScript(source: source) else { return false }
        var error: NSDictionary?
        script.executeAndReturnError(&error)
        return error == nil
    }

    static func appleScript(_ source: String) -> String? {
        var error: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
        return error == nil ? result?.stringValue : nil
    }

    static func postKey(_ key: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false)
        down?.flags = flags
        up?.flags = flags
        // Murmur's own, so the user's takeover watch (ActionCheck.Takeover) doesn't take it for theirs.
        down?.setIntegerValueField(.eventSourceUserData, value: Pointer.eventMark)
        up?.setIntegerValueField(.eventSourceUserData, value: Pointer.eventMark)
        down?.post(tap: keyTap)
        up?.post(tap: keyTap)
    }

    /// Keys as the keyboard itself sends them, not handed to the app in front. A file chooser (the Open panel) is
    /// drawn by a system service in another process: a key handed to the app never reached it (15 Dec, 19:44: Go to
    /// Folder, a typed path, Return and even Escape all did nothing in Chrome's chooser). The system delivers a
    /// keyboard's key to whatever really has the keyboard. On while a file chooser is being worked in. (Murmur's
    /// own key watcher ignores keys Murmur posts, at either level.)
    static var keysFromKeyboard = false

    private static var keyTap: CGEventTapLocation { keysFromKeyboard ? .cghidEventTap : .cgAnnotatedSessionEventTap }

    /// Types text as characters, not key codes: any character, on any keyboard layout, with no clipboard. For a
    /// place that takes typing but not pasting (a file chooser's "Go to" field), and for single keys with no code.
    static func typeCharacters(_ text: String) {
        let source = CGEventSource(stateID: .combinedSessionState)
        let units = Array(text.utf16)
        var start = 0
        while start < units.count {
            // A few at a time, never splitting a surrogate pair.
            var end = min(start + 16, units.count)
            if end < units.count, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
            let chunk = Array(units[start..<end])
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                event.flags = []
                event.setIntegerValueField(.eventSourceUserData, value: Pointer.eventMark)
                event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                event.post(tap: keyTap)
            }
            usleep(12_000)
            start = end
        }
    }

    /// Brightness, volume and media keys are "system-defined" events, not key codes.
    static func postMediaKey(_ key: Int32) {
        for down in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
            let data1 = Int((key << 16) | ((down ? 0xa : 0xb) << 8))
            let event = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags,
                                           timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                                           data1: data1, data2: -1)
            event?.cgEvent?.post(tap: .cghidEventTap)
        }
    }

    /// Runs a program and returns what it printed (stdout, else stderr), trimmed.
    nonisolated static func run(_ path: String, _ arguments: [String], timeout: TimeInterval,
                                environment: [String: String]? = nil,
                                directory: URL? = nil) async -> String {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = arguments
                if let environment { process.environment = environment }
                if let directory { process.currentDirectoryURL = directory }
                let out = Pipe(), err = Pipe()
                process.standardOutput = out
                process.standardError = err
                process.standardInput = FileHandle.nullDevice
                do { try process.run() } catch {
                    continuation.resume(returning: "Couldn't start \(path): \(error.localizedDescription)")
                    return
                }
                let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
                // Drain both pipes at once (Codex writes a lot to stderr): a full pipe would block the process.
                var stderr = Data()
                let drained = DispatchGroup()
                drained.enter()
                DispatchQueue.global().async {
                    stderr = err.fileHandleForReading.readDataToEndOfFile()
                    drained.leave()
                }
                let stdout = out.fileHandleForReading.readDataToEndOfFile()
                drained.wait()
                process.waitUntilExit()
                timer.cancel()
                let text = String(decoding: stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let fallback = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                continuation.resume(returning: text.isEmpty ? fallback : text)
            }
        }
    }
}
