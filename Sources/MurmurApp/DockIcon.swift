import AppKit
import ApplicationServices
import VoiceKit

/// Murmur is a menu bar app that shows a Dock icon while one of its windows is open. macOS keeps the floating windows
/// of an app with a Dock icon out of other apps' full-screen Spaces: with Murmur's window open on the desktop, the Live
/// orb, the floating button and the answers all went missing over a full-screen app. So while a full-screen app is in
/// front, Murmur is a menu bar app again (there's no Dock to miss the icon in), and the icon comes back with the desktop.
///
/// Whether it worked is asked of the window server (`isOnScreen`), window by window, and a window that's up and not on
/// screen is put back until it is. (28 Dec: the Live mascot was still missing over full-screen apps. `isOnActiveSpace`
/// says yes for a window meant for every Space wherever it really is, and a session begun with Murmur's window open
/// stayed on the desktop once that window was closed, as nothing looked again.)
@MainActor
final class DockIcon {
    static let shared = DockIcon()

    private var windowOpen = false
    private var overFullScreen = false
    /// A floating window wasn't on screen with the Dock icon there: no icon until the Space or the app in front changes.
    private var iconKeptThemOut = false
    private var looking: Task<Void, Never>?

    private init() {
        let look: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.look() }
        }
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main, using: look)
        }
        // Live starting, and a floating window going out of sight for any other reason.
        let check: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.lookIfOneIsOutOfSight() }
        }
        for name in [Notification.Name.murmurLiveShown, NSWindow.didChangeOcclusionStateNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main, using: check)
        }
    }

    /// One of Murmur's windows is coming up: the icon shows, whatever is in front now.
    func show() {
        looking?.cancel()
        looking = nil
        windowOpen = true
        overFullScreen = false
        iconKeptThemOut = false
        apply()
    }

    /// The last of Murmur's windows closed.
    func hide() {
        windowOpen = false
        apply()
        look()  // windows put up while there was an icon may not follow into a full-screen Space
    }

    /// The Space or the app in front changed. Looked at a few times, since an app says it's full screen only once its
    /// animation has ended, and a window put back takes a moment to show.
    private func look() {
        looking?.cancel()
        guard windowOpen || !floating().isEmpty else { looking = nil; return }
        iconKeptThemOut = false
        looking = Task { [weak self] in
            for (turn, wait) in [150, 550, 800, 1200].enumerated() {
                try? await Task.sleep(for: .milliseconds(wait))
                guard !Task.isCancelled else { return }
                if self?.windowOpen == true, let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
                    let full = pid == getpid() ? false : await Self.isFullScreen(pid)
                    guard let self, !Task.isCancelled else { return }
                    self.overFullScreen = full
                    self.apply()
                }
                self?.putBackTheMissing(turn: turn)
            }
            self?.looking = nil
        }
    }

    /// A floating window is up and macOS shows none of it: worth a look, unless one is under way.
    private func lookIfOneIsOutOfSight() {
        guard looking == nil, floating().contains(where: { !$0.occlusionState.contains(.visible) }) else { return }
        look()
    }

    private func apply() {
        let policy: NSApplication.ActivationPolicy =
            windowOpen && !overFullScreen && !iconKeptThemOut ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        let floating = self.floating()
        NSApp.setActivationPolicy(policy)
        guard windowOpen, policy == .accessory else { return }
        // Windows already up join the full-screen Space only when they're put in front again.
        DispatchQueue.main.async {
            for window in floating where window.isVisible { window.orderFrontRegardless() }
        }
    }

    /// Murmur's windows that belong over every app and Space and are up now, back to front, so they keep their order.
    private func floating() -> [NSWindow] {
        NSApp.windows
            .filter { $0.isVisible && $0.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary]) }
            .sorted { $0.orderedIndex > $1.orderedIndex }
    }

    /// Every floating window that's up but not on screen is put back: first without the Dock icon and in front again,
    /// then taken away and shown anew, which has macOS choose its Spaces afresh.
    private func putBackTheMissing(turn: Int) {
        guard !Self.screenIsLocked else { return }
        let up = floating(), missing = up.filter { !Self.isOnScreen($0) }
        guard !missing.isEmpty else {
            if turn > 0, !up.isEmpty, overFullScreen || iconKeptThemOut {
                log("dock: over a full-screen app, all \(up.count) floating windows are on screen")
            }
            return
        }
        // The first look can land mid-animation, when nothing is where it will be.
        guard turn > 0 else { return }
        log("dock: \(missing.count) of \(up.count) floating windows aren't on screen (look \(turn + 1), "
            + "\(NSApp.activationPolicy() == .regular ? "Dock icon" : "no Dock icon"), "
            + "app in front: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "none")); putting them back")
        if NSApp.activationPolicy() == .regular {
            iconKeptThemOut = true
            apply()
            return
        }
        for window in missing {
            if !window.isKeyWindow, window !== NSApp.modalWindow {
                let behavior = window.collectionBehavior
                window.orderOut(nil)
                window.collectionBehavior = []
                window.collectionBehavior = behavior
            }
            window.orderFrontRegardless()
        }
    }

    /// Whether the window server has the window on a screen now. (`isOnActiveSpace` is what the window asked for.)
    private static func isOnScreen(_ window: NSWindow) -> Bool {
        guard window.windowNumber > 0 else { return false }
        let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(window.windowNumber))
            as? [[String: Any]] ?? []
        return list.first?[kCGWindowIsOnscreen as String] as? Bool == true
    }

    private static var screenIsLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
    }

    /// Whether an app's front window is full screen: it says so itself, or it fills a whole display (a video or a game).
    private nonisolated static func isFullScreen(_ pid: pid_t) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.25)
            var window: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
               let window, CFGetTypeID(window) == AXUIElementGetTypeID() {
                let element = window as! AXUIElement
                AXUIElementSetMessagingTimeout(element, 0.25)
                var full: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, "AXFullScreen" as CFString, &full) == .success,
                   (full as? Bool) == true { return true }
            }
            var displays = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
            CGGetActiveDisplayList(16, &displays, &count)
            let screens = displays.prefix(Int(count)).map(CGDisplayBounds)
            let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] ?? []
            return list.contains { info in
                guard info[kCGWindowOwnerPID as String] as? pid_t == pid, info[kCGWindowLayer as String] as? Int == 0,
                      let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                      let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
                return screens.contains(frame)
            }
        }.value
    }
}
