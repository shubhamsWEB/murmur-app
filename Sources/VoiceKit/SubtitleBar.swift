import AppKit
import Combine
import SwiftUI

/// Live translations as subtitles (Phase 4): a bar over everything with the newest of their lines' translation large
/// and what they said small above it. It shows when someone speaks and tucks into a dot after a few quiet seconds; it
/// never takes clicks or the keyboard, and fades to see-through while the pointer is over it, so whatever's under it
/// stays usable. Resting the pointer on it for a moment lets it be dragged or resized; it remembers where it was, and
/// how wide, on each display. Left out of screen sharing, like the meeting panel. ⌃⌥S goes round Panel → Subtitle bar
/// → Off.
@MainActor
final class SubtitleBar {
    private let state: MeetingState
    private let model = SubtitleModel()
    private var panel: NSPanel?
    private var watching: Set<AnyCancellable> = []
    private var timer: Timer?
    private var spoke = Date.distantPast
    private var pointer: NSPoint?
    private var restingSince: Date?
    private var dragging = false

    /// Seconds without a new subtitle before it tucks into a dot.
    static let quiet: TimeInterval = 6
    static let framesKey = "subtitleBar.frames"

    init(state: MeetingState) {
        self.state = state
    }

    func start() {
        watching = []
        state.$subtitle.receive(on: DispatchQueue.main).sink { [weak self] id in
            MainActor.assumeIsolated { self?.show(id) }
        }.store(in: &watching)
        // The line's translation can come (or change) after it was first shown.
        state.$lines.receive(on: DispatchQueue.main).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }.store(in: &watching)
        state.$subtitles.receive(on: DispatchQueue.main).sink { [weak self] mode in
            MainActor.assumeIsolated { self?.mode(mode) }
        }.store(in: &watching)
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func stop() {
        watching = []
        timer?.invalidate()
        timer = nil
        panel?.orderOut(nil)
    }

    private func mode(_ mode: MeetingState.Subtitles) {
        if mode == .bar, state.running {
            if model.translation.isEmpty { model.tucked = true }
            let panel = self.panel ?? make()
            panel.orderFrontRegardless()
        } else {
            panel?.orderOut(nil)
        }
    }

    private func show(_ id: Int?) {
        guard let id, let line = state.lines.first(where: { $0.id == id }), let translation = line.translation else { return }
        model.original = state.label(line) + "  " + line.text
        model.translation = translation
        model.tucked = false
        spoke = Date()
        if state.subtitles == .bar { (panel ?? make()).orderFrontRegardless() }
    }

    private func refresh() {
        guard let id = state.subtitle, let line = state.lines.first(where: { $0.id == id }),
              let translation = line.translation, translation != model.translation else { return }
        model.translation = translation
    }

    /// Ten times a second: tucked when it's been quiet; see-through under the pointer, movable once the pointer rests.
    private func tick() {
        guard let panel, panel.isVisible else { return }
        if !model.tucked, Date().timeIntervalSince(spoke) > Self.quiet { model.tucked = true }
        let mouse = NSEvent.mouseLocation
        let over = panel.frame.insetBy(dx: -4, dy: -4).contains(mouse)
        let moved = pointer.map { hypot($0.x - mouse.x, $0.y - mouse.y) > 2 } ?? true
        pointer = mouse
        if over {
            if moved, !dragging { restingSince = Date() }
            if !dragging, let since = restingSince, Date().timeIntervalSince(since) >= 0.6 {
                // Resting on it: it can be dragged or resized now.
                dragging = true
                panel.ignoresMouseEvents = false
            }
            fade(panel, to: dragging ? 0.9 : 0.15)
        } else {
            if dragging {
                dragging = false
                panel.ignoresMouseEvents = true
                remember(panel)
            }
            restingSince = nil
            fade(panel, to: 1)
        }
    }

    private func fade(_ panel: NSPanel, to alpha: CGFloat) {
        guard abs(panel.alphaValue - alpha) > 0.01 else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            panel.animator().alphaValue = alpha
        }
    }

    // MARK: Where it is, on each display

    private static func serial(_ screen: NSScreen) -> String {
        let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
        return String(CGDisplaySerialNumber(id) == 0 ? id : CGDisplaySerialNumber(id))
    }

    private func remember(_ panel: NSPanel) {
        guard let screen = panel.screen ?? NSScreen.main else { return }
        var frames = UserDefaults.standard.dictionary(forKey: Self.framesKey) as? [String: String] ?? [:]
        frames[Self.serial(screen)] = NSStringFromRect(panel.frame)
        UserDefaults.standard.set(frames, forKey: Self.framesKey)
    }

    private func frame(on screen: NSScreen) -> NSRect {
        let area = screen.visibleFrame
        if let saved = (UserDefaults.standard.dictionary(forKey: Self.framesKey) as? [String: String])?[Self.serial(screen)] {
            let frame = NSRectFromString(saved)
            if area.intersects(frame), frame.width >= 280 { return frame }
        }
        let width = min(760, area.width - 80), height: CGFloat = 104
        return NSRect(x: area.midX - width / 2, y: area.minY + 56, width: width, height: height)
    }

    private func make() -> NSPanel {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let panel = NSPanel(contentRect: screen.map(frame(on:)) ?? NSRect(x: 0, y: 0, width: 760, height: 104),
                            styleMask: [.borderless, .nonactivatingPanel, .resizable],
                            backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isExcludedFromWindowsMenu = true
        panel.contentMinSize = NSSize(width: 280, height: 70)
        panel.contentMaxSize = NSSize(width: 2_000, height: 220)
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel.setAccessibilityLabel("Murmur subtitles")
        PrivateWindows.keepPrivate(panel)
        let host = NSHostingView(rootView: SubtitleView(model: model))
        host.sizingOptions = []
        panel.contentView = host
        self.panel = panel
        return panel
    }
}

@MainActor
final class SubtitleModel: ObservableObject {
    @Published var original = ""
    @Published var translation = ""
    @Published var tucked = true
}

private struct SubtitleView: View {
    @ObservedObject var model: SubtitleModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .bottom) {
            if model.tucked || model.translation.isEmpty {
                Circle().fill(Palette.coral).frame(width: 11, height: 11)
                    .padding(.bottom, 8)
                    .accessibilityLabel("Subtitles: waiting for someone to speak")
            } else {
                VStack(spacing: 5) {
                    Text(model.original).font(.system(size: 13)).foregroundStyle(Color.white.opacity(0.72))
                        .lineLimit(1).truncationMode(.head)
                    Text(model.translation).font(.system(size: 23, weight: .semibold)).foregroundStyle(Color.white)
                        .multilineTextAlignment(.center).lineLimit(2).truncationMode(.head)
                        .minimumScaleFactor(0.8)
                }
                .padding(.horizontal, 22).padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.74)))
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.tucked)
    }
}
