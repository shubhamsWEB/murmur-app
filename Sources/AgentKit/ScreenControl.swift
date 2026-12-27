import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenCaptureKit
import Vision

/// Murmur's eyes and hands in other apps, through Accessibility: what's in the front window (buttons, links, fields,
/// numbered), clicking one, typing, pressing keys. This is what lets a command go step by step through any app or
/// website ("open YouTube, search lofi and play the first video") instead of only the actions Murmur knows.
@MainActor
public enum ScreenControl {
    /// The elements of the last read, by number (1-based in what the model sees).
    private static var elements: [AXUIElement] = []
    /// The same, with their names and what each belongs to.
    static var listed: [ScreenOutline.Control<AXUIElement>] = []

    private static let roles: [String: String] = [
        "AXButton": "button", "AXLink": "link", "AXTextField": "text field", "AXTextArea": "text area",
        "AXComboBox": "combo box", "AXCheckBox": "checkbox", "AXRadioButton": "radio", "AXMenuItem": "menu item",
        "AXMenuButton": "menu button", "AXPopUpButton": "pop-up", "AXTab": "tab", "AXHeading": "heading",
        "AXSlider": "slider", "AXDisclosureTriangle": "disclosure", "AXRow": "row", "AXCell": "cell",
    ]

    // MARK: Reading

    /// The app you were last working in, other than Murmur: when Murmur's own window or panel is in front, that's
    /// the screen you mean.
    private static var lastOtherApp: NSRunningApplication?
    private static var watching: NSObjectProtocol?
    /// Asked for Screen Recording once this session (macOS shows its prompt only once anyway).
    private static var askedForScreenRecording = false

    /// Starts following which app is in front (called when Murmur starts, and again on every read).
    public static func watchFrontApp() {
        guard watching == nil else { return }
        remember(NSWorkspace.shared.frontmostApplication)
        watching = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { remember(app) }
        }
    }

    private static func remember(_ app: NSRunningApplication?) {
        guard let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        lastOtherApp = app
        if BrowserControl.browser(for: app) != nil { lastBrowserApp = app }
    }

    /// The browser you were in last (Chrome, Safari…), for "summarise this page" said from another app.
    public private(set) static var lastBrowserApp: NSRunningApplication?

    /// The app you're working in: the front one, or the one you were in when Murmur's own window is in front.
    public static func workingApp() -> NSRunningApplication? {
        watchFrontApp()
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier { return front }
        return lastOtherApp.flatMap { $0.isTerminated ? nil : $0 }
    }

    /// The title of the window you're looking at in the working app ("Movies", "interview.mp4", "Inbox – Gmail").
    public static func frontWindowTitle() -> String? {
        guard AXIsProcessTrusted(), let app = workingApp() else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = viewedWindow(of: app) ?? element(root, kAXFocusedWindowAttribute) else { return nil }
        return string(window, kAXTitleAttribute)
    }

    /// The window you're looking at in an app: of its windows on this desktop, the one under the pointer, else its
    /// frontmost. (Not "the app's first window": with videos on two desktops or screens, that was the other one.)
    /// Global coordinates, top-left origin, as Accessibility and AppleScript use.
    public static func viewedWindowBounds(of pid: pid_t) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        let mouse = NSEvent.mouseLocation
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let pointer = CGPoint(x: mouse.x, y: top - mouse.y)
        var frontmost: CGRect?
        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid, (info[kCGWindowLayer as String] as? Int) == 0,
                  let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dictionary), rect.width > 200, rect.height > 150 else { continue }
            if rect.contains(pointer) { return rect }
            if frontmost == nil { frontmost = rect }
        }
        return frontmost
    }

    /// That window as "x,y,width,height", for scripts that pick the matching window; "" when there's none.
    public static func viewedWindowArgument(of pid: pid_t) -> String {
        guard let rect = viewedWindowBounds(of: pid) else { return "" }
        return "\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))"
    }

    /// That window, through Accessibility.
    static func viewedWindow(of app: NSRunningApplication) -> AXUIElement? {
        guard let rect = viewedWindowBounds(of: app.processIdentifier) else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.5)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        return windows.first { window in
            guard let frame = frame(of: window) else { return false }
            return abs(frame.minX - rect.minX) < 10 && abs(frame.minY - rect.minY) < 10
                && abs(frame.width - rect.width) < 10 && abs(frame.height - rect.height) < 10
        }
    }

    /// Brings the window you're looking at to the front of its app, so keys go to it.
    public static func raiseViewedWindow(of app: NSRunningApplication) {
        guard let window = viewedWindow(of: app) else { return }
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
    }

    /// The app whose screen to read: the front one, or the one you were in when Murmur is in front.
    private static func targetApp() async -> NSRunningApplication? {
        watchFrontApp()
        guard let front = NSWorkspace.shared.frontmostApplication else { return lastOtherApp }
        guard front.processIdentifier == ProcessInfo.processInfo.processIdentifier else { return front }
        guard let other = lastOtherApp, !other.isTerminated else { return nil }
        // Murmur's window was in front: bring your app back, so clicks and keys land there too.
        other.activate()
        try? await Task.sleep(nanoseconds: 400_000_000)
        return other
    }

    /// The front window in reading order: what it says, and between the words what you can press or type into, numbered:
    /// `[7] button "Reply" of: Shalina Bhargava · Great work!…`. Fresh numbers every read. When the app doesn't share its contents
    /// through Accessibility (canvas apps, some Electron apps, pictures of text), the window's text is read from a
    /// capture of it instead (needs Screen Recording).
    /// `quick`: the look every command takes (CommandAgent.glance): the app you're in as it is (never brought
    /// forward), no settling wait, no picture of the window, a third of a second at most.
    public static func read(budget: Int = 14_000, quick: Bool = false) async -> String {
        await read(budget: budget, quick: quick, woken: false)
    }

    /// The window in front shares little through Accessibility (a canvas, a picture, a remote desktop), as of the
    /// last read of it: whether an action changed anything there is then judged by how it looks (`thumb`).
    public private(set) static var sharesLittle = false

    /// Presses a canvas page's "Enable accessibility" button (`CanvasPage`), as a screen reader does, and gives the
    /// page a moment to say what's on it. True when it was pressed.
    static func wake(_ sleeper: AXUIElement) async -> Bool {
        guard AXUIElementPerformAction(sleeper, kAXPressAction as CFString) == .success else { return false }
        try? await Task.sleep(nanoseconds: 900_000_000)
        return true
    }

    private static func read(budget: Int, quick: Bool, woken: Bool) async -> String {
        guard AXIsProcessTrusted() else { return "Murmur needs Accessibility permission to see the screen." }
        let front: NSRunningApplication?
        if quick { front = workingApp() } else { front = await targetApp() }
        guard let app = front else { return "No app is in front." }
        // A new read's numbers replace the last one's, even when nothing is read: never click by an old number in
        // another window.
        elements = []
        listed = []
        let root = AXUIElementCreateApplication(app.processIdentifier)
        // A hung app answers nothing: each question to it waits this long at most (not the system's six seconds).
        AXUIElementSetMessagingTimeout(root, quick ? 0.25 : 0.6)
        // Chrome and Electron apps build their page's accessibility tree only when an assistant asks for it (and
        // only then say which site they show, which the privacy check needs). The quick look leaves out "enhanced
        // interface", which upsets window animations and window managers.
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if !quick { AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
        if let refusal = ScreenGate.refusal(for: app) { return refusal }
        if !quick { try? await Task.sleep(nanoseconds: 250_000_000) }
        let deadline = Date().addingTimeInterval(quick ? 0.35 : 4)
        guard let window = viewedWindow(of: app) ?? element(root, kAXFocusedWindowAttribute)
                ?? element(root, kAXMainWindowAttribute) else {
            return "\(app.localizedName ?? "The front app") has no window open."
        }
        elements = []
        var lines = ["App: \(app.localizedName ?? "?") · Window: \(string(window, kAXTitleAttribute) ?? "untitled")"]
        if let focused = element(root, kAXFocusedUIElementAttribute) {
            lines.append("Keyboard focus: \(describe(focused) ?? "somewhere")")
        }
        // One list, words and controls together in reading order, every control with its own number and, when its
        // name repeats, whose it is (`ScreenOutline`).
        let (found, sleeper, areas) = outline(of: window, glance: quick, budget: budget)
        // A page drawn on a canvas, still silent: switched on, and read again now that it says what's on it.
        if !quick, !woken, let sleeper, await wake(sleeper) {
            let again = await read(budget: budget, quick: quick, woken: true)
            return again + "\n(This page is drawn on a canvas; Murmur switched its accessibility on to read it. Click its things by their [n].)"
        }
        listed = found.controls
        elements = found.controls.map(\.node)
        if let number = focusedNumber(), let focused = lines.lastIndex(where: { $0.hasPrefix("Keyboard focus: ") }) {
            lines[focused] = "Keyboard focus: " + ScreenOutline.line(listed[number - 1])
        }
        if !quick { sharesLittle = found.wordsInView < 200 }
        // Little or no text through Accessibility: read the window's pixels instead.
        if !quick, found.wordsInView < 200, let recognised = await recognisedText(of: app) {
            lines.append("Text on screen, read from a picture of it:")
            lines.append(BrainModel.redact(recognised, keepCodes: true))
        }
        lines.append(ScreenOutline.header)
        // Keys, codes, passwords and card numbers on the screen are taken out before a model sees them.
        lines.append(BrainModel.redact(found.text, keepCodes: !quick))
        if found.controls.isEmpty { lines.append("(Nothing to press or type into is visible.)") }
        if !found.complete { lines.append("(Not all of it was read: scroll, or read_everything, for the rest.)") }
        let scroller = areas.first { element($0.area, kAXVerticalScrollBarAttribute) != nil }?.area
        // Only what's in view was read: say when the window's list or document goes on past it, so the model scrolls
        // or reads it all instead of answering from the first screenful.
        if let area = scroller, let at = position(of: area) {
            if at < 0.97 {
                lines.append("More below: this is only the part in view (\(Int((at * 100).rounded()))% of the way down). "
                    + "scroll down, or read_everything to get all of it.")
            } else if at > 0.03 {
                lines.append("This is the end of it; there's more above (scroll up, or read_everything).")
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Seeing (screenshots)

    /// A screenshot of the window you're looking at, small enough to send to a vision model, with what's needed to
    /// turn a point on it back into a point on the screen.
    public struct Shot: @unchecked Sendable {
        public let image: CGImage
        public let jpeg: Data
        /// The image's size in pixels (what positions on it are measured in).
        public let width: Int
        public let height: Int
        /// The window on the screen (global, top-left origin, in points).
        public let frame: CGRect
        public let app: String
        public let window: String
        /// When it was taken: a position on it is out of date once the screen has changed since.
        public var taken = Date()

        /// The screen point for a pixel of the screenshot.
        public func screenPoint(x: Double, y: Double) -> CGPoint {
            CGPoint(x: frame.minX + x * frame.width / Double(width), y: frame.minY + y * frame.height / Double(height))
        }
    }

    /// The screenshot as a JPEG of at most `bytes`, for a place with a size limit (Murmur Cloud): as taken when it
    /// fits, else squeezed harder (its pixels, and so the positions on it, stay the same). Nil when it can't be.
    public static func jpeg(of shot: Shot, under bytes: Int) -> Data? {
        if !shot.jpeg.isEmpty, shot.jpeg.count <= bytes { return shot.jpeg }
        let picture = NSBitmapImageRep(cgImage: shot.image)
        for quality in [0.5, 0.35, 0.22] {
            if let data = picture.representation(using: .jpeg, properties: [.compressionFactor: quality]), data.count <= bytes {
                return data
            }
        }
        return nil
    }

    /// The latest screenshot: positions in click_at and scroll_at are on it.
    public private(set) static var lastShot: Shot?

    /// Takes a screenshot of the working app's window (longest side at most `maxSide` pixels). Nil without Screen
    /// Recording permission (asked for once) or with no window.
    /// `remember` false: a picture to keep (the screenshot tool), which positions aren't given on.
    public static func shoot(maxSide: CGFloat = 1280, remember: Bool = true) async -> Shot? {
        shotProblem = nil
        guard let app = await targetApp() else { shotProblem = "no app is in front"; return nil }
        if let refusal = ScreenGate.refusal(for: app) { shotProblem = refusal; return nil }
        guard let content = await shareableContent() else { return nil }
        do {
            guard let window = viewedWindow(of: app, in: content)
            else { shotProblem = "\(app.localizedName ?? "the app") has no window on screen"; return nil }
            let frame = window.frame
            let scale = min(NSScreen.main?.backingScaleFactor ?? 2, maxSide / max(frame.width, frame.height))
            let configuration = SCStreamConfiguration()
            configuration.width = max(1, Int(frame.width * scale))
            configuration.height = max(1, Int(frame.height * scale))
            configuration.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration)
            guard let jpeg = NSBitmapImageRep(cgImage: image)
                    .representation(using: .jpeg, properties: [.compressionFactor: 0.72]) else { return nil }
            let shot = Shot(image: image, jpeg: jpeg, width: image.width, height: image.height, frame: frame,
                            app: app.localizedName ?? "the app", window: window.title ?? "untitled")
            if remember { lastShot = shot }
            return shot
        } catch {
            shotProblem = "the capture failed: \(error.localizedDescription)"
            return nil
        }
    }

    /// The window you're looking at (under the pointer, else the front one), among those that can be captured; else
    /// the app's biggest. A match is the whole window, height too: an app's title-bar strip starts at the same
    /// corner with the same width, and a look at Claude once came back 1280×27 pixels (27 Dec).
    private static func viewedWindow(of app: NSRunningApplication, in content: SCShareableContent) -> SCWindow? {
        let windows = content.windows.filter {
            $0.owningApplication?.processID == app.processIdentifier && $0.windowLayer == 0
                && $0.frame.width > 80 && $0.frame.height > 80
        }
        let viewed = viewedWindowBounds(of: app.processIdentifier)
        return windows.first(where: { candidate in
            viewed.map { abs(candidate.frame.minX - $0.minX) < 4 && abs(candidate.frame.minY - $0.minY) < 4
                && abs(candidate.frame.width - $0.width) < 4 && abs(candidate.frame.height - $0.height) < 4 } ?? false
        }) ?? windows.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
    }

    /// A small grey picture of the window you're looking at (128 pixels wide, Murmur's own pointer and panels not in
    /// it), to tell whether an action changed what's on screen where Accessibility can't (`sharesLittle`,
    /// `PixelChange`). Nil without Screen Recording permission or a window.
    public static func thumb() async -> [UInt8]? {
        guard let app = workingApp(), ScreenGate.refusal(for: app) == nil, let content = await shareableContent(),
              let window = viewedWindow(of: app, in: content), window.frame.width > 0 else { return nil }
        let width = 128
        let height = max(1, Int((128 * window.frame.height / window.frame.width).rounded()))
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.showsCursor = false
        guard let image = try? await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration) else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? pixels : nil
    }

    /// A picture of the whole screen the working app's window is on (the main one when it has none), at full
    /// resolution, as it looks: every window on it. Nil without Screen Recording permission. With `maxSide`, scaled
    /// down and kept as a JPEG for a model to look at; `remember`: positions in click_at and the rest are on it.
    public static func shootScreen(maxSide: CGFloat? = nil, remember: Bool = false) async -> Shot? {
        shotProblem = nil
        if let app = workingApp(), let refusal = ScreenGate.refusal(for: app) { shotProblem = refusal; return nil }
        guard let content = await shareableContent() else { return nil }
        let viewed = workingApp().flatMap { viewedWindowBounds(of: $0.processIdentifier) }
        guard let display = content.displays.first(where: { display in
                  viewed.map { display.frame.contains(CGPoint(x: $0.midX, y: $0.midY)) } ?? false
              }) ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first
        else { shotProblem = "no screen to capture"; return nil }
        do {
            let backing = NSScreen.screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
            }?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
            let scale = maxSide.map { min(backing, $0 / CGFloat(max(display.width, display.height))) } ?? backing
            let configuration = SCStreamConfiguration()
            configuration.width = max(1, Int(CGFloat(display.width) * scale))
            configuration.height = max(1, Int(CGFloat(display.height) * scale))
            configuration.showsCursor = false
            // Without Murmur's own windows (its pill, its answer): they aren't what was asked for.
            // ...nor the windows of apps Murmur doesn't look at (a password manager, a banking app: ScreenGate).
            let own = content.windows.filter { window in
                guard let pid = window.owningApplication?.processID else { return false }
                if pid == ProcessInfo.processInfo.processIdentifier { return true }
                return NSRunningApplication(processIdentifier: pid).map { ScreenGate.refusal(for: $0) != nil } ?? false
            }
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(display: display, excludingWindows: own), configuration: configuration)
            let jpeg = maxSide == nil ? Data()
                : (NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.72]) ?? Data())
            let shot = Shot(image: image, jpeg: jpeg, width: image.width, height: image.height, frame: display.frame,
                            app: "the screen", window: "")
            if remember { lastShot = shot }
            return shot
        } catch {
            shotProblem = "the capture failed: \(error.localizedDescription)"
            return nil
        }
    }

    /// Why the last `shoot` came back empty, in a few words; nil when it worked.
    public private(set) static var shotProblem: String?

    /// The windows ScreenCaptureKit can capture, which is the real test of Screen Recording permission.
    /// CGPreflightScreenCaptureAccess isn't asked first: it can say no for an app that has the permission (after a
    /// rebuild re-signs it, or until it relaunches after the grant), and Murmur then asked again at every launch
    /// without ever trying. Only a refused capture counts as no permission; then macOS's prompt is shown, once a
    /// session.
    private static func shareableContent() async -> SCShareableContent? {
        do {
            return try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            shotProblem = "Screen Recording isn't allowed for this copy of Murmur (\(error.localizedDescription))"
            if !askedForScreenRecording {
                askedForScreenRecording = true
                _ = await Permissions.inFront { CGRequestScreenCaptureAccess() }
            }
            return nil
        }
    }

    /// The text in a picture (Vision, on this Mac), top to bottom.
    public static func recognise(_ image: CGImage) -> String? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return nil }
        let lines = (request.results ?? [])
            .sorted { $0.boundingBox.maxY > $1.boundingBox.maxY }
            .compactMap { $0.topCandidates(1).first?.string }
        let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// The text in a screenshot with where each line is, in its pixels: "Send at (640, 200)". What click_at needs when
    /// there's no vision model to describe the screen.
    public static func recognisedLines(_ shot: Shot, limit: Int = 4000) -> String? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        guard (try? VNImageRequestHandler(cgImage: shot.image).perform([request])) != nil else { return nil }
        let lines = (request.results ?? [])
            .sorted { (Int((1 - $0.boundingBox.midY) * 100), $0.boundingBox.minX)
                < (Int((1 - $1.boundingBox.midY) * 100), $1.boundingBox.minX) }
            .compactMap { observation -> String? in
                guard let text = observation.topCandidates(1).first?.string else { return nil }
                let box = observation.boundingBox   // 0–1, from the bottom-left
                let x = Int((box.midX * Double(shot.width)).rounded())
                let y = Int(((1 - box.midY) * Double(shot.height)).rounded())
                return "\(text) at (\(x), \(y))"
            }
        let text = lines.joined(separator: "\n")
        return text.isEmpty ? nil : String(text.prefix(limit))
    }

    /// What's under a point on the screen, as Accessibility names it ("button “Send”"): for the risk check before a
    /// click at a point, and to say what was clicked.
    public static func describe(at point: CGPoint) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        Pointer.stepAside()
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &found)
                == .success, let found else { return nil }
        // A label inside a button: name the button.
        var node: AXUIElement? = found
        for _ in 0..<3 {
            guard let current = node else { break }
            let role = string(current, kAXRoleAttribute) ?? ""
            if roles[role] != nil, role != "AXStaticText", let words = label(current, role: role) {
                return "\(roles[role] ?? "element") “\(words)”"
            }
            node = element(current, kAXParentAttribute)
        }
        return describe(found)
    }

    /// Clicks a point on the screen as a person would: the pointer glides there and clicks (twice for `double`, three
    /// times for `triple`, with the right button for `right`, holding `modifiers`). See `Pointer`.
    /// False when it didn't click (`Pointer.problem` says why: no permission, stopped, the user took the mouse).
    @discardableResult
    public static func click(at point: CGPoint, double: Bool = false, right: Bool = false, triple: Bool = false,
                             modifiers: CGEventFlags = []) async -> Bool {
        let clicked = await Pointer.click(at: point, count: triple ? 3 : double ? 2 : 1, button: right ? .right : .left,
                                          modifiers: modifiers)
        try? await Task.sleep(nanoseconds: 350_000_000)
        return clicked
    }

    /// Scrolls whatever is under a point on the screen (a screenful, or to the top or end).
    public static func scroll(at point: CGPoint, direction: String) async {
        let way = direction.lowercased()
        let pixels = way == "top" ? 20_000 : way == "bottom" || way == "end" ? -20_000 : way == "up" ? 600 : -600
        let source = CGEventSource(stateID: .combinedSessionState)
        source?.userData = Pointer.eventMark  // Murmur's own: never read as the user taking over
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 60_000_000)
        var left = pixels
        while left != 0 {
            let chunk = left > 0 ? min(left, 400) : max(left, -400)
            let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1,
                                wheel1: Int32(chunk) * wheelSign, wheel2: 0, wheel3: 0)
            event?.location = point
            event?.post(tap: .cghidEventTap)
            left -= chunk
            try? await Task.sleep(nanoseconds: 12_000_000)
        }
        try? await Task.sleep(nanoseconds: 450_000_000)
    }

    // MARK: Scrolling

    /// All of the front window's list, chat, feed, table or document, read the way a person would: scrolled through
    /// screen by screen to the end, each screenful's text joined to the last without the overlap. A model left to
    /// do this itself read one screen and answered ("you have 3 unread emails" with 40 more below).
    public struct Everything: Sendable {
        public let text: String
        /// Screenfuls read (1: it all fitted on the screen, nothing was out of view).
        public let screens: Int
        /// Read to the very end (else stopped at the limit, with more below).
        public let reachedEnd: Bool
    }

    /// `fromTop`: start at the top (a list, a document, settings); false: from where it's scrolled to now (a chat,
    /// where the newest is at the bottom). The window is put back where it was afterwards.
    public static func readEverything(fromTop: Bool = true, maxScreens: Int = 25,
                                      limit: Int = 24_000) async -> Result<Everything, ReadFailure> {
        guard AXIsProcessTrusted() else { return .failure(.message("Murmur needs Accessibility permission to see the screen.")) }
        guard let app = await targetApp() else { return .failure(.message("No app is in front.")) }
        if let refusal = ScreenGate.refusal(for: app) { return .failure(.message(refusal)) }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.6)
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        try? await Task.sleep(nanoseconds: 200_000_000)
        guard let window = viewedWindow(of: app) ?? element(root, kAXFocusedWindowAttribute)
                ?? element(root, kAXMainWindowAttribute) else {
            return .failure(.message("\(app.localizedName ?? "The front app") has no window open."))
        }
        let header = "App: \(app.localizedName ?? "?") · Window: \(string(window, kAXTitleAttribute) ?? "untitled")"
        let area = scrollArea(in: window)
        let container = area ?? window
        // A document (Notes, TextEdit, Mail's message, Pages): its whole text is there at once, scrolled or not.
        if let document = documentText(in: container), document.count > 400 {
            return .success(Everything(text: header + "\nThe whole document (\(document.count) characters):\n"
                + BrainModel.redact(String(document.prefix(limit)), keepCodes: true), screens: 1, reachedEnd: document.count <= limit))
        }
        let clip = frame(of: container)
        let started = position(of: container)
        if fromTop, started.map({ $0 > 0.005 }) ?? true {
            await scrollToEnd(container, top: true)
        }
        var lines: [String] = []
        var screens = 0
        var reachedEnd = false
        var unchanged = 0
        var useful = 0   // screens that brought something new
        while screens < maxScreens {
            screens += 1
            var screen = visibleLines(in: container, clip: clip)
            // Little or no text through Accessibility (canvas and some Electron apps): the window's pixels instead.
            if screen.joined().count < 60, let recognised = await recognisedText(of: app) {
                screen = PageDigest.lines(recognised)
            }
            let before = lines.count
            lines = PageDigest.merge(lines, screen)
            if lines.count > before { useful += 1 }
            if lines.reduce(0, { $0 + $1.count + 1 }) >= limit { break }
            let at = position(of: container)
            if let at, at >= 0.995 { reachedEnd = true; break }
            if at == nil {
                // No scroll bar to ask: the end is when a scroll brings nothing new, twice.
                unchanged = lines.count == before && screens > 1 ? unchanged + 1 : 0
                if unchanged >= 2 { reachedEnd = true; break }
            }
            let page = Int((clip?.height ?? 600) * 0.8)
            await wheel(container, by: -page)
            try? await Task.sleep(nanoseconds: 450_000_000)   // lists and feeds load more as they're reached
            if let at, let now = position(of: container), abs(now - at) < 0.0005 { reachedEnd = true; break }
        }
        // Back to where the user was (where the app lets its scroll bar be set; else it stays where reading ended).
        if let started { setPosition(container, started) }
        let text = String(lines.joined(separator: "\n").prefix(limit))
        let how = useful <= 1 ? "It all fits on the screen."
            : reachedEnd ? "Scrolled through all of it: \(useful) screens, \(fromTop ? "top" : "from where it was") to the very end."
            : "Scrolled through \(useful) screens; there's more below that wasn't read."
        return .success(Everything(text: header + "\n" + how + "\n" + BrainModel.redact(text, keepCodes: true), screens: useful,
                                   reachedEnd: reachedEnd))
    }

    public enum ReadFailure: Error, Sendable {
        case message(String)
        public var text: String {
            switch self { case .message(let text): return text }
        }
    }

    /// Scrolls the front window's list or document (the one around element `id` from the last read, else the
    /// biggest one in view): "down", "up" (a screenful), "top", "bottom". Says where it got to.
    public static func scroll(_ direction: String, around id: Int? = nil) async -> String {
        guard AXIsProcessTrusted() else { return "Murmur needs Accessibility permission to scroll." }
        guard let app = await targetApp() else { return "No app is in front." }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = viewedWindow(of: app) ?? element(root, kAXFocusedWindowAttribute) else {
            return "\(app.localizedName ?? "The front app") has no window open."
        }
        let container = scrollArea(in: window, around: id) ?? window
        let way = direction.lowercased().trimmingCharacters(in: .whitespaces)
        let before = position(of: container)
        let shownBefore = visibleLines(in: container, clip: frame(of: container))
        let page = Int((frame(of: container)?.height ?? 600) * 0.8)
        switch way {
        case "top", "bottom", "end", "start":
            await scrollToEnd(container, top: way == "top" || way == "start")
        case "up":
            await wheel(container, by: page)
        default:
            await wheel(container, by: -page)
        }
        try? await Task.sleep(nanoseconds: 450_000_000)
        let after = position(of: container)
        let upward = way == "up" || way == "top" || way == "start"
        if let before, let after, abs(after - before) < 0.0005 {
            return upward ? "Already at the top." : "Already at the end: there's nothing more below."
        }
        if before == nil, visibleLines(in: container, clip: frame(of: container)) == shownBefore {
            return upward ? "Nothing moved: it's at the top, or this part doesn't scroll."
                : "Nothing moved: it's at the end, or this part doesn't scroll (try another [n] inside the list)."
        }
        guard let after else { return "Scrolled \(way)." }
        if after >= 0.995 { return "Scrolled \(way): this is the end of it." }
        if after <= 0.005 { return "Scrolled \(way): this is the top." }
        return "Scrolled \(way) (now \(Int((after * 100).rounded()))% of the way down)."
    }

    /// The part of the window that scrolls: the scroll area around element `id` from the last read, else the biggest
    /// one in view that scrolls up and down (a chat, an inbox, a list, a document).
    private static func scrollArea(in window: AXUIElement, around id: Int? = nil) -> AXUIElement? {
        if let id, id >= 1, id <= elements.count {
            var node: AXUIElement? = elements[id - 1]
            for _ in 0..<40 {
                guard let current = node else { break }
                if string(current, kAXRoleAttribute) == "AXScrollArea" { return current }
                node = element(current, kAXParentAttribute)
            }
        }
        // Their contents are text and rows, not more scroll areas: not walked.
        let leaves: Set<String> = ["AXStaticText", "AXRow", "AXCell", "AXLink", "AXButton", "AXImage", "AXTextArea",
                                   "AXTextField", "AXMenuItem", "AXCheckBox", "AXRadioButton"]
        var best: (element: AXUIElement, size: CGFloat)?
        var queue = [window]
        var index = 0
        while index < queue.count, index < 3000 {
            let node = queue[index]
            index += 1
            let role = string(node, kAXRoleAttribute) ?? ""
            if leaves.contains(role) { continue }
            if role == "AXScrollArea", let box = frame(of: node), box.width > 80, box.height > 80, isOnScreen(node) {
                // One that scrolls up and down beats a bigger one that doesn't (a sidebar's, a toolbar's).
                let size = box.width * box.height * (element(node, kAXVerticalScrollBarAttribute) != nil ? 4 : 1)
                if size > (best?.size ?? 0) { best = (node, size) }
            }
            queue.append(contentsOf: children(node))
        }
        return best?.element
    }

    /// How far down it's scrolled, 0 (top) to 1 (end); nil when it has no scroll bar to ask (web content, a
    /// window), or nothing to scroll.
    private static func position(of area: AXUIElement) -> Double? {
        guard let bar = element(area, kAXVerticalScrollBarAttribute),
              let number = value(bar, kAXValueAttribute) as? NSNumber else { return nil }
        return min(max(number.doubleValue, 0), 1)
    }

    /// Scrolls straight to `to` (0 top, 1 end) through its scroll bar; false when the app doesn't allow it.
    @discardableResult
    private static func setPosition(_ area: AXUIElement, _ to: Double) -> Bool {
        guard let bar = element(area, kAXVerticalScrollBarAttribute) else { return false }
        return AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: to)) == .success
    }

    /// To the top or the end: through the scroll bar when the app allows it, else with the wheel, in big steps
    /// until it stops moving (lists that load more as they're reached keep going, up to a limit).
    private static func scrollToEnd(_ area: AXUIElement, top: Bool) async {
        if setPosition(area, top ? 0 : 1) {
            try? await Task.sleep(nanoseconds: 350_000_000)
            if let at = position(of: area), top ? at <= 0.005 : at >= 0.995 { return }
        }
        var last = visibleLines(in: area, clip: frame(of: area))
        // A long web page takes seconds to read again after each push: no more than six in all.
        let until = Date().addingTimeInterval(6)
        for _ in 0..<12 where Date() < until {
            await wheel(area, by: top ? 6000 : -6000)
            try? await Task.sleep(nanoseconds: 350_000_000)
            if let at = position(of: area), top ? at <= 0.005 : at >= 0.995 { break }
            let now = visibleLines(in: area, clip: frame(of: area))
            if now == last { break }
            last = now
        }
    }

    /// Positive: up (towards the top). Flipped once if the app turned out to scroll the other way.
    private static var wheelSign: Int32 = 1

    /// Scrolls `area` by `pixels` (positive up, negative down) with the scroll wheel, as a person would: the pointer
    /// goes over it for the moment it takes and comes back.
    private static func wheel(_ area: AXUIElement, by pixels: Int) async {
        guard pixels != 0, let box = frame(of: area) else { return }
        let point = CGPoint(x: box.midX, y: box.minY + min(box.height / 2, 300))
        let pointer = CGEvent(source: nil)?.location
        let source = CGEventSource(stateID: .combinedSessionState)
        source?.userData = Pointer.eventMark  // Murmur's own: never read as the user taking over
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 60_000_000)
        let before = position(of: area)
        var left = pixels
        while left != 0 {
            let chunk = left > 0 ? min(left, 400) : max(left, -400)
            let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1,
                                wheel1: Int32(chunk) * wheelSign, wheel2: 0, wheel3: 0)
            event?.location = point
            event?.post(tap: .cghidEventTap)
            left -= chunk
            try? await Task.sleep(nanoseconds: 12_000_000)
        }
        try? await Task.sleep(nanoseconds: 150_000_000)
        // Went the wrong way (the bar says so): the sign is the other way round here, and the scroll is done again.
        if let before, let after = position(of: area), abs(after - before) > 0.0005, (after < before) != (pixels > 0) {
            wheelSign = -wheelSign
            for _ in 0..<2 {
                var again = pixels
                while again != 0 {
                    let chunk = again > 0 ? min(again, 400) : max(again, -400)
                    let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1,
                                        wheel1: Int32(chunk) * wheelSign, wheel2: 0, wheel3: 0)
                    event?.location = point
                    event?.post(tap: .cghidEventTap)
                    again -= chunk
                    try? await Task.sleep(nanoseconds: 12_000_000)
                }
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        if let pointer {
            CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: pointer, mouseButton: .left)?
                .post(tap: .cghidEventTap)
        }
    }

    /// The text shown inside `container` right now, top to bottom (left to right on a line): what a person sees
    /// there. `clip`: the part of the screen it shows (things scrolled out of it are left out).
    private static func visibleLines(in container: AXUIElement, clip: CGRect?) -> [String] {
        var found: [(y: CGFloat, x: CGFloat, text: String)] = []
        var queue = [container]
        var index = 0
        while index < queue.count, index < 5000 {
            let node = queue[index]
            index += 1
            let role = string(node, kAXRoleAttribute) ?? ""
            let box = frame(of: node)
            if let box, let clip, !box.intersects(clip.insetBy(dx: -2, dy: -2)) {
                continue   // out of view, and so is everything in it
            }
            let inside = role == "AXStaticText" ? [] : children(node)
            // Text, and things that say what they are only by their label (a calendar's event, an image, an icon
            // button with no text inside it).
            let text = role == "AXStaticText"
                ? longString(node, kAXValueAttribute) ?? longString(node, kAXDescriptionAttribute)
                : inside.isEmpty && role != "AXTextArea" && role != "AXTextField" && role != "AXScrollBar"
                    ? (longString(node, kAXDescriptionAttribute) ?? longString(node, kAXTitleAttribute))
                        .flatMap { $0.count >= 3 ? $0 : nil }
                    : nil
            if let text, let box {
                found.append((box.minY, box.minX, text.replacingOccurrences(of: "\n", with: " ")))
            }
            queue.append(contentsOf: inside)
        }
        // Reading order: by line (to within a few points), then left to right.
        found.sort { (Int($0.y / 6), $0.x) < (Int($1.y / 6), $1.x) }
        var lines: [String] = []
        for item in found where lines.last != item.text { lines.append(item.text) }
        return lines
    }

    /// The whole text of a document shown in `container` (a text area's value is all of it, scrolled or not).
    private static func documentText(in container: AXUIElement) -> String? {
        var queue = [container]
        var index = 0
        var longest: String?
        while index < queue.count, index < 1500 {
            let node = queue[index]
            index += 1
            if string(node, kAXRoleAttribute) == "AXTextArea",
               let text = longString(node, kAXValueAttribute, max: 200_000), text.count > (longest?.count ?? 0) {
                longest = text
            }
            queue.append(contentsOf: children(node))
        }
        return longest
    }

    /// All the text of the web page in the front browser window, top to bottom, including what's scrolled out of view,
    /// through Accessibility. For when the browser won't let Murmur script its pages ("Allow JavaScript from Apple
    /// Events" off): `read()` gives only what's visible, and "summarise this" got the first screenful of a long page.
    /// Nil when there's no page (not a browser, or nothing in it).
    public static func readPage(limit: Int = 12_000) async -> String? {
        await readPage(limit: limit, woken: false)
    }

    private static func readPage(limit: Int, woken: Bool) async -> String? {
        guard AXIsProcessTrusted(), let app = await targetApp(), ScreenGate.refusal(for: app) == nil else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.6)
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        guard let window = viewedWindow(of: app) ?? element(root, kAXFocusedWindowAttribute) else { return nil }
        // The page: the window's web area (the browser's own toolbars and tabs are left out).
        var queue = [window]
        var index = 0
        var page: AXUIElement?
        while index < queue.count, index < 4000 {
            let node = queue[index]
            index += 1
            if string(node, kAXRoleAttribute) == "AXWebArea" { page = node; break }
            queue.append(contentsOf: children(node))
        }
        guard let page else { return nil }
        // Depth first, so the text comes in reading order.
        var stack = [page]
        var texts: [String] = []
        var length = 0
        var visited = 0
        while let node = stack.popLast(), visited < 30_000, length < limit {
            visited += 1
            let role = string(node, kAXRoleAttribute) ?? ""
            if role == "AXStaticText", let text = longString(node, kAXValueAttribute, max: 2000)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, texts.last != text {
                texts.append(text)
                length += text.count + 1
                continue
            }
            if role == "AXImage", let text = longString(node, kAXDescriptionAttribute), text.count >= 3 {
                texts.append("[image: \(text)]")
                length += text.count + 10
            }
            // A canvas page's way in: pressed, and the page read again now that it says what's on it.
            if !woken, role == "AXButton",
               CanvasPage.isSleeper(string(node, kAXDescriptionAttribute) ?? string(node, kAXTitleAttribute)), await wake(node) {
                return await readPage(limit: limit, woken: true)
            }
            // A named control (a grid cell, a switch, a field): its name and state, not only the text inside it.
            if let line = controlLine(node, role: role) {
                texts.append(line)
                length += line.count + 1
                continue
            }
            stack.append(contentsOf: children(node).reversed())
        }
        guard length > 0 else { return nil }
        let title = string(page, kAXTitleAttribute).map { "Page: \($0)\n" } ?? ""
        return title + String(texts.joined(separator: "\n").prefix(limit))
    }

    /// A control on a web page as one line, "Row 1, column 3, empty (cell)", "Notes (switch, off)", "Email (text
    /// field: \"a@b.com\")"; nil for one without a name, or with a lot of text in it (read as text, as before).
    private static func controlLine(_ node: AXUIElement, role: String) -> String? {
        let subrole = string(node, kAXSubroleAttribute) ?? ""
        let kind = ["AXSwitch", "AXToggle"].contains(subrole) ? subrole : role
        guard PageLines.kinds[kind] != nil else { return nil }
        let name = longString(node, kAXDescriptionAttribute, max: 160) ?? longString(node, kAXTitleAttribute, max: 160)
        guard let name else { return nil }
        var state: String?
        switch kind {
        case "AXCheckBox", "AXSwitch", "AXToggle", "AXRadioButton":
            state = PageLines.toggleState((value(node, kAXValueAttribute) as? NSNumber)?.intValue)
        case "AXTextField", "AXComboBox":
            state = longString(node, kAXValueAttribute, max: 200) ?? ""
        case "AXSlider":
            state = (value(node, kAXValueAttribute) as? NSNumber).map { "\($0)" }
        default:
            break
        }
        return PageLines.control(role: kind, name: name, inner: innerText(node), state: state)
    }

    /// The text inside an element, a few levels down, joined (up to about 100 characters: past that it's not a
    /// control's label but a block of text).
    private static func innerText(_ node: AXUIElement) -> String {
        var texts: [String] = []
        var level = children(node)
        var seen = 0
        for _ in 0..<4 where !level.isEmpty {
            var next: [AXUIElement] = []
            for child in level {
                seen += 1
                if seen > 40 { return texts.joined(separator: " ") + " …" }
                if string(child, kAXRoleAttribute) == "AXStaticText", let text = string(child, kAXValueAttribute) {
                    texts.append(text)
                    if texts.joined(separator: " ").count > 100 { return texts.joined(separator: " ") }
                }
                next.append(contentsOf: children(child))
            }
            level = next
        }
        return texts.joined(separator: " ")
    }

    /// What has the keyboard focus in the front app, with its state ("cell \"Row 1, column 3, empty\"", "checkbox
    /// \"Notes\" off"): part of telling whether a click did anything, when the page's text stays the same.
    /// Whether the element with the keyboard focus takes typed text (a text field or area, or inside an editable
    /// part of a web page). False for a cell, a button, a game's page; nil when it can't be told.
    public static func focusTakesText() -> Bool? {
        guard AXIsProcessTrusted() else { return nil }
        let system = AXUIElementCreateSystemWide()
        guard let focused = element(system, kAXFocusedUIElementAttribute) else { return nil }
        let role = string(focused, kAXRoleAttribute) ?? ""
        guard !role.isEmpty else { return nil }
        if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) { return true }
        if element(focused, "AXEditableAncestor") != nil { return true }
        return false
    }

    /// Whether the keyboard focus is a search, find or address box (what's typed there is looked up, not sent).
    public static func focusIsSearch() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let system = AXUIElementCreateSystemWide()
        guard let focused = element(system, kAXFocusedUIElementAttribute) else { return false }
        if string(focused, kAXRoleAttribute) == "AXSearchField" || string(focused, kAXSubroleAttribute) == "AXSearchField" {
            return true
        }
        let words = [kAXDescriptionAttribute, kAXTitleAttribute, kAXPlaceholderValueAttribute, kAXIdentifierAttribute]
            .compactMap { string(focused, $0) }.joined(separator: " ")
        return isSearchName(words)
    }

    /// A field named for searching, finding or an address ("Search", "Find in page", "Address and search bar", "q").
    public nonisolated static func isSearchName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces).lowercased()
        if ["q", "query", "url"].contains(trimmed) { return true }
        return name.range(of: #"(?i)\b(search|find|filter|address|url|query|look ?up|go to)\b|खोज"#, options: .regularExpression) != nil
    }

    public static func focusSignature() -> String {
        guard AXIsProcessTrusted() else { return "" }
        let system = AXUIElementCreateSystemWide()
        guard let focused = element(system, kAXFocusedUIElementAttribute) else { return "" }
        var parts = [describe(focused) ?? ""]
        if let number = value(focused, kAXValueAttribute) as? NSNumber { parts.append("\(number)") }
        else if let text = string(focused, kAXValueAttribute) { parts.append(text) }
        if let selected = value(focused, kAXSelectedAttribute) as? NSNumber { parts.append("selected \(selected)") }
        return parts.joined(separator: " ")
    }

    /// The text in a picture of the app's front window (Vision, on this Mac). Nil without Screen Recording
    /// permission (asked for once), or when there's nothing to read.
    private static func recognisedText(of app: NSRunningApplication) async -> String? {
        guard let content = await shareableContent() else { return nil }
        do {
            let windows = content.windows.filter {
                $0.owningApplication?.processID == app.processIdentifier && $0.windowLayer == 0 && $0.frame.width > 80
            }
            guard let window = windows.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
            else { return nil }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let configuration = SCStreamConfiguration()
            let scale = NSScreen.main?.backingScaleFactor ?? 2
            configuration.width = Int(window.frame.width * scale)
            configuration.height = Int(window.frame.height * scale)
            configuration.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            return recognise(image)
        } catch {
            return nil
        }
    }

    // MARK: Acting

    /// Clicks the button or link whose words best match `text`, found anywhere in the front window, not only among
    /// the first things a read lists: a web app like Gmail has hundreds, and "Sent" in its sidebar wasn't among
    /// them. The same words first, then words that start with them ("Sent 3" for "Sent"), then ones that contain
    /// them; links and buttons before other things, ones on screen first. On a web page clicked with the pointer
    /// (scrolled into view first, when nothing covers it), elsewhere pressed through Accessibility, else the pointer
    /// (`clickElement`). browser_click uses it when the page can't be scripted.
    public static func click(labeled text: String) async -> String {
        await click(labeled: text, atLeast: 1) ?? "Nothing on the screen says “\(text)”. read_screen to see what's there, or scroll."
    }

    /// The same, only for a control whose words match at least `atLeast` (`matchScore`): 3 is the same words, or
    /// starting with them as a word ("Roma, 2 unread messages" for "Roma"). Nil when there's no such control.
    static func click(labeled text: String, atLeast: Int) async -> String? {
        guard AXIsProcessTrusted() else { return "Murmur needs Accessibility permission to click." }
        guard !folded(text).isEmpty else { return "Say what to click." }
        guard let hit = await find(labeled: text, atLeast: atLeast) else { return nil }
        let (found, app) = hit
        let what = describe(found) ?? "“\(text)”"
        guard await clickElement(found, in: app) else { return Pointer.problem ?? "Couldn't click \(what)." }
        try? await Task.sleep(nanoseconds: 700_000_000)
        return "Clicked \(what)."
    }

    /// The control in the front window whose words best match `text` (at least `atLeast`, `matchScore`), and its app.
    static func find(labeled text: String, atLeast: Int) async -> (AXUIElement, NSRunningApplication)? {
        guard AXIsProcessTrusted() else { return nil }
        let want = folded(text)
        guard !want.isEmpty, let app = await targetApp() else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.6)
        let deadline = Date().addingTimeInterval(3)
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        guard let window = viewedWindow(of: app) ?? element(root, kAXFocusedWindowAttribute) else { return nil }
        let pressable: Set<String> = [
            "AXLink", "AXButton", "AXTab", "AXMenuItem", "AXMenuButton", "AXRadioButton", "AXCheckBox",
            "AXPopUpButton", "AXDisclosureTriangle", "AXTreeItem", "AXRow", "AXCell", "AXImage",
        ]
        var best: (element: AXUIElement, score: Int)?
        var queue = [window]
        var index = 0
        while index < queue.count, index < 25_000 {
            if index % 100 == 0, Date() > deadline { break }
            let node = queue[index]
            index += 1
            let role = string(node, kAXRoleAttribute) ?? ""
            if pressable.contains(role), let words = label(node, role: role) {
                let match = matchScore(folded(words), want)
                if match >= atLeast, match > 0 {
                    let score = match * 10 + (role == "AXLink" || role == "AXButton" ? 2 : 0) + (isOnScreen(node) ? 1 : 0)
                    if score > (best?.score ?? 0) { best = (node, score) }
                }
                // A link's or button's children are its label.
                if role == "AXLink" || role == "AXButton" { continue }
            }
            queue.append(contentsOf: children(node))
        }
        return best.map { ($0.element, app) }
    }

    /// A heading in the front window that reads exactly `text`: in a chat app, the name at the top of the open chat.
    static func hasHeading(_ text: String) async -> Bool {
        let want = folded(text)
        guard !want.isEmpty, AXIsProcessTrusted(), let app = await targetApp() else { return false }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = viewedWindow(of: app) ?? element(root, kAXFocusedWindowAttribute) else { return false }
        var queue = [window]
        var index = 0
        while index < queue.count, index < 10_000 {
            let node = queue[index]
            index += 1
            if string(node, kAXRoleAttribute) == "AXHeading", let words = label(node, role: "AXHeading"),
               folded(words) == want {
                return true
            }
            queue.append(contentsOf: children(node))
        }
        return false
    }

    /// Lowercased, quotes and punctuation dropped, spaces collapsed: "“Sent”" → "sent".
    nonisolated static func folded(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: #"[“”"'‘’.,:;!?()\[\]]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// How well a control's words match what to click: 4 the same, 3 starting with it as a word ("sent 3"),
    /// 2 starting with it, 1 containing it as a word, 0 not at all.
    nonisolated static func matchScore(_ words: String, _ want: String) -> Int {
        LabelMatch.score(words, want)
    }

    /// Puts the cursor in the field whose label or placeholder contains `name`; with no name (or no match), the
    /// focused field, else a search field, else the first field. Returns whether there was one.
    public static func focusField(named name: String) async -> Bool {
        _ = await read()
        let editable = elements.enumerated().filter { _, element in
            let role = string(element, kAXRoleAttribute) ?? ""
            return role == "AXTextField" || role == "AXTextArea" || role == "AXComboBox"
                || string(element, kAXSubroleAttribute) == "AXSearchField"
        }
        func label(_ element: AXUIElement) -> String {
            [string(element, kAXDescriptionAttribute), string(element, "AXPlaceholderValue"),
             string(element, kAXTitleAttribute)].compactMap { $0 }.joined(separator: " ")
        }
        // The page's own fields only, never the browser's address bar (22 Dec: "Filter files..." wasn't found on GitHub,
        // whose box says "Filter files…", and the text went into "Address and search bar", again and again).
        var inPage = editable.map { $0.element }.filter(inWebPage)
        if FieldMatch.best(for: name, among: inPage.map(label)) == nil,
           let app = workingApp(), let window = viewedWindow(of: app) ?? focusedWindow(of: app) {
            // The last read lists what's in view first and stops at a limit: the rest of the page's fields too.
            inPage = textBoxes(in: window).filter(inWebPage)
        }
        guard let index = FieldMatch.best(for: name, among: inPage.map(label)) else { return false }
        let target = inPage[index]
        if let point = await pointerTarget(target) { await mouseClick(at: point) }
        AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        try? await Task.sleep(nanoseconds: 250_000_000)
        // The keyboard has to be in the page: text pasted anywhere else would go to the wrong place.
        guard let focused = self.element(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) else { return true }
        return inWebPage(focused)
    }

    /// The names of the text fields on the page in front, for a message that says what there is to type into.
    public static func pageFieldNames() -> [String] {
        guard let app = workingApp(), let window = viewedWindow(of: app) ?? focusedWindow(of: app) else { return [] }
        return textBoxes(in: window).filter(inWebPage).compactMap {
            string($0, "AXPlaceholderValue") ?? string($0, kAXDescriptionAttribute) ?? string($0, kAXTitleAttribute)
        }.prefix(8).map { $0 }
    }

    /// Puts the cursor in a chat's message box: the text box whose label says it's for a message ("Type a message",
    /// "Compose message"), else the lowest one in the window that isn't a search field. Clicking a chat leaves the focus
    /// on the chat's name: a paste then went nowhere and Return opened the contact's details. The box is clicked
    /// like a person would (WhatsApp ignores being focused programmatically). read_screen's list can miss a box that
    /// has only just appeared, so the whole window is searched too, and it tries twice while the chat settles.
    public static func focusComposer() async -> Bool {
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 700_000_000) }
            _ = await read()
            var boxes = elements.filter(isMessageBox)
            if boxes.isEmpty, let app = workingApp(), let window = viewedWindow(of: app) ?? focusedWindow(of: app) {
                boxes = textBoxes(in: window).filter(isMessageBox)
            }
            func label(_ element: AXUIElement) -> String {
                [string(element, kAXDescriptionAttribute), string(element, "AXPlaceholderValue"),
                 string(element, kAXTitleAttribute)].compactMap { $0 }.joined(separator: " ").lowercased()
            }
            let named = boxes.first { box in ["message", "type", "compose", "write", "reply"].contains { label(box).contains($0) } }
            let lowest = boxes.max { (frame(of: $0)?.minY ?? 0) < (frame(of: $1)?.minY ?? 0) }
            guard let pick = named ?? lowest else { continue }
            if let point = center(of: pick) { await mouseClick(at: point) }
            AXUIElementSetAttributeValue(pick, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            try? await Task.sleep(nanoseconds: 300_000_000)
            return true
        }
        return false
    }

    /// A text box someone types a message into: a text field or area that isn't a search field.
    private static func isMessageBox(_ element: AXUIElement) -> Bool {
        let role = string(element, kAXRoleAttribute) ?? ""
        guard role == "AXTextField" || role == "AXTextArea" else { return false }
        if string(element, kAXSubroleAttribute) == "AXSearchField" { return false }
        let label = [string(element, kAXDescriptionAttribute), string(element, "AXPlaceholderValue"),
                     string(element, kAXTitleAttribute)].compactMap { $0 }.joined(separator: " ").lowercased()
        return !label.contains("search")
    }

    /// Every text field and area in a window (at most a few thousand elements are looked at).
    private static func textBoxes(in window: AXUIElement) -> [AXUIElement] {
        var found: [AXUIElement] = []
        var queue = [window]
        var seen = 0
        while !queue.isEmpty, seen < 4000 {
            let element = queue.removeFirst()
            seen += 1
            let role = string(element, kAXRoleAttribute) ?? ""
            if role == "AXTextField" || role == "AXTextArea" { found.append(element) }
            queue += children(element)
        }
        return found
    }

    static func focusedWindow(of app: NSRunningApplication) -> AXUIElement? {
        element(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute)
    }

    /// Whether `text` arrived where the keyboard is: true or false when the focused box can be read; false when the
    /// focus is on something that takes no text (a button, a list row: the paste went nowhere); nil when it can't be
    /// told (web editors and some apps don't share their text).
    public static func focusedTextContains(_ text: String) -> Bool? {
        guard AXIsProcessTrusted() else { return nil }
        let system = AXUIElementCreateSystemWide()
        guard let focused = element(system, kAXFocusedUIElementAttribute) else { return nil }
        let role = string(focused, kAXRoleAttribute) ?? ""
        if ["AXButton", "AXRow", "AXCell", "AXList", "AXTable", "AXOutline", "AXMenuItem", "AXImage", "AXLink"]
            .contains(role) { return false }
        guard ["AXTextField", "AXTextArea", "AXComboBox"].contains(role),
              let typed = value(focused, kAXValueAttribute) as? String else { return nil }
        // Apps reformat what's pasted (rich text, smart quotes): look for the start of its first line.
        let first = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let probe = String(first.trimmingCharacters(in: .whitespaces).prefix(40))
        guard !probe.isEmpty else { return nil }
        func plain(_ s: String) -> String {
            s.lowercased().replacingOccurrences(of: #"[^\p{L}\p{N}]+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
        }
        return plain(typed).contains(plain(probe))
    }

    /// The keyboard focus is in a text box in the working app (not a button or a list).
    public static func focusIsEditable() -> Bool {
        guard AXIsProcessTrusted(), let app = workingApp() else { return false }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let focused = element(root, kAXFocusedUIElementAttribute) else { return false }
        return ["AXTextField", "AXTextArea", "AXComboBox"].contains(string(focused, kAXRoleAttribute) ?? "")
    }

    /// Presses the menu item called `title` anywhere in `app`'s menu bar, unless it's already ticked: a setting with
    /// no other way in ("Allow JavaScript from Apple Events"). Returns whether it was pressed (or already on).
    public static func turnOnMenuItem(titled title: String, in app: NSRunningApplication) async -> Bool {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let bar = element(root, kAXMenuBarAttribute) else { return false }
        var queue: [(node: AXUIElement, depth: Int)] = [(bar, 0)]
        var seen = 0
        while !queue.isEmpty, seen < 6000 {
            let (node, depth) = queue.removeFirst()
            for child in children(node) {
                seen += 1
                if string(child, kAXRoleAttribute) == "AXMenuItem", string(child, kAXTitleAttribute) == title {
                    if let mark = string(child, "AXMenuItemMarkChar"), !mark.isEmpty { return true }   // already on
                    return AXUIElementPerformAction(child, kAXPressAction as CFString) == .success
                }
                if depth < 7 { queue.append((child, depth + 1)) }
            }
        }
        return false
    }

    /// What element `id` is, for asking before a risky click.
    public static func name(of id: Int) -> String? {
        guard id >= 1, id <= elements.count else { return nil }
        return describe(elements[id - 1])
    }

    public static func click(_ id: Int) async -> String {
        guard id >= 1, id <= elements.count else { return "There's no [\(id)]. Read the screen again." }
        let target = elements[id - 1]
        let what = listed.indices.contains(id - 1) ? listed[id - 1].described : describe(target) ?? "[\(id)]"
        guard await clickElement(target, in: workingApp()) else { return Pointer.problem ?? "Couldn't click \(what)." }
        try? await Task.sleep(nanoseconds: 400_000_000)
        return "Clicked \(what)."
    }

    /// Puts the cursor in field `id` (a click, which web pages need, then Accessibility focus).
    public static func focus(_ id: Int) async -> Bool {
        guard id >= 1, id <= elements.count else { return false }
        let target = elements[id - 1]
        // Scrolled into view first, and clicked only where nothing else is over it: the list has fields that are out of
        // view, and a click where one would be lands on a toolbar, the Dock or another app.
        let web = inWebPage(target)
        if let point = await pointerTarget(target) {
            await mouseClick(at: point)
        } else if !web, isOnScreen(target), let middle = center(of: target) {
            await mouseClick(at: middle)
        }
        AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        try? await Task.sleep(nanoseconds: 250_000_000)
        // The keyboard has to be in the page: what's typed anywhere else would go to the wrong place.
        guard web, let focused = self.element(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) else { return true }
        return inWebPage(focused)
    }

    /// "return", "cmd+l", "cmd+shift+n", "down", "tab", "escape", "space".
    public static func press(_ combo: String) -> String {
        let parts = combo.lowercased().replacingOccurrences(of: " ", with: "").split(separator: "+").map(String.init)
        var flags: CGEventFlags = []
        var key: CGKeyCode?
        for part in parts {
            switch part {
            case "cmd", "command", "⌘": flags.insert(.maskCommand)
            case "shift", "⇧": flags.insert(.maskShift)
            case "ctrl", "control", "⌃": flags.insert(.maskControl)
            case "opt", "option", "alt", "⌥": flags.insert(.maskAlternate)
            default: key = keyCodes[part]
            }
        }
        // One character that isn't a named key, or is a capital ("_", "U", "@", "é"): typed as that character,
        // whatever the keyboard layout. (A file's path pressed key by key had a "_" and capitals in it.)
        let single = combo.trimmingCharacters(in: .whitespaces)
        if single.count == 1, flags.isEmpty, key == nil || single != single.lowercased() {
            MacActions.typeCharacters(single)
            return "Pressed \(combo)."
        }
        guard let key else { return "I don't know the key in \"\(combo)\"." }
        MacActions.postKey(key, flags: flags)
        return "Pressed \(combo)."
    }

    // MARK: Browser tabs and file choosers, through Accessibility

    /// The tabs in the app's front window as its tab strip names them (Chrome, Safari and the rest show each as a
    /// radio button in a tab group). For when the browser can't be asked by Apple Events.
    static func tabButtons(of app: NSRunningApplication) -> [(title: String, button: AXUIElement)] {
        guard AXIsProcessTrusted(), let window = viewedWindow(of: app) ?? focusedWindow(of: app) else { return [] }
        var found: [(title: String, button: AXUIElement)] = []
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var seen = 0
        while !queue.isEmpty, seen < 600, found.isEmpty {
            let (node, depth) = queue.removeFirst()
            for child in children(node) {
                seen += 1
                let role = string(child, kAXRoleAttribute) ?? ""
                if role == "AXWebArea" { continue }          // the page's own tabs aren't the browser's
                if role == "AXTabGroup" {
                    var tabs: [(title: String, button: AXUIElement)] = []
                    for tab in children(child) where string(tab, kAXRoleAttribute) == "AXRadioButton" {
                        if let title = string(tab, kAXTitleAttribute) ?? string(tab, kAXDescriptionAttribute) {
                            tabs.append((title: title, button: tab))
                        }
                    }
                    if !tabs.isEmpty { found = tabs; break }
                }
                if depth < 6 { queue.append((child, depth + 1)) }
            }
        }
        return found
    }

    /// Presses the tab whose title has these words (or tab number `n`). Nil when there's no such tab to press.
    static func pressTab(_ which: String, of app: NSRunningApplication) -> String? {
        let tabs = tabButtons(of: app)
        guard !tabs.isEmpty else { return nil }
        let want = folded(which)
        let index = Int(which.trimmingCharacters(in: .whitespaces)).map { $0 - 1 }
            ?? tabs.firstIndex { folded($0.title).contains(want) }
        guard let index, tabs.indices.contains(index) else { return nil }
        guard AXUIElementPerformAction(tabs[index].button, kAXPressAction as CFString) == .success else { return nil }
        return tabs[index].title
    }

    /// Whether a file chooser (an Open panel: "Open", "Choose", "Upload") is up in the app, as a window or a sheet:
    /// what a page's Attach or Upload button brings up. Its Cancel button, and a button that opens, in a dialog.
    static func fileChooserIsOpen(in app: NSRunningApplication) -> Bool {
        fileChooser(in: app) != nil
    }

    /// Closes the app's file chooser by its own Cancel button (pressed through Accessibility, so it works whether
    /// or not the chooser has the keyboard). False when there's none, or it wouldn't be pressed.
    @discardableResult
    static func cancelFileChooser(in app: NSRunningApplication) -> Bool {
        guard let panel = fileChooser(in: app) else { return false }
        var queue: [(AXUIElement, Int)] = [(panel, 0)]
        var seen = 0
        while !queue.isEmpty, seen < 500 {
            let (node, depth) = queue.removeFirst()
            for child in children(node) {
                seen += 1
                if string(child, kAXRoleAttribute) == "AXButton",
                   (string(child, kAXTitleAttribute) ?? "").lowercased() == "cancel" {
                    return AXUIElementPerformAction(child, kAXPressAction as CFString) == .success
                }
                if depth < 5 { queue.append((child, depth + 1)) }
            }
        }
        return false
    }

    /// Gives the app's file chooser the keyboard: the app in front, the chooser's window raised and made the main
    /// one. Keys pressed next go to it.
    static func focusFileChooser(in app: NSRunningApplication) {
        guard let panel = fileChooser(in: app) else { return }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(appElement, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        // A sheet belongs to its window; the window is what's raised.
        let window = string(panel, kAXRoleAttribute) == "AXSheet" ? (element(panel, kAXParentAttribute) ?? panel) : panel
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
    }

    /// The app's file chooser, when one is up: the window or sheet itself.
    static func fileChooser(in app: NSRunningApplication) -> AXUIElement? {
        guard AXIsProcessTrusted() else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        var windows = (value(appElement, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        if let focused = focusedWindow(of: app) { windows.insert(focused, at: 0) }
        let opens: Set<String> = ["open", "choose", "upload", "select", "choose for upload", "attach", "insert", "import"]
        for window in windows.prefix(6) {
            // The window itself, or a sheet on it.
            let panels = [window] + children(window).filter { string($0, kAXRoleAttribute) == "AXSheet" }
            for panel in panels {
                let identifier = (string(panel, "AXIdentifier") ?? "").lowercased()
                if identifier.contains("open-panel") || identifier.contains("openpanel") { return panel }
                let isDialog = string(panel, kAXRoleAttribute) == "AXSheet"
                    || ["AXDialog", "AXSystemDialog"].contains(string(panel, kAXSubroleAttribute) ?? "")
                    || opens.contains((string(panel, kAXTitleAttribute) ?? "").lowercased())
                guard isDialog else { continue }
                var cancel = false, open = false, browser = false
                var queue: [(AXUIElement, Int)] = [(panel, 0)]
                var seen = 0
                while !queue.isEmpty, seen < 500 {
                    let (node, depth) = queue.removeFirst()
                    for child in children(node) {
                        seen += 1
                        let role = string(child, kAXRoleAttribute) ?? ""
                        if role == "AXButton" {
                            let title = (string(child, kAXTitleAttribute) ?? "").lowercased()
                            if title == "cancel" { cancel = true }
                            if opens.contains(title) { open = true }
                        }
                        if ["AXOutline", "AXBrowser", "AXSplitGroup", "AXTable"].contains(role) { browser = true }
                        if depth < 5, role != "AXWebArea" { queue.append((child, depth + 1)) }
                    }
                    if cancel && open && browser { return panel }
                }
            }
        }
        return nil
    }

    // MARK: Accessibility helpers

    static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
    }

    static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        let text = (value(element, attribute) as? String)?
            .replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return text?.isEmpty == false ? String(text!.prefix(90)) : nil
    }

    /// Text as it is, up to `max` characters (a paragraph, not just a label).
    private static func longString(_ element: AXUIElement, _ attribute: String, max: Int = 500) -> String? {
        let text = (value(element, attribute) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let text, !text.isEmpty else { return nil }
        return String(text.prefix(max))
    }

    private static func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let found = value(element, attribute), CFGetTypeID(found) == AXUIElementGetTypeID() else { return nil }
        return (found as! AXUIElement)
    }

    static func children(_ element: AXUIElement) -> [AXUIElement] {
        (value(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    /// Its title, description, placeholder or value, or the text inside it (a web link's words).
    static func label(_ element: AXUIElement, role: String) -> String? {
        if let title = string(element, kAXTitleAttribute) { return title }
        if let description = string(element, kAXDescriptionAttribute) { return description }
        if let placeholder = string(element, "AXPlaceholderValue") { return placeholder }
        if role != "AXTextField", role != "AXTextArea", let text = string(element, kAXValueAttribute) { return text }
        var texts: [String] = []
        var level = children(element)
        for _ in 0..<3 where texts.isEmpty {
            var next: [AXUIElement] = []
            for child in level.prefix(12) {
                if let text = string(child, kAXValueAttribute) ?? string(child, kAXTitleAttribute)
                    ?? string(child, kAXDescriptionAttribute) { texts.append(text) }
                next.append(contentsOf: children(child))
            }
            level = next
        }
        let joined = texts.joined(separator: " ")
        return joined.isEmpty ? nil : String(joined.prefix(90))
    }

    private static func describe(_ element: AXUIElement) -> String? {
        let role = string(element, kAXRoleAttribute) ?? ""
        let kind = roles[role] ?? "element"
        return label(element, role: role).map { "\(kind) \"\($0)\"" } ?? kind
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        guard let position = value(element, kAXPositionAttribute), let size = value(element, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var extent = CGSize.zero
        AXValueGetValue(position as! AXValue, .cgPoint, &point)
        AXValueGetValue(size as! AXValue, .cgSize, &extent)
        return CGRect(origin: point, size: extent)
    }

    private static func center(of element: AXUIElement) -> CGPoint? {
        guard let frame = frame(of: element), frame.width > 0, frame.height > 0 else { return nil }
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    /// Inside some screen (scrolled-away page parts are left out). Elements without a frame count as visible.
    private static func isOnScreen(_ element: AXUIElement) -> Bool {
        guard let frame = frame(of: element) else { return true }
        if frame.width <= 1 || frame.height <= 1 { return false }
        // Each display's bounds, in the same top-left coordinates as Accessibility (a display above or left of the
        // main one has negative ones).
        return displayBounds().contains { $0.insetBy(dx: -2, dy: -40).intersects(frame) }
    }

    private static var displays: (bounds: [CGRect], at: Date)?
    static func displayBounds() -> [CGRect] {
        if let displays, Date().timeIntervalSince(displays.at) < 2 { return displays.bounds }
        let bounds = activeDisplayBounds()
        displays = (bounds, Date())
        return bounds
    }

    private static func activeDisplayBounds() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
    }

    @discardableResult
    private static func mouseClick(at point: CGPoint) async -> Bool {
        await Pointer.click(at: point)
    }

    /// The app whose window is at `point` (its bundle id), as Accessibility sees it.
    public static func appID(at point: CGPoint) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        Pointer.stepAside()
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &found)
                == .success, let found else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(found, &pid)
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    // MARK: The pointer on a page

    /// Inside a web page (a browser's, or an app built on one): there a click with the pointer is the user's own to
    /// the page, where Accessibility's press is a script's click, which menus, drop-downs and editors built with
    /// React or Vue often ignore.
    static func inWebPage(_ element: AXUIElement) -> Bool {
        var node: AXUIElement? = element
        for _ in 0..<60 {
            guard let current = node else { return false }
            if string(current, kAXRoleAttribute) == "AXWebArea" { return true }
            node = self.element(current, kAXParentAttribute)
        }
        return false
    }

    /// Where to click `element` with the pointer: its middle, once it's scrolled into view, when that point is on
    /// the screen and nothing else is over it there (a pop-up, another window, Murmur's own panel). Nil otherwise.
    static func pointerTarget(_ element: AXUIElement) async -> CGPoint? {
        // Scrolled into view only when it isn't (a scroll moves the page out from under a hover menu).
        if !isOnScreen(element) {
            AXUIElementPerformAction(element, "AXScrollToVisible" as CFString)
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        guard isOnScreen(element), let point = center(of: element), reaches(element, at: point) else { return nil }
        return point
    }

    /// Whether a click at `point` lands on `element`: what's there is it, or inside it, or a small wrapper right
    /// around it. Anything else there (a pop-up, a banner, another window, Murmur's own panel) means it's covered.
    static func reaches(_ element: AXUIElement, at point: CGPoint) -> Bool {
        Pointer.stepAside()
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &found)
                == .success, let found else { return false }
        var foundPid: pid_t = 0, targetPid: pid_t = 0
        AXUIElementGetPid(found, &foundPid)
        AXUIElementGetPid(element, &targetPid)
        guard foundPid == targetPid, foundPid != ProcessInfo.processInfo.processIdentifier else { return false }
        var node: AXUIElement? = found
        for _ in 0..<30 {
            guard let current = node else { break }
            if CFEqual(current, element) { return true }
            node = self.element(current, kAXParentAttribute)
        }
        // Accessibility sometimes answers with a small wrapper around it (not the whole page, not a big container:
        // that's what an overlay with nothing of its own to say looks like).
        var up: AXUIElement? = self.element(element, kAXParentAttribute)
        for _ in 0..<2 {
            guard let current = up else { break }
            if CFEqual(current, found) {
                guard string(found, kAXRoleAttribute) != "AXWebArea", let outer = frame(of: found),
                      let inner = frame(of: element) else { return false }
                return outer.width * outer.height <= max(1, inner.width * inner.height) * 4
            }
            up = self.element(current, kAXParentAttribute)
        }
        return false
    }

    /// Clicks `element` the way that works best: inside a web page with the pointer, like the user (when it can be
    /// reached), elsewhere with Accessibility's press, and with the pointer when the press isn't accepted.
    static func clickElement(_ element: AXUIElement, in app: NSRunningApplication? = nil) async -> Bool {
        if inWebPage(element) {
            // The pointer clicks into the window in front: bring the app forward first (Safari's first click on a
            // window that isn't in front only brings it forward).
            if let app, NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
                app.activate()
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            if let point = await pointerTarget(element) { return await Pointer.click(at: point) }
        }
        if AXUIElementPerformAction(element, kAXPressAction as CFString) == .success { return true }
        guard let point = center(of: element) else { return false }
        app?.activate()
        try? await Task.sleep(nanoseconds: 200_000_000)
        return await Pointer.click(at: point)
    }

    /// The point to aim at for element [n] of the latest read (scrolled into view first), for hover and drag.
    public static func point(of id: Int) async -> CGPoint? {
        guard id >= 1, id <= elements.count else { return nil }
        let target = elements[id - 1]
        if !isOnScreen(target) {
            AXUIElementPerformAction(target, "AXScrollToVisible" as CFString)
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        return center(of: target)
    }

    /// The control in the front window whose words best match `text` (as click(labeled:) finds it), scrolled into
    /// view, and where it is: for hover and drag by description.
    public static func locate(labeled text: String) async -> (point: CGPoint, what: String)? {
        guard let hit = await find(labeled: text, atLeast: 1) else { return nil }
        let found = hit.0
        if !isOnScreen(found) {
            AXUIElementPerformAction(found, "AXScrollToVisible" as CFString)
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        guard let point = center(of: found) else { return nil }
        return (point, describe(found) ?? "“\(text)”")
    }

    /// Whether a click at `point` lands on a web page in the app being worked in (not another window over it, not
    /// Murmur's own panel, not the browser's toolbar).
    public static func pageIsAt(_ point: CGPoint) -> Bool {
        guard AXIsProcessTrusted(), let app = workingApp() else { return false }
        Pointer.stepAside()
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &found)
                == .success, let found else { return false }
        var pid: pid_t = 0
        AXUIElementGetPid(found, &pid)
        return pid == app.processIdentifier && inWebPage(found)
    }

    /// The page area of the front browser window on the screen (points, top-left origin): where a page's own
    /// coordinates start, to aim the pointer at something a script found on it.
    public static func webViewport() async -> CGRect? {
        guard AXIsProcessTrusted(), let app = await targetApp() else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.6)
        AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        // The browser's front window: the one its page scripts run in (not the one under the pointer).
        guard let window = element(root, kAXFocusedWindowAttribute) ?? element(root, kAXMainWindowAttribute) else { return nil }
        var queue = [window], index = 0
        var areas: [CGRect] = []
        while index < queue.count, index < 4000 {
            let node = queue[index]
            index += 1
            if string(node, kAXRoleAttribute) == "AXWebArea" {
                if let frame = frame(of: node), frame.width > 50, frame.height > 50 { areas.append(frame) }
                continue
            }
            queue.append(contentsOf: children(node))
        }
        // The page itself is the biggest (frames inside it are smaller web areas).
        return areas.max { $0.width * $0.height < $1.width * $1.height }
    }

    private static let keyCodes: [String: CGKeyCode] = {
        var codes: [String: Int] = [
            "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space, "escape": kVK_Escape,
            "esc": kVK_Escape, "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete,
            "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
            "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
            "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
            "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z, "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
            "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash, "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal,
        ]
        codes["⏎"] = kVK_Return
        return codes.mapValues { CGKeyCode($0) }
    }()
}
