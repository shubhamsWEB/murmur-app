import AppKit
import ApplicationServices

/// Several windows of an app side by side on one screen: "open four Chrome tabs in the same screen", "split the screen
/// between two Safari windows". Without it the model pressed ⌘T and put every page in one window as tabs. It opens the
/// windows that are missing (⌘N), then tiles them in a grid on the screen they're on, through Accessibility.
public enum WindowLayout {
    static let numberWords: [String: Int] = [
        "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
        "do": 2, "teen": 3, "tin": 3, "char": 4, "chaar": 4, "paanch": 5, "panch": 5, "chhe": 6, "che": 6,
        "saat": 7, "sat": 7, "aath": 8, "nau": 9,
    ]
    /// Words around the count and the app that name neither ("open 4 Chrome windows in the same screen").
    static let filler: Set<String> = [
        "open", "arrange", "tile", "split", "put", "show", "make", "please", "windows", "window", "tabs", "tab", "of",
        "the", "in", "on", "same", "one", "single", "screen", "side", "by", "grid", "together", "a", "an", "and",
        "next", "to", "each", "other", "ke", "ki", "ka", "me", "mein", "mai", "khol", "kholo", "karo", "kar", "do",
        "de", "dikhao", "ek", "saath", "sath", "app", "browser", "new", "fresh", "view", "display", "desktop", "hi",
        "pe", "par", "all", "these", "my",
    ]

    /// How many windows and which app: "4 Google Chrome", "four chrome windows" → (4, "google chrome"); "Safari" → (nil,
    /// "safari"); "" → (nil, "") for the app in front.
    public static func parse(_ text: String) -> (count: Int?, app: String) {
        let words = text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        var count: Int?
        var app: [String] = []
        for word in words {
            if count == nil, let n = Int(word) ?? numberWords[word], (1...12).contains(n) {
                count = n
                continue
            }
            // "one" and "ek" are never a count ("on one screen", "ek saath"); "do" is one only before the count is known
            // (after it, it's "kholo do").
            if filler.contains(word) { continue }
            app.append(word)
        }
        return (count, app.joined(separator: " "))
    }

    /// Columns and rows for `n` windows: up to three side by side, four in 2×2, then three across.
    public static func grid(_ n: Int) -> (columns: Int, rows: Int) {
        switch n {
        case ...1: return (1, 1)
        case 2, 3: return (n, 1)
        case 4: return (2, 2)
        default:
            let columns = n <= 6 ? 3 : n <= 8 ? 4 : 3
            return (columns, (n + columns - 1) / columns)
        }
    }

    /// The frames of `n` windows in `area` (top-left origin, as Accessibility places windows), with `gap` between.
    public static func frames(count n: Int, in area: CGRect, gap: CGFloat = 6) -> [CGRect] {
        let (columns, rows) = grid(n)
        let width = (area.width - gap * CGFloat(columns - 1)) / CGFloat(columns)
        let height = (area.height - gap * CGFloat(rows - 1)) / CGFloat(rows)
        return (0..<n).map { i in
            let column = i % columns, row = i / columns
            return CGRect(x: (area.minX + CGFloat(column) * (width + gap)).rounded(),
                          y: (area.minY + CGFloat(row) * (height + gap)).rounded(),
                          width: width.rounded(.down), height: height.rounded(.down))
        }
    }

    /// What `arrange` did, step by step: the result the model gets, and what the pre-launch test checks.
    public struct Report: Sendable {
        public var app = ""
        public var wanted = 0
        /// Windows the app had on this screen's Space before.
        public var before = 0
        /// How each missing window was made: "script", "menu" or "keys".
        public var made: [String] = []
        /// Windows tiled, and how many ended up where they were put (read back afterwards).
        public var tiled = 0
        public var placed = 0
        /// What went wrong on the way (a refused script, a window that wouldn't move).
        public var notes: [String] = []
        public var summary = ""
        public var ok: Bool { wanted > 0 && tiled == wanted && placed == wanted }
    }

    /// Apps whose own scripting makes a window (more dependable than a menu or a key): the command for one.
    static let scriptedNewWindow: [String: String] = [
        "Google Chrome": "make new window", "Google Chrome Canary": "make new window", "Chromium": "make new window",
        "Brave Browser": "make new window", "Microsoft Edge": "make new window", "Vivaldi": "make new window",
        "Safari": "make new document", "Finder": "make new Finder window", "Terminal": "do script \"\"",
    ]

    /// Open the missing windows and tile them. `request`: how many and which app ("4 Google Chrome").
    @MainActor
    public static func arrange(_ request: String) async -> String { await arrangeReport(request).summary }

    @MainActor
    public static func arrangeReport(_ request: String) async -> Report {
        var report = Report()
        let (asked, spoken) = parse(request)
        var app: NSRunningApplication?
        if spoken.isEmpty {
            app = NSWorkspace.shared.frontmostApplication.flatMap { $0.bundleIdentifier == Bundle.main.bundleIdentifier ? nil : $0 }
        } else {
            app = MacActions.running(spoken)
            if app == nil {
                _ = await MacActions.openAppReturningApp(spoken)
                // Up to 4 s for it to start and show its first window.
                for _ in 0..<40 {
                    if let started = MacActions.running(spoken), !windows(of: started).isEmpty {
                        app = started
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                if app == nil { app = MacActions.running(spoken) }
            }
        }
        guard let app else {
            report.summary = "\"\(spoken.isEmpty ? "the app in front" : spoken)\" isn't open, and it couldn't be opened."
            return report
        }
        let name = app.localizedName ?? spoken
        report.app = name
        guard AXIsProcessTrusted() else {
            report.summary = "Murmur needs Accessibility access (System Settings → Privacy & Security → Accessibility) to move \(name)'s windows."
            return report
        }
        // Chrome and other Chromium apps show their windows to Accessibility only when asked to (17 Dec: 0 windows
        // seen, and the one found wouldn't move, error -25200).
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.processIdentifier),
                                     "AXManualAccessibility" as CFString, kCFBooleanTrue)
        // An app with its own scripting makes, places and reports its windows itself: the dependable way.
        if let make = scriptedNewWindow[name], await arrangeByScript(app, name, make, asked: asked, &report) {
            return report
        }
        var list = windows(of: app)
        report.before = list.count
        let wanted = min(max(asked ?? list.count, 1), 12)
        report.wanted = wanted
        // The missing windows, each a real window (never a tab), the most dependable way first: the app's own
        // scripting, then its File > New Window through Accessibility, then ⌘N.
        if list.count < wanted {
            app.activate(options: [.activateAllWindows])
            try? await Task.sleep(nanoseconds: 300_000_000)
            if list.count < wanted {
                let item = newWindowItem(of: app)
                if item == nil { report.notes.append("\(name) has no New Window menu item; pressing ⌘N") }
                for _ in list.count..<wanted {
                    let before = windows(of: app).count
                    if let item {
                        AXUIElementPerformAction(item, kAXPressAction as CFString)
                    } else {
                        MacActions.postKey(45, flags: .maskCommand)  // N
                    }
                    await waitFor(app, count: before + 1, seconds: 1.5)
                    if windows(of: app).count > before { report.made.append(item == nil ? "keys" : "menu") }
                }
                list = windows(of: app)
            }
            if list.count < wanted { report.notes.append("\(name) showed \(list.count) of \(wanted) windows on this screen") }
        }
        guard !list.isEmpty else {
            report.summary = "\(name) has no window on this screen to arrange."
            return report
        }
        let tiled = Array(list.prefix(wanted))
        report.tiled = tiled.count
        let area = screenArea(for: tiled[0])
        let targets = frames(count: tiled.count, in: area)
        for (window, frame) in zip(tiled, targets) {
            if let problem = set(window, frame) { report.notes.append(problem) }
        }
        report.placed = placedCount(tiled, targets)
        // Some apps ignore Accessibility moves: their own scripting places them instead.
        if report.placed < tiled.count, scriptedNewWindow[name] != nil, !name.hasPrefix("Terminal") {
            var lines = ["tell application \"\(name)\""]
            for (i, frame) in targets.enumerated() {
                lines.append("set bounds of window \(i + 1) to {\(Int(frame.minX)), \(Int(frame.minY)), \(Int(frame.maxX)), \(Int(frame.maxY))}")
            }
            lines.append("end tell")
            if let problem = runScript(lines.joined(separator: "\n")) { report.notes.append("placing by script: \(problem)") }
            try? await Task.sleep(nanoseconds: 300_000_000)
            report.placed = placedCount(windows(of: app).prefix(wanted).map { $0 }, targets)
        }
        for window in tiled.reversed() { AXUIElementPerformAction(window, kAXRaiseAction as CFString) }
        app.activate()
        let (columns, rows) = grid(tiled.count)
        let shape = rows == 1 ? "side by side" : "in a \(columns)×\(rows) grid"
        if report.ok {
            report.summary = "Put \(tiled.count) \(name) window\(tiled.count == 1 ? "" : "s") \(shape) on one screen."
        } else {
            report.summary = "Arranged \(report.placed) of \(wanted) \(name) windows \(shape)"
                + (report.notes.isEmpty ? "." : ": " + report.notes.joined(separator: "; ") + ".")
        }
        return report
    }

    /// The whole job through the app's own scripting: make the missing windows (new ones open on the screen you're
    /// on), set their bounds, then read the bounds back. False when the app refuses scripting: Accessibility then.
    @MainActor
    static func arrangeByScript(_ app: NSRunningApplication, _ name: String, _ make: String, asked: Int?,
                                _ report: inout Report) async -> Bool {
        let tell = "tell application \"\(name)\""
        let counted = script("\(tell) to return count of windows")
        guard case .success(let countText) = counted else {
            if case .failure(let problem) = counted {
                report.notes.append("\(name)'s scripting refused: \(problem.text); trying Accessibility")
            }
            return false
        }
        let total = Int(countText) ?? 0
        // A window in full screen can't be placed, and new windows would follow it into its own Space: out of full
        // screen first.
        if leaveFullScreen(app) {
            report.notes.append("took \(name) out of full screen")
            try? await Task.sleep(nanoseconds: 1_200_000_000)
        }
        let onScreen = min(windows(of: app).count, total)
        report.before = onScreen
        // A number asked for ("open 4 Chrome windows"): that many new windows, and only those are tiled; the user's
        // other windows (other Spaces, minimised, full screen) stay as they are. (17 Dec: reusing them placed 0 of 4.)
        // No number ("arrange my Chrome windows"): the ones it has.
        let wanted = min(max(asked ?? total, 1), 12)
        report.wanted = wanted
        let missing = asked == nil ? max(0, wanted - total) : wanted
        if missing > 0 {
            if case .failure(let problem) = script("\(tell)\nrepeat \(missing) times\n\(make)\nend repeat\nend tell") {
                report.notes.append("\(name) couldn't make a window: \(problem.text)")
                return false
            }
            report.made += Array(repeating: "script", count: missing)
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        // The newest windows are the front ones, on the screen the pointer is on.
        let area = pointerScreenArea()
        let targets = frames(count: wanted, in: area)
        var lines = [tell]
        for (i, frame) in targets.enumerated() {
            let bounds = "{\(Int(frame.minX)), \(Int(frame.minY)), \(Int(frame.maxX)), \(Int(frame.maxY))}"
            lines.append("set bounds of window \(i + 1) to " + bounds)
        }
        lines.append("activate")
        lines.append("end tell")
        if case .failure(let problem) = script(lines.joined(separator: "\n")) {
            report.notes.append("placing \(name)'s windows: \(problem.text)")
        }
        try? await Task.sleep(nanoseconds: 400_000_000)
        // Where they really are now.
        var source = tell + "\nset out to \"\"\n"
        for i in 1...wanted {
            source += "set b to bounds of window \(i)\n"
            source += "set out to out & (item 1 of b) & \",\" & (item 2 of b) & \",\" & (item 3 of b) & \",\" & (item 4 of b) & \";\"\n"
        }
        source += "return out\nend tell"
        var placed = 0
        if case .success(let text) = script(source) {
            var rects: [CGRect] = []
            for part in text.split(separator: ";") {
                let n: [Double] = part.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                if n.count == 4 { rects.append(CGRect(x: n[0], y: n[1], width: n[2] - n[0], height: n[3] - n[1])) }
            }
            for (index, (got, target)) in zip(rects, targets).enumerated() {
                let x = abs(got.minX - target.minX) <= 24
                let y = abs(got.minY - target.minY) <= 24
                let fits = got.width <= target.width + 40 && got.height <= target.height + 40
                if x && y && fits {
                    placed += 1
                } else {
                    report.notes.append("window \(index + 1) is at \(Int(got.minX)),\(Int(got.minY)) "
                        + "\(Int(got.width))×\(Int(got.height)), not \(Int(target.minX)),\(Int(target.minY)) "
                        + "\(Int(target.width))×\(Int(target.height))")
                }
            }
        } else {
            report.notes.append("couldn't read where \(name)'s windows are")
        }
        report.tiled = wanted
        report.placed = placed
        // Which window is where, for "in the second window open YouTube": the app's own ids, in grid order.
        var ids = tell + "\nset out to \"\"\n"
        for i in 1...wanted { ids += "set out to out & (id of window \(i)) & \",\"\n" }
        ids += "return out\nend tell"
        if case .success(let text) = script(ids) {
            let list = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if list.count == wanted {
                lastTiled = Tiled(app: name, ids: list, columns: grid(wanted).columns)
                lastFrames = targets
            }
        }
        let shape = shapeName(wanted)
        if report.ok {
            report.summary = "Put \(wanted) \(name) windows \(shape) on one screen."
        } else {
            var summary = "Arranged \(placed) of \(wanted) \(name) windows \(shape) (made \(report.made.count) new)"
            summary += report.notes.isEmpty ? "." : ": " + report.notes.joined(separator: "; ") + "."
            report.summary = summary
        }
        return true
    }

    // MARK: A site in one of the tiled windows

    /// The windows the last arrangement made, in grid order (left to right, then down), by the app's own window ids.
    public struct Tiled: Sendable {
        public var app: String
        public var ids: [String]
        public var columns: Int
    }
    @MainActor public static var lastTiled: Tiled?
    /// Where those windows were put (global points, top-left origin), in the same order.
    @MainActor static var lastFrames: [CGRect] = []

    /// "https://a… | https://b…": the addresses, as they are (capitals matter in some).
    static func addresses(_ text: String) -> [URL] {
        text.split(whereSeparator: { $0.isWhitespace || $0 == "|" || $0 == "," }).compactMap { part in
            let s = String(part)
            guard s.lowercased().hasPrefix("http://") || s.lowercased().hasPrefix("https://"),
                  !s.contains("\""), !s.contains("\\"), let url = URL(string: s), url.host != nil else { return nil }
            return url
        }
    }

    /// Each page in a new window of `browser`, tiled on one screen; the user's own windows stay as they are.
    @MainActor
    static func openSideBySide(_ pages: [URL], browser: String) async -> String {
        let before = lastTiled?.ids
        let arranged = await arrange("\(pages.count) \(browser)")
        guard let tiled = lastTiled, tiled.ids != before, tiled.ids.count == pages.count else {
            return "Couldn't put new \(browser) windows side by side (\(arranged)). Open the pages one at a time with open_url."
        }
        let tab = tiled.app == "Safari" ? "current tab" : "active tab"
        var lines = ["tell application \"\(tiled.app)\""]
        for (id, page) in zip(tiled.ids, pages) {
            lines.append("set URL of \(tab) of (first window whose id is \(id)) to \"\(page.absoluteString)\"")
        }
        lines.append("activate")
        lines.append("end tell")
        if case .failure(let problem) = script(lines.joined(separator: "\n")) {
            return "Put \(pages.count) windows side by side, but the pages didn't open: \(problem.text)"
        }
        try? await Task.sleep(nanoseconds: 1_800_000_000)
        return "Opened side by side, left to right: " + pages.enumerated().map { "\($0.offset + 1) \($0.element.host ?? "")" }
            .joined(separator: ", ") + ". look with whole_screen sees them all; highlight takes \"1: words\", \"2: words\"."
    }

    static let ordinals: [String: Int] = [
        "first": 1, "1st": 1, "one": 1, "1": 1, "second": 2, "2nd": 2, "two": 2, "2": 2, "third": 3, "3rd": 3,
        "three": 3, "3": 3, "fourth": 4, "4th": 4, "four": 4, "4": 4, "fifth": 5, "5th": 5, "five": 5, "5": 5,
        "sixth": 6, "6th": 6, "six": 6, "6": 6, "pehla": 1, "pehli": 1, "doosra": 2, "doosri": 2, "teesra": 3,
        "teesri": 3, "chautha": 4, "chauthi": 4,
    ]

    /// Which tiled window a place names: "second", "top right", "last", "left" (1-based), with `count` windows in
    /// `columns` columns. Nil when it names none.
    public static func position(_ said: String, count: Int, columns: Int) -> Int? {
        let p = said.lowercased().trimmingCharacters(in: .whitespaces)
        if let n = ordinals[p] { return n <= count ? n : nil }
        let rows = max(1, (count + columns - 1) / columns)
        switch p {
        case "last", "final": return count
        case "left", "top left", "upper left": return 1
        case "right": return rows == 1 ? count : columns
        case "top right", "upper right": return min(columns, count)
        case "bottom left", "lower left": return rows > 1 ? (rows - 1) * columns + 1 : nil
        case "bottom right", "lower right": return rows > 1 ? count : nil
        case "top": return 1
        case "bottom": return rows > 1 ? (rows - 1) * columns + 1 : nil
        default: return nil
        }
    }

    /// A site as said ("youtube", "grow.com", "instagram dot com") as an address; nil when it isn't one (then the
    /// model works out what "my portfolio" is).
    public static func siteURL(_ said: String) -> String? {
        var t = said.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?"))
        t = t.replacingOccurrences(of: " dot ", with: ".")
        if t.hasPrefix("the ") { t = String(t.dropFirst(4)) }
        if let known = QuickCommands.sites[t] { return known }
        let stem = t.replacingOccurrences(of: #"\.(com|in|org|net|co|io|ai)$"#, with: "", options: .regularExpression)
        if let known = QuickCommands.sites[stem] { return known }
        if t.hasPrefix("http://") || t.hasPrefix("https://") { return t }
        if t.contains("."), !t.contains(" ") { return "https://" + t }
        return nil
    }

    /// `open_in_window "2 youtube"`, "top right https://…": the site in that window of the last arrangement, through the
    /// browser's own scripting (one step, no clicking).
    @MainActor
    public static func openInWindow(_ request: String) -> String {
        guard let tiled = lastTiled else {
            return "No windows have been arranged yet: ask for them first (\"open 4 Chrome windows in the same view\")."
        }
        let words = request.split(separator: " ").map(String.init)
        // The place is the first one or two words ("2", "second", "top right"), the site the rest.
        var place = "", rest = ""
        if words.count >= 3, position(words[0] + " " + words[1], count: tiled.ids.count, columns: tiled.columns) != nil {
            place = words[0] + " " + words[1]
            rest = words.dropFirst(2).joined(separator: " ")
        } else if let first = words.first {
            place = first
            rest = words.dropFirst().joined(separator: " ")
        }
        guard let n = position(place, count: tiled.ids.count, columns: tiled.columns) else {
            return "There are \(tiled.ids.count) windows; \"\(place)\" isn't one of them."
        }
        guard let url = siteURL(rest) else { return "\"\(rest)\" isn't a site Murmur knows: give the address." }
        let tab = tiled.app == "Safari" ? "current tab" : "active tab"
        let source = """
            tell application "\(tiled.app)"
            set w to (first window whose id is \(tiled.ids[n - 1]))
            set URL of \(tab) of w to "\(url)"
            set index of w to 1
            activate
            end tell
            """
        if case .failure(let problem) = script(source) {
            return "Couldn't open it in window \(n): \(problem.text)"
        }
        let name = URL(string: url)?.host?.replacingOccurrences(of: "www.", with: "") ?? url
        return "Opened \(name) in window \(n) of \(tiled.ids.count)."
    }

    /// Closes the windows of an arrangement (the pre-launch check cleans up after itself); nil when it worked.
    @MainActor
    @discardableResult
    public static func close(_ tiled: Tiled) -> String? {
        var source = "tell application \"\(tiled.app)\"\n"
        for id in tiled.ids { source += "try\nclose (first window whose id is \(id))\nend try\n" }
        source += "end tell"
        if case .failure(let problem) = script(source) { return problem.text }
        return nil
    }

    /// The address showing in tiled window `n` (1-based), read from the browser; nil when it can't be read.
    @MainActor
    public static func address(inWindow n: Int) -> String? {
        guard let tiled = lastTiled, n >= 1, n <= tiled.ids.count else { return nil }
        let tab = tiled.app == "Safari" ? "current tab" : "active tab"
        let source = "tell application \"\(tiled.app)\" to return URL of \(tab) of (first window whose id is \(tiled.ids[n - 1]))"
        if case .success(let url) = script(source) { return url }
        return nil
    }

    /// Takes the app's windows out of full screen; true when one was in it.
    static func leaveFullScreen(_ app: NSRunningApplication) -> Bool {
        let element = AXUIElementCreateApplication(app.processIdentifier)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success,
              let all = value as? [AXUIElement] else { return false }
        var any = false
        for window in all {
            var full: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &full) == .success, (full as? Bool) == true {
                AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, kCFBooleanFalse)
                any = true
            }
        }
        return any
    }

    /// "side by side", "in a 2×2 grid".
    static func shapeName(_ count: Int) -> String {
        let (columns, rows) = grid(count)
        return rows == 1 ? "side by side" : "in a \(columns)×\(rows) grid"
    }

    struct ScriptProblem: Error { let text: String }

    /// AppleScript's answer as text, or what went wrong (a refusal names the Automation setting).
    static func script(_ source: String) -> Result<String, ScriptProblem> {
        var error: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error {
            let number = error[NSAppleScript.errorNumber] as? Int ?? 0
            if number == -1743 {
                return .failure(ScriptProblem(text: "Murmur isn't allowed to control it (System Settings → Privacy & Security → Automation)"))
            }
            return .failure(ScriptProblem(text: error[NSAppleScript.errorMessage] as? String ?? "error \(number)"))
        }
        return .success(result?.stringValue ?? "")
    }

    /// The visible part of the screen the pointer is on, top-left origin.
    static func pointerScreenArea() -> CGRect {
        let primary = NSScreen.screens.first?.frame.height ?? 0
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return CGRect(x: 0, y: 25, width: 1440, height: 875) }
        return CGRect(x: visible.minX, y: primary - visible.maxY, width: visible.width, height: visible.height)
    }

    /// Up to `seconds` for the app to show `count` windows on this screen.
    @MainActor
    static func waitFor(_ app: NSRunningApplication, count: Int, seconds: Double = 3) async {
        for _ in 0..<Int(seconds * 10) where windows(of: app).count < count {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Runs AppleScript; nil when it worked, else what went wrong (a refusal names the Automation setting).
    static func runScript(_ source: String) -> String? {
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        guard let error else { return nil }
        let number = error[NSAppleScript.errorNumber] as? Int ?? 0
        let message = error[NSAppleScript.errorMessage] as? String ?? "error \(number)"
        if number == -1743 { return "not allowed to control it (System Settings → Privacy & Security → Automation)" }
        return message
    }

    /// How many windows sit where they were put (within a few points; apps may keep a minimum size).
    static func placedCount(_ windows: [AXUIElement], _ targets: [CGRect]) -> Int {
        zip(windows, targets).filter { window, target in
            guard let frame = frame(of: window) else { return false }
            return abs(frame.minX - target.minX) <= 24 && abs(frame.minY - target.minY) <= 24
                && frame.width <= target.width + 40 && frame.height <= target.height + 40
        }.count
    }

    /// A window's frame (top-left origin), as Accessibility reports it.
    public static func frame(of window: AXUIElement) -> CGRect? {
        var p: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &p) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &s) == .success, let p, let s else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &point)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }

    /// The app's "New Window" menu item ("New Window", "New Finder Window"; never an incognito or private one).
    static func newWindowItem(of app: NSRunningApplication) -> AXUIElement? {
        let element = AXUIElementCreateApplication(app.processIdentifier)
        func children(_ e: AXUIElement) -> [AXUIElement] {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &value) == .success else { return [] }
            return value as? [AXUIElement] ?? []
        }
        func title(_ e: AXUIElement) -> String {
            var value: CFTypeRef?
            AXUIElementCopyAttributeValue(e, kAXTitleAttribute as CFString, &value)
            return (value as? String) ?? ""
        }
        var bar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXMenuBarAttribute as CFString, &bar) == .success, let bar else {
            return nil
        }
        // Menu bar → its menus (File first) → each menu's items.
        for menuBarItem in children(bar as! AXUIElement) {
            for menu in children(menuBarItem) {
                for item in children(menu) where isNewWindow(title(item)) { return item }
            }
        }
        return nil
    }

    /// "New Window", "New Finder Window", "New Safari Window"; not "New Incognito Window", "New Private Window".
    public static func isNewWindow(_ title: String) -> Bool {
        let t = title.lowercased().trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("new "), t.hasSuffix("window") else { return false }
        return !["incognito", "private", "guest", "tab"].contains { t.contains($0) }
    }

    /// The app's ordinary windows (not minimised, not panels or sheets), front first.
    static func windows(of app: NSRunningApplication) -> [AXUIElement] {
        let element = AXUIElementCreateApplication(app.processIdentifier)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success,
              let all = value as? [AXUIElement] else { return [] }
        return all.filter { window in
            var role: CFTypeRef?, minimized: CFTypeRef?
            AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &role)
            AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimized)
            return (role as? String) == (kAXStandardWindowSubrole as String) && (minimized as? Bool) != true
        }
    }

    /// The visible part (below the menu bar, beside the Dock) of the screen the window is on, top-left origin.
    static func screenArea(for window: AXUIElement) -> CGRect {
        let primary = NSScreen.screens.first?.frame.height ?? 0
        var value: CFTypeRef?
        var point = CGPoint.zero
        if AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &value) == .success, let value {
            AXValueGetValue(value as! AXValue, .cgPoint, &point)
        }
        let flipped = CGPoint(x: point.x + 20, y: primary - point.y - 20)
        let screen = NSScreen.screens.first { $0.frame.contains(flipped) } ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return CGRect(x: 0, y: 25, width: 1440, height: 875) }
        return CGRect(x: visible.minX, y: primary - visible.maxY, width: visible.width, height: visible.height)
    }

    /// Size, place, then size again: some apps keep a window inside the screen as it moves. Nil when it worked.
    @discardableResult
    static func set(_ window: AXUIElement, _ frame: CGRect) -> String? {
        var size = frame.size, origin = frame.origin
        var results: [AXError] = []
        if let s = AXValueCreate(.cgSize, &size) { results.append(AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, s)) }
        if let p = AXValueCreate(.cgPoint, &origin) { results.append(AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, p)) }
        if let s = AXValueCreate(.cgSize, &size) { results.append(AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, s)) }
        guard let failed = results.first(where: { $0 != .success }) else { return nil }
        return "a window wouldn't move or resize (Accessibility error \(failed.rawValue))"
    }
}
