import AppKit
import ApplicationServices

/// What Murmur's commands may read of the screen, decided in one place for every way they read it (the look with
/// each command, read_screen, screenshots, reading a whole window or page).
///
/// Never, whatever is asked: a password manager, a private browser window, a window while a password is being typed.
/// The apps and sites the user excluded from screen memory: read only when the user's own request names that app or
/// site ("check my HDFC balance"), never for the look with each command or "what's on my screen".
@MainActor
public enum ScreenGate {
    /// Apps never read by a command. Screen memory's list, less System Settings (commands do turn things on there).
    static let neverRead = ScreenReader.neverRead.subtracting(["com.apple.systempreferences"])

    /// What the user asked in the command running now (set by CommandAgent while it runs): naming an excluded app or
    /// site in it lets that window be read for it.
    public static var currentRequest: String?
    /// Apps the command running now was asked to work in (send_message's chat app: the user asked to message there),
    /// read even when excluded from screen memory. Cleared with `currentRequest`.
    public static var allowedForCommand: Set<String> = []

    /// Why `app`'s window isn't read, in words for the model and the user; nil when it may be.
    /// `request`: what the user asked (else the command running now); naming an excluded app or site lets it be read.
    public static func refusal(for app: NSRunningApplication, request: String? = nil) -> String? {
        let request = request ?? currentRequest
        guard let bundle = app.bundleIdentifier else { return nil }
        let name = app.localizedName ?? "this app"
        if neverRead.contains(bundle) {
            return "Murmur doesn't read \(name): it never reads password managers or the Mac's sign-in and security windows. Ask the user to do this part."
        }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.3)
        // Chromium and Electron only say which site they show once asked for their page's accessibility.
        AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        // The window that would be read: the one being looked at, else the focused one.
        let window: AXUIElement? = ScreenControl.viewedWindow(of: app) ?? ScreenReader.attribute(element, kAXFocusedWindowAttribute)
        let title: String = window.flatMap { ScreenReader.attribute($0, kAXTitleAttribute) } ?? ""
        if ScreenReader.privateWindow.contains(where: title.lowercased().contains) {
            return "Murmur doesn't read private browsing windows."
        }
        if SecureInput.passwordFocused() {
            return "Murmur doesn't read the screen while a password is being typed."
        }
        let rules = ScreenMemorySettings.load().rules
        guard !rules.excluded.isEmpty else { return nil }
        let domain = window.flatMap { ScreenReader.pageAddress(in: $0) }.flatMap { host($0) } ?? ""
        let excluded = rules.excluded.first { $0 == bundle || (!domain.isEmpty && (domain == $0 || domain.hasSuffix("." + $0))) }
        guard let excluded else { return nil }
        if excluded == bundle, allowedForCommand.contains(bundle) || allowedForCommand.contains(name.lowercased()) { return nil }
        // The user's own request about that very app or site: read for it.
        if let request, names(request, excluded: excluded, app: name) { return nil }
        return "Murmur doesn't read \(domain.isEmpty ? name : domain): it's excluded in Settings (Screen memory). "
            + "Ask the user, or have them say the app or site by name."
    }

    /// The host of an address the way it's shown ("https://www.mybank.com/x" → "www.mybank.com").
    nonisolated static func host(_ address: String) -> String? {
        let full = address.contains("://") ? address : "https://" + address
        return URL(string: full)?.host?.lowercased()
    }

    /// Whether the request names the excluded app or site ("check my HDFC balance" for hdfcbank.com, "read the
    /// WhatsApp chat" for WhatsApp).
    nonisolated static func names(_ request: String, excluded: String, app: String) -> Bool {
        let said = request.lowercased()
        if !app.isEmpty, said.contains(app.lowercased()) { return true }
        // "mybank.com" → "mybank"; "com.whatsapp.WhatsApp" → "whatsapp".
        let parts = excluded.lowercased().split(separator: ".").map(String.init)
        let skip: Set<String> = ["com", "www", "org", "net", "in", "co", "io", "app", "apple", "google", "desktop", "mac"]
        let names = parts.filter { $0.count >= 3 && !skip.contains($0) }
        if names.contains(where: said.contains) { return true }
        // "HDFC" for hdfcbank.com: a word said, then a word sites add ("bank", "mail"), makes the site's name. Not any
        // word that starts it: "what" starts "whatsapp".
        let tails: Set<String> = ["bank", "banking", "mail", "app", "pay", "online", "net", "web", "card", "cards",
                                  "trade", "securities", "direct", "money", "finance", "health"]
        let words = said.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count >= 3 }
        return names.contains { name in words.contains { name.hasPrefix($0) && tails.contains(String(name.dropFirst($0.count))) } }
    }
}
