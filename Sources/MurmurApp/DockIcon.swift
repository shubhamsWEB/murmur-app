import AppKit
import ApplicationServices

/// Murmur is a menu bar app that shows a Dock icon while one of its windows is open. macOS keeps the floating windows
/// of an app with a Dock icon out of other apps' full-screen Spaces: with Murmur's window open on the desktop, the Live
/// orb, the floating button and the answers all went missing over a full-screen app. So while a full-screen app is in
/// front, Murmur is a menu bar app again (there's no Dock to miss the icon in), and the icon comes back with the desktop.
@MainActor
final class DockIcon {
    static let shared = DockIcon()

    private var windowOpen = false
    private var overFullScreen = false
    private var looking: Task<Void, Never>?

    private init() {
        let look: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.look() }
        }
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main, using: look)
        }
    }

    /// One of Murmur's windows is coming up: the icon shows, whatever is in front now.
    func show() {
        looking?.cancel()
        windowOpen = true
        overFullScreen = false
        apply()
    }

    /// The last of Murmur's windows closed.
    func hide() {
        looking?.cancel()
        windowOpen = false
        apply()
    }

    /// The Space or the app in front changed. Looked at twice, since an app says it's full screen only once its
    /// animation has ended.
    private func look() {
        guard windowOpen else { return }  // no Dock icon: the floating windows show over full screen already
        looking?.cancel()
        looking = Task { [weak self] in
            for wait in [150, 700] {
                try? await Task.sleep(for: .milliseconds(wait))
                guard !Task.isCancelled else { return }
                guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { continue }
                let full = pid == getpid() ? false : await Self.isFullScreen(pid)
                guard let self, !Task.isCancelled, self.windowOpen else { return }
                self.overFullScreen = full
                self.apply()
            }
        }
    }

    private func apply() {
        let policy: NSApplication.ActivationPolicy = windowOpen && !overFullScreen ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        let floating = NSApp.windows
            .filter { $0.isVisible && $0.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary]) }
            .sorted { $0.orderedIndex > $1.orderedIndex }  // back to front, so they keep their order
        NSApp.setActivationPolicy(policy)
        guard overFullScreen else { return }
        // Windows already up join the full-screen Space only when they're put in front again.
        DispatchQueue.main.async {
            for window in floating where window.isVisible { window.orderFrontRegardless() }
            let here = floating.filter { $0.isOnActiveSpace }.count
            log("dock: a full-screen app is in front; \(here) of \(floating.count) floating windows are over it")
        }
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
