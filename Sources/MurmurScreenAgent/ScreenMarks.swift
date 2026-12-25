#if canImport(AppKit)
import AppKit
import StarlingClient
import SwiftUI

/// The parts of the screen that matter for the task, outlined with a few words beside each (what differs between two
/// products, the clause that changed). They let every click through, are left out of screen sharing and of what the
/// model sees, and go as soon as what's under them may have moved: a click, a scroll, another app, Esc, a new request, or
/// a minute and a half.
@MainActor
public final class ScreenMarks {
    public static let shared = ScreenMarks()

    private var panel: NSPanel?
    private var watching: [Any] = []
    private var appSwitch: NSObjectProtocol?
    private var opened = Date()
    private var expiry: DispatchWorkItem?

    public init() {}

    public var isShowing: Bool { panel != nil }

    /// Outlines `marks` (global points, top-left origin) in place of the ones before.
    public func show(_ marks: [(rect: CGRect, note: String)]) {
        clear()
        guard let first = marks.first else { return }
        let middle = CGPoint(x: first.rect.midX, y: first.rect.midY)
        guard let screen = NSScreen.screens.first(where: { LiveAnswers.cgRect($0.frame).contains(middle) }) ?? NSScreen.main else { return }
        let whole = LiveAnswers.cgRect(screen.frame)
        let here = marks.filter { whole.intersects($0.rect) }.map { ($0.rect.insetBy(dx: -4, dy: -3), $0.note) }
        let sizes = here.map { _, note -> CGSize in
            guard !note.isEmpty else { return .zero }
            let size = (note as NSString).size(withAttributes: [.font: MarksView.font])
            return CGSize(width: ceil(size.width) + 22, height: 26)
        }
        let notes = MarkPlacement.notes(here.map(\.0), sizes: sizes, screen: LiveAnswers.cgRect(screen.visibleFrame))
        func local(_ r: CGRect) -> CGRect { r.offsetBy(dx: -whole.minX, dy: -whole.minY) }
        let view = MarksView(marks: zip(here, notes).map { .init(rect: local($0.0), note: $0.1, place: local($1)) })
        let panel = AnswerPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
                                defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar  // under the orb and the answer
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.canHide = false
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        panel.sharingType = .none
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: screen.frame.size)
        panel.contentView = host
        panel.setFrame(screen.frame, display: true)
        panel.orderFrontRegardless()
        OwnWindows.set(panel.windowNumber, ignoresMouseEvents: true)
        self.panel = panel
        opened = Date()
        watch()
        let work = DispatchWorkItem { [weak self] in self?.clear() }
        expiry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 90, execute: work)
    }

    public func clear() {
        expiry?.cancel()
        expiry = nil
        watching.forEach(NSEvent.removeMonitor)
        watching = []
        if let appSwitch { NSWorkspace.shared.notificationCenter.removeObserver(appSwitch) }
        appSwitch = nil
        guard let panel else { return }
        self.panel = nil
        OwnWindows.set(panel.windowNumber, ignoresMouseEvents: false)
        panel.orderOut(nil)
    }

    /// Up long enough that this isn't Murmur's own last step.
    private func moved() {
        if Date().timeIntervalSince(opened) > 0.6 { clear() }
    }

    private func watch() {
        if let clicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.moved() }
        }) { watching.append(clicks) }
        if let scrolls = NSEvent.addGlobalMonitorForEvents(matching: [.scrollWheel], handler: { [weak self] event in
            guard abs(event.scrollingDeltaY) + abs(event.scrollingDeltaX) > 1 else { return }
            MainActor.assumeIsolated { self?.moved() }
        }) { watching.append(scrolls) }
        if let keys = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown], handler: { [weak self] event in
            guard event.keyCode == 53 else { return }  // Esc
            MainActor.assumeIsolated { self?.clear() }
        }) { watching.append(keys) }
        appSwitch = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.moved() }
            }
    }
}

private struct MarksView: View {
    struct Mark: Identifiable {
        let id = UUID()
        let rect: CGRect
        let note: String
        let place: CGRect
    }

    static let font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    let marks: [Mark]
    @State private var shown = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(marks) { mark in
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(LiveLook.coral.opacity(0.14))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(LiveLook.coral, lineWidth: 2))
                    .frame(width: mark.rect.width, height: mark.rect.height)
                    .offset(x: mark.rect.minX, y: mark.rect.minY)
                if !mark.note.isEmpty {
                    Text(mark.note)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(LiveLook.cream)
                        .lineLimit(1)
                        .frame(width: mark.place.width, height: mark.place.height)
                        .background(Capsule().fill(LiveLook.glass.opacity(0.94)))
                        .overlay(Capsule().strokeBorder(LiveLook.coral.opacity(0.7), lineWidth: 1))
                        .offset(x: mark.place.minX, y: mark.place.minY)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .opacity(shown ? 1 : 0)
        .animation(.easeOut(duration: 0.3), value: shown)
        .onAppear { shown = true }
        .allowsHitTesting(false)
    }
}
#endif
