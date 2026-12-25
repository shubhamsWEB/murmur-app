import AppKit
import MurmurScreenAgent
import SwiftUI

/// Murmur's cursor while it carries out a task outside Live (in Live the orb shows all of this itself: LiveBar): the
/// starling, in a small coral badge, rides at the tip of the pointer
/// while Murmur has it (a comet runs round it while it thinks, the ring pulses while it works), with one word beside
/// it. It's also where you deal with the task:
/// - When Murmur needs you (a password, a sign-in, a choice) or you took over, the badge stops following and parks
///   where it is with what to do and buttons: Done / Continue, and Stop.
/// - When the task ends with an answer, the badge goes: the answer is typed on screen beside what it's about
///   (LiveAnswers), as plain text.
/// It never takes clicks while it follows the pointer (it's out of the way of everything Murmur and you click), and
/// it's left out of screen capture and screen sharing, so the model never sees it. macOS lets no app restyle the
/// system pointer itself, so the badge sits against it.
@MainActor
final class TaskCursor {
    static let shared = TaskCursor()

    /// Stop: the task ends.
    var onStop: (() -> Void)?
    /// Done / Continue on a parked badge: the task goes on with these words.
    var onReply: ((String) -> Void)?

    private let state = TaskCursorState()
    private var panelStorage: TaskCursorPanel?
    private var timer: Timer?
    private var hideWork: DispatchWorkItem?

    /// Live (or its test) ended.
    func endSession() { hide() }

    /// Where the badge sits from the pointer's tip (points, right and down).
    static let offset = CGSize(width: 14, height: 16)

    var isShowing: Bool { panelStorage?.isVisible ?? false }

    // MARK: What the task is doing

    /// Murmur has the pointer: thinking or working. The badge follows it.
    func working(thinking: Bool, doing: String? = nil) {
        // Parked, waiting for you: a step's words don't take the card away.
        if state.mode == .parked, state.phase == .waiting || state.phase == .paused { return }
        hideWork?.cancel()
        state.mode = .following
        state.phase = thinking ? .thinking : .working
        state.text = Self.pillWords(doing)
        show()
    }

    /// A step's words, short enough for the pill: "Clicking button “Papa”…" stays; "Working… (step 3)" and
    /// "Still working… (step 3)" say nothing new, so the plain word shows.
    static func pillWords(_ text: String?) -> String {
        guard var words = text?.trimmingCharacters(in: .whitespacesAndNewlines), !words.isEmpty else { return "" }
        if words.hasPrefix("Thinking") || words.hasPrefix("Working…") || words.hasPrefix("Still working") { return "" }
        if words.count > 44 { words = String(words.prefix(42)).trimmingCharacters(in: .whitespaces) + "…" }
        return words
    }

    /// The task waits for the user (`paused`: they took over). The badge parks with what to do and its buttons.
    func waiting(_ ask: String, paused: Bool) {
        hideWork?.cancel()
        state.mode = .parked
        state.phase = paused ? .paused : .waiting
        state.text = ask
        show()
    }

    /// Done, with nothing to say: a check for a moment, then it goes.
    func done() {
        hideWork?.cancel()
        state.mode = .parked
        state.phase = .done
        state.text = ""
        show()
        hide(after: 1.6)
    }

    /// Something went wrong: a few plain words for a moment.
    func problem(_ text: String) {
        state.mode = .parked
        state.phase = .problem
        state.text = String(text.prefix(140))
        show()
        hide(after: 4)
    }

    /// Whether a task is really running now. The badge checks it while it follows the pointer, so it never outlives
    /// its task, however that ended.
    var isBusy: (() -> Bool)?
    private var notBusySince: Date?

    /// The task was stopped: the badge goes at once, a waiting card too.
    func stopped() { hide() }

    /// The user answered a waiting task: the card closes and the badge follows the pointer again.
    func endWaiting() {
        guard state.mode == .parked, state.phase == .waiting || state.phase == .paused else { return }
        state.mode = .following
        state.phase = .working
        state.text = ""
        show()
    }

    /// Following the pointer with no task running for two seconds: it goes.
    private func goIfNothingRuns() {
        guard state.mode == .following, let isBusy, !isBusy() else { notBusySince = nil; return }
        guard let since = notBusySince else { notBusySince = Date(); return }
        guard Date().timeIntervalSince(since) > 2 else { return }
        notBusySince = nil
        hide()
    }

    /// Between tasks (listening again): it goes, unless it waits for you.
    func idle() {
        guard state.mode == .following else { return }
        hide()
    }

    func hide(after delay: Double = 0) {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.state.mode = .hidden
            guard let panel = self.panelStorage, panel.isVisible else { return }
            // A quick fade, not a window snapping shut.
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.22
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.state.mode == .hidden else { return }
                    self.timer?.invalidate()
                    self.timer = nil
                    panel.orderOut(nil)
                }
            })
        }
        hideWork = work
        if delay > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work) } else { work.perform() }
    }

    /// Whether a point (CG coordinates: from the top-left of the main screen) is on the badge or its card.
    func contains(cgX: Double, cgY: Double) -> Bool {
        guard let panel = panelStorage, panel.isVisible, let main = NSScreen.screens.first else { return false }
        return panel.frame.contains(NSPoint(x: cgX, y: main.frame.maxY - cgY))
    }

    // MARK: The window

    private func show() {
        let panel = self.panel
        panel.ignoresMouseEvents = state.mode == .following
        place()
        // Always faded back in: a fade-out still running would otherwise carry on and take the card with it.
        if !panel.isVisible { panel.alphaValue = 0 }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            panel.animator().alphaValue = 1
        }
        if timer == nil {
            let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.step() }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    private func step() {
        guard let panel = panelStorage, panel.isVisible else { return }
        panel.ignoresMouseEvents = state.mode == .following
        if state.mode == .following { place() } else { fit() }
        goIfNothingRuns()
    }

    /// The window sized to what it shows, its top-left (the badge) at the pointer's tip.
    private func place() {
        guard let panel = panelStorage, let host = panel.contentView else { return }
        let size = host.fittingSize
        let mouse = NSEvent.mouseLocation
        var origin = NSPoint(x: mouse.x + Self.offset.width, y: mouse.y - Self.offset.height - size.height)
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            let f = screen.visibleFrame
            // Near the right or bottom edge it flips to the other side of the pointer.
            if origin.x + size.width > f.maxX { origin.x = mouse.x - Self.offset.width - size.width }
            if origin.y < f.minY { origin.y = mouse.y + Self.offset.height }
            origin.x = min(max(origin.x, f.minX), f.maxX - size.width)
            origin.y = min(max(origin.y, f.minY), f.maxY - size.height)
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    /// Parked: it keeps its top-left and takes the size of what it shows now, always whole on the screen. Checked every
    /// time, not only when the size changes: the window can also grow by itself as its words change, and was then left
    /// hanging off the edge (22 Dec: half an answer off the screen).
    private func fit() {
        guard let panel = panelStorage, let host = panel.contentView else { return }
        let size = host.fittingSize
        let now = panel.frame
        var frame = NSRect(x: now.minX, y: now.maxY - size.height, width: size.width, height: size.height)
        let corner = NSPoint(x: now.minX + 1, y: now.maxY - 1)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(corner) }) ?? panel.screen ?? NSScreen.main {
            let f = screen.visibleFrame
            frame.origin.x = max(min(frame.minX, f.maxX - size.width), f.minX)
            frame.origin.y = min(max(frame.minY, f.minY), f.maxY - size.height)
        }
        let moved = abs(frame.minX - now.minX) + abs(frame.minY - now.minY) + abs(frame.width - now.width)
            + abs(frame.height - now.height)
        if moved > 0.5 { panel.setFrame(frame, display: true) }
    }

    private var panel: TaskCursorPanel {
        if let panelStorage { return panelStorage }
        let panel = TaskCursorPanel(contentRect: NSRect(x: 0, y: 0, width: 60, height: 40),
                                    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .screenSaver
        panel.hidesOnDeactivate = false
        panel.canHide = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        // Out of screen capture and screen sharing: the model never sees it, nor does anyone you share with.
        panel.sharingType = .none
        let view = TaskCursorView(state: state,
                                  stop: { [weak self] in self?.hide(); self?.onStop?() },
                                  reply: { [weak self] words in self?.onReply?(words) })
        panel.contentView = FirstClickHostingView(rootView: view)
        panelStorage = panel
        return panel
    }
}

/// A panel that never becomes the active window (the app you're in keeps the keyboard).
final class TaskCursorPanel: NSPanel {
    // Key only when clicked (it's a non-activating panel: Murmur doesn't come forward). A panel that can never be key
    // let the card's buttons ignore clicks (22 Dec: Copy and close did nothing, so the card sat there).
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Buttons answer the first click, though Murmur isn't the active app.
final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class TaskCursorState: ObservableObject {
    enum Mode { case hidden, following, parked }
    enum Phase { case thinking, working, waiting, paused, done, problem }
    @Published var mode: Mode = .hidden
    @Published var phase: Phase = .working
    @Published var text = ""
}

// MARK: - How it looks

enum CursorLook {
    static let coral = LiveLook.coral
    static let amber = Color(red: 0.98, green: 0.74, blue: 0.30)
    static let green = Color(red: 0.36, green: 0.80, blue: 0.52)
    static let red = Color(red: 0.93, green: 0.33, blue: 0.40)
    static let glass = LiveLook.glass
    static let cream = LiveLook.cream

    static func accent(_ phase: TaskCursorState.Phase) -> Color {
        switch phase {
        case .thinking, .working: return coral
        case .waiting, .paused: return amber
        case .done: return green
        case .problem: return red
        }
    }

    static func word(_ phase: TaskCursorState.Phase) -> String {
        switch phase {
        case .thinking: return "Thinking"
        case .working: return "Working"
        case .waiting: return "Waiting for you"
        case .paused: return "Paused"
        case .done: return "Done"
        case .problem: return "Couldn't finish"
        }
    }
}

private struct TaskCursorView: View {
    @ObservedObject var state: TaskCursorState
    let stop: () -> Void
    let reply: (String) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            CursorBadge(phase: state.phase)
            if state.mode == .following {
                StatusPill(phase: state.phase, detail: state.text.isEmpty ? nil : state.text)
                    .padding(.top, 4)
                    .animation(.easeOut(duration: 0.15), value: state.text)
            } else if state.mode == .parked {
                card
            }
        }
        .padding(6)
        .fixedSize()
    }

    @ViewBuilder private var card: some View {
        switch state.phase {
        case .waiting, .paused:
            HandOverCard(phase: state.phase, ask: state.text, stop: stop,
                         go: { reply(state.phase == .paused ? "continue" : "done") })
        case .done, .problem:
            StatusPill(phase: state.phase, detail: state.phase == .problem ? state.text : nil)
                .padding(.top, 4)
        case .thinking, .working:
            StatusPill(phase: state.phase, detail: state.text.isEmpty ? nil : state.text)
                .padding(.top, 4)
        }
    }

}

/// The starling in a coral glass badge. Thinking: a comet runs round it. Working: the ring pulses. Waiting or paused:
/// amber and still. Done: a check. A problem: red.
private struct CursorBadge: View {
    let phase: TaskCursorState.Phase
    static let size: CGFloat = 30

    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let accent = CursorLook.accent(phase)
            ZStack {
                if phase == .working {
                    // The ring pulses outwards while Murmur acts.
                    let p = (t.truncatingRemainder(dividingBy: 1.2)) / 1.2
                    Circle().stroke(accent.opacity(0.55 * (1 - p)), lineWidth: 2)
                        .frame(width: Self.size + 14 * p, height: Self.size + 14 * p)
                }
                Circle()
                    .fill(RadialGradient(colors: [accent.opacity(0.95), accent.opacity(0.75)], center: .topLeading,
                                         startRadius: 2, endRadius: Self.size))
                    .overlay(Circle().stroke(Color.white.opacity(0.55), lineWidth: 1))
                    .frame(width: Self.size, height: Self.size)
                    .shadow(color: accent.opacity(0.45), radius: 6, y: 1)
                StarlingMark(.mono(CursorLook.cream), listening: false)
                    .frame(width: Self.size * 0.66, height: Self.size * 0.66)
                    .offset(x: -0.5, y: 0.5)
                if phase == .thinking {
                    // A comet round the badge while it works out the next step.
                    Circle()
                        .trim(from: 0, to: 0.28)
                        .stroke(AngularGradient(colors: [accent.opacity(0), CursorLook.cream], center: .center),
                                style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                        .frame(width: Self.size + 7, height: Self.size + 7)
                        .rotationEffect(.degrees(t * 300))
                }
                if let mark = Self.mark(phase) {
                    Image(systemName: mark)
                        .font(.system(size: 8, weight: .heavy))
                        .foregroundStyle(.white)
                        .frame(width: 13, height: 13)
                        .background(Circle().fill(accent))
                        .overlay(Circle().stroke(Color.white, lineWidth: 1))
                        .offset(x: Self.size / 2 - 2, y: Self.size / 2 - 2)
                }
            }
            .frame(width: Self.size + 14, height: Self.size + 14)
        }
        .accessibilityLabel("Murmur: \(CursorLook.word(phase))")
    }

    static func mark(_ phase: TaskCursorState.Phase) -> String? {
        switch phase {
        case .done: return "checkmark"
        case .problem: return "exclamationmark"
        case .paused: return "pause.fill"
        case .waiting: return "hand.raised.fill"
        default: return nil
        }
    }
}

/// One word on dark glass, with a dot in the state's colour.
private struct StatusPill: View {
    let phase: TaskCursorState.Phase
    var detail: String?

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(CursorLook.accent(phase)).frame(width: 6, height: 6)
            Text(detail ?? CursorLook.word(phase))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(CursorLook.cream)
                .lineLimit(2)
                .frame(maxWidth: 260, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Capsule().fill(CursorLook.glass.opacity(0.88)))
        .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
    }
}

/// Murmur needs you, or you took over: what to do, and Done / Continue and Stop.
struct HandOverCard: View {
    let phase: TaskCursorState.Phase
    let ask: String
    let stop: () -> Void
    let go: () -> Void
    /// What you're saying now, in place of the hint (under the orb, which hears you).
    var heard = ""
    /// The buttons answer a plain tap: under the orb, whose window never becomes the active one.
    var taps = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Circle().fill(CursorLook.amber).frame(width: 6, height: 6)
                Text(CursorLook.word(phase)).font(.system(size: 11, weight: .semibold)).foregroundStyle(CursorLook.amber)
            }
            Text(ask)
                .font(.system(size: 13))
                .foregroundStyle(CursorLook.cream)
                .lineLimit(6)
                .frame(maxWidth: 280, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                CursorButton(title: phase == .paused ? "Continue" : "Done", symbol: phase == .paused ? "play.fill" : "checkmark",
                             filled: true, taps: taps, action: go)
                CursorButton(title: "Stop", symbol: "stop.fill", filled: false, taps: taps, action: stop)
                Spacer(minLength: 0)
            }
            Text(!heard.isEmpty ? heard : phase == .paused ? "Or say “continue”." : "Or say “done”, or your answer.")
                .lineLimit(1)
                .truncationMode(.head)
                .font(.system(size: 10.5))
                .foregroundStyle(CursorLook.cream.opacity(0.55))
        }
        .padding(12)
        .frame(width: 300, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(CursorLook.glass.opacity(0.92)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(CursorLook.amber.opacity(0.45), lineWidth: 1))
        .shadow(color: .black.opacity(0.3), radius: 10, y: 3)
    }
}

private struct CursorButton: View {
    let title: String
    let symbol: String
    let filled: Bool
    var taps = false
    let action: () -> Void

    var body: some View {
        if taps {
            label
                .contentShape(Capsule())
                .onTapGesture { action() }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction(.default) { action() }
        } else {
            Button(action: action) { label }.buttonStyle(.plain)
        }
    }

    private var label: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 9, weight: .bold))
            Text(title).font(.system(size: 11.5, weight: .semibold))
        }
        .foregroundStyle(filled ? CursorLook.glass : CursorLook.cream)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(filled ? CursorLook.amber : Color.white.opacity(0.1)))
    }
}
