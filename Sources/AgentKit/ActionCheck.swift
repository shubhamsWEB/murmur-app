import AppKit
import ApplicationServices

/// What the harness checks around every action, whatever the task: whether the action changed anything, whether a
/// dialog now blocks the app, and whether the user has taken over. Before, only web page actions were checked; a key
/// press, a typed text or a click elsewhere was reported done whether or not anything happened (15 Dec: a path typed
/// into a file chooser that never got the keys, Escape pressed twice into nothing, each reported "Pressed").
@MainActor
public enum ActionCheck {
    // MARK: Did anything change

    /// What's on screen, briefly: the app and window in front, what has the keyboard, the dialogs, and the text of
    /// the window (its first few hundred items), hashed. Two marks equal means nothing visible changed.
    public struct Mark: Equatable {
        let app: String
        let window: String
        let focus: String
        let windows: Int
        let content: Int
    }

    public static func mark() -> Mark? {
        guard AXIsProcessTrusted(), let app = ScreenControl.workingApp() else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        let windows = (ScreenControl.value(root, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        let window = ScreenControl.viewedWindow(of: app) ?? ScreenControl.focusedWindow(of: app)
        var hasher = Hasher()
        if let window {
            var queue: [(AXUIElement, Int)] = [(window, 0)]
            var seen = 0
            while !queue.isEmpty, seen < 2500 {
                let (node, depth) = queue.removeFirst()
                seen += 1
                hasher.combine(ScreenControl.string(node, kAXRoleAttribute) ?? "")
                hasher.combine(ScreenControl.string(node, kAXTitleAttribute) ?? "")
                // WhatsApp and other Catalyst apps name things only here: a new chat changes these, not the titles.
                hasher.combine(ScreenControl.string(node, kAXDescriptionAttribute) ?? "")
                if let value = ScreenControl.value(node, kAXValueAttribute) {
                    hasher.combine(String(describing: value).prefix(200))
                }
                if depth < 25 { queue += ScreenControl.children(node).map { ($0, depth + 1) } }
            }
        }
        return Mark(app: app.bundleIdentifier ?? app.localizedName ?? "", window: window.flatMap {
            ScreenControl.string($0, kAXTitleAttribute) } ?? "", focus: ScreenControl.focusSignature(),
            windows: windows.count, content: hasher.finalize())
    }

    /// Nothing visible changed between two marks. The focus counts too, unless all that changed is that the clicked
    /// button or link now has it (a button that did nothing still takes the focus).
    static func same(_ a: Mark?, _ b: Mark?) -> Bool {
        guard let a, let b else { return false }
        guard a.app == b.app, a.window == b.window, a.windows == b.windows, a.content == b.content else { return false }
        return a.focus == b.focus || [a.focus, b.focus].contains { $0.hasPrefix("button") || $0.hasPrefix("link") }
    }

    /// The actions on the screen whose effect is checked. (Pages are checked by their own address and title.)
    /// (A browser's own click and typing too, for when its page can't be checked by address and title: a local
    /// file's page, 16 Dec.)
    static let checked: Set<String> = ["click", "click_at", "click_on", "press_keys", "type_text", "drag", "scroll_at",
                                       "browser_click", "browser_type"]

    /// Keys that change nothing anyone can see (copying, selecting all, saving): never reported as having failed.
    static func quietKeys(_ keys: String) -> Bool {
        let quiet: Set<String> = ["cmd+c", "cmd+a", "cmd+s", "cmd+shift+s", "cmd+z", "shift", "cmd", "option", "ctrl"]
        let pressed = keys.lowercased().split(separator: " ").map(String.init)
        return !pressed.isEmpty && pressed.allSatisfy { quiet.contains($0) }
    }

    /// Words for the model when nothing changed after an action.
    static func unchangedNote(_ tool: String) -> String {
        "\nNothing visible changed after this: the same window, the same focus and the same text on screen. If it was "
            + "meant to change something, it most likely didn't take, so don't report it done: read_screen to check, "
            + "and if it didn't, try another route (a different control, a keyboard shortcut, the app's menu) rather "
            + "than the same \(tool) again."
    }

    // MARK: Dialogs

    /// A dialog that now blocks the app or asks the user something: a sheet, an alert, a system prompt (permission,
    /// password, "app wants to access…"). File choosers are told apart (attach_file handles those).
    public struct Dialog {
        public let app: String
        public let title: String
        public let text: String
        public let buttons: [String]
        public let system: Bool
    }

    /// System services that put up prompts over other apps.
    static let promptApps: Set<String> = [
        "com.apple.UserNotificationCenter", "com.apple.SecurityAgent", "com.apple.coreservices.uiagent",
        "com.apple.CoreLocationAgent", "com.apple.accessibility.universalAccessAuthWarn", "com.apple.tccd",
        "com.apple.systempreferences.AppleIDSettings",
    ]

    public static func blockingDialog() -> Dialog? {
        guard AXIsProcessTrusted() else { return nil }
        // A system prompt in front of everything.
        if let front = NSWorkspace.shared.frontmostApplication, promptApps.contains(front.bundleIdentifier ?? ""),
           let window = ScreenControl.focusedWindow(of: front) {
            return describe(window, app: front.localizedName ?? "macOS", system: true)
        }
        guard let app = ScreenControl.workingApp(), !ScreenControl.fileChooserIsOpen(in: app) else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        var windows = (ScreenControl.value(root, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        if let focused = ScreenControl.focusedWindow(of: app) { windows.insert(focused, at: 0) }
        let name = app.localizedName ?? "the app"
        for window in windows.prefix(5) {
            if let sheet = ScreenControl.children(window).first(where: { ScreenControl.string($0, kAXRoleAttribute) == "AXSheet" }) {
                return describe(sheet, app: name, system: false)
            }
            let subrole = ScreenControl.string(window, kAXSubroleAttribute) ?? ""
            if dialogRoles.contains(subrole) {
                return describe(window, app: name, system: false)
            }
        }
        // A dialog drawn inside the window: Chrome's "Continue to the next step?" from a page's confirm() is a group
        // in its window, not a sheet (16 Dec: clicked OK on it unawares). Pages' own popups, inside the web area,
        // aren't looked for: sites call all sorts of things dialogs.
        if let window = windows.first {
            var queue: [(AXUIElement, Int)] = [(window, 0)]
            var seen = 0
            while !queue.isEmpty, seen < 500 {
                let (node, depth) = queue.removeFirst()
                seen += 1
                let role = ScreenControl.string(node, kAXRoleAttribute) ?? ""
                if role == "AXWebArea" { continue }
                let subrole = ScreenControl.string(node, kAXSubroleAttribute) ?? ""
                let modal = (ScreenControl.value(node, "AXModal") as? Bool) == true
                if depth > 0, role == "AXSheet" || dialogRoles.contains(subrole) || modal,
                   let dialog = describe(node, app: name, system: false) {
                    return dialog
                }
                if depth < 10 { queue += ScreenControl.children(node).map { ($0, depth + 1) } }
            }
        }
        return nil
    }

    static let dialogRoles: Set<String> = ["AXDialog", "AXSystemDialog", "AXApplicationDialog", "AXApplicationAlertDialog"]

    private static func describe(_ panel: AXUIElement, app: String, system: Bool) -> Dialog? {
        var texts: [String] = []
        var buttons: [String] = []
        var queue: [(AXUIElement, Int)] = [(panel, 0)]
        var seen = 0
        while !queue.isEmpty, seen < 300 {
            let (node, depth) = queue.removeFirst()
            seen += 1
            let role = ScreenControl.string(node, kAXRoleAttribute) ?? ""
            if role == "AXButton", let title = ScreenControl.string(node, kAXTitleAttribute), !title.isEmpty {
                buttons.append(title)
            } else if role == "AXStaticText" || role == "AXTextArea",
                      let text = (ScreenControl.value(node, kAXValueAttribute) as? String) ?? ScreenControl.string(node, kAXDescriptionAttribute),
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                texts.append(text)
            }
            if depth < 6, role != "AXWebArea" { queue += ScreenControl.children(node).map { ($0, depth + 1) } }
        }
        // A panel with no buttons isn't one that waits for an answer.
        guard !buttons.isEmpty else { return nil }
        let title = ScreenControl.string(panel, kAXTitleAttribute) ?? ""
        return Dialog(app: app, title: title, text: texts.joined(separator: " ").prefix(400).description,
                      buttons: Array(buttons.prefix(6)), system: system)
    }

    /// Words for the model about a dialog that's up.
    static func dialogNote(_ dialog: Dialog) -> String {
        let named = dialog.title.isEmpty ? "" : " “\(dialog.title.prefix(80))”"
        return "\n\nA \(dialog.system ? "macOS prompt" : "dialog")\(named) is open in \(dialog.app) and waits for an "
            + "answer before anything else there works. It says: \"\(BrainModel.redact(dialog.text))\". Its buttons: "
            + dialog.buttons.map { "[\($0)]" }.joined(separator: " ") + ". Answer it only as the user's request "
            + "clearly means (Save, OK, Continue for what they asked); never grant access, delete, send or pay "
            + "through it on your own: reply and ask the user. press_keys escape closes most of them without "
            + "choosing; click finds its buttons by their words."
    }

    // MARK: The user takes over

    /// While a command runs, the user's own click or key press elsewhere stops it, as their input always comes
    /// first (OpenAI's Skydive does the same: "moving the mouse takes control"). Murmur's own events carry its mark
    /// and are ignored; so are Murmur's own windows (its approval panel).
    public final class Takeover {
        private var monitor: Any?
        private let onTakeover: @MainActor () -> Void
        private var fired = false
        private let started = Date()

        public init(_ onTakeover: @escaping @MainActor () -> Void) {
            self.onTakeover = onTakeover
            let fire = onTakeover
            monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
                guard let self, !self.fired else { return }
                if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == Pointer.eventMark { return }
                // The screen agent's own events (its tag), and anything this process posted, are Murmur's too.
                if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == 0x05C7_D1FE { return }
                if let cg = event.cgEvent, Int32(truncatingIfNeeded: cg.getIntegerValueField(.eventSourceUnixProcessID)) == getpid() {
                    return
                }
                // The keys that started the command, still coming in.
                if Date().timeIntervalSince(self.started) < 1.5 { return }
                // Escape is Murmur's own stop key, handled where it's heard.
                if event.type == .keyDown, event.keyCode == 53 { return }
                self.fired = true
                Task { @MainActor in fire() }
            }
        }

        public func end() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}
