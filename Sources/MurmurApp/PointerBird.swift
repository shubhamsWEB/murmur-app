import AgentKit
import AppKit
import SwiftUI
import Observation

/// The starling from the onboarding tour, riding on the pointer while Murmur moves it: wings beating as it glides,
/// perched while it rests or hovers, a quick dip when it clicks, gone a moment after Murmur lets go. You can tell at
/// a glance that it's Murmur moving your pointer, not you.
///
/// macOS doesn't let an app in the background replace the system pointer, so the bird sits just below and to the
/// right of the pointer's tip, in a window that's never clicked (clicks, hit tests and screenshots of the app being
/// worked in go past it).
@MainActor
final class PointerBird {
    static let shared = PointerBird()

    /// Called once at launch: Murmur's pointer movements show the bird from then on.
    static func install() {
        Pointer.observer = { motion in shared.show(motion) }
    }

    private let model = BirdModel()
    private lazy var panel: NSPanel = {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Self.size, height: Self.size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        // Never in screenshots or screen sharing, and never what Accessibility finds at a point: it's only a sign.
        panel.sharingType = .none
        panel.setAccessibilityElement(false)
        let host = NSHostingView(rootView: BirdView(model: model))
        host.setAccessibilityElement(false)
        host.setAccessibilityHidden(true)
        panel.contentView = host
        return panel
    }()

    static let size: CGFloat = 46
    /// From the pointer's tip to the bird's middle (screen points, down and to the right): clear of the tip, so what's
    /// under the tip is what gets clicked.
    static let offset = CGSize(width: 22, height: 24)
    private var last: CGPoint?

    private func show(_ motion: Pointer.Motion) {
        switch motion {
        case .hidden:
            model.visible = false
            panel.orderOut(nil)
            return
        case .finished:
            model.visible = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, !self.model.visible else { return }
                self.panel.orderOut(nil)
            }
            last = nil
            return
        case .moving(let point):
            if let last, abs(point.x - last.x) > 0.5 { model.facingLeft = point.x < last.x }
            model.flying = true
            place(at: point)
        case .resting(let point):
            model.flying = false
            place(at: point)
        case .pressing(let point):
            model.flying = false
            model.pressed = Date()
            place(at: point)
        }
        if !model.visible {
            model.visible = true
            panel.orderFrontRegardless()
        }
    }

    /// `point`: the pointer's tip, global screen points from the top-left (as Accessibility and Quartz give them).
    private func place(at point: CGPoint) {
        last = point
        let top = NSScreen.screens.first?.frame.maxY ?? 0   // the main screen's top: where the flip happens
        let center = CGPoint(x: point.x + Self.offset.width, y: top - (point.y + Self.offset.height))
        panel.setFrameOrigin(NSPoint(x: center.x - Self.size / 2, y: center.y - Self.size / 2))
    }
}

@MainActor @Observable
final class BirdModel {
    var visible = false
    var flying = false
    var facingLeft = false
    var pressed: Date?
}

private struct BirdView: View {
    let model: BirdModel

    var body: some View {
        TimelineView(.animation(paused: !model.visible)) { timeline in
            let now = timeline.date.timeIntervalSinceReferenceDate
            let dip = model.pressed.map { max(0, 1 - timeline.date.timeIntervalSince($0) / 0.25) } ?? 0
            FlyingStarling(flap: now * 18, flying: model.flying, facingLeft: model.facingLeft, bank: 0)
                .scaleEffect(1 - 0.18 * dip)
                .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                .opacity(model.visible ? 1 : 0)
                .animation(.easeOut(duration: 0.2), value: model.visible)
        }
        .frame(width: PointerBird.size, height: PointerBird.size)
    }
}
