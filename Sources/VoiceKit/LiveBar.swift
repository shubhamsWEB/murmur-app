import AppKit
import MurmurScreenAgent
import SwiftUI

extension Notification.Name {
    /// Live's window just came up: the app sees to it that it's really on screen, over a full-screen app too.
    public static let murmurLiveShown = Notification.Name("MurmurLiveShown")
}

/// Live mode's orb: a glass sphere with Murmur's starling inside, just under the menu bar while a session is on, like
/// OpenAI's Skydive. Only the light changes: the ring breathes and ripples while you talk (your words under it), a
/// comet runs round it while Murmur thinks, it fills with warm light while Murmur works, and it rests while it waits.
/// Click it to stop; drag it and it snaps to the left, centre or right of the top. Esc twice still stops Live.
/// While a task runs it's the one place that shows it: the step in words under it ("Clicking “Papa”…"), amber with
/// Done / Continue and Stop when the task waits for you, a green check when it's done, red when it didn't work. The
/// bird beside the pointer (TaskCursor) shows the same outside Live, where there is no orb.
/// Answers are typed on the screen itself (LiveAnswers). Murmur's own windows are left out of what Live sends the
/// model, so the orb never gets in the model's way.
@MainActor
final class LiveBar {
    /// Where the orb sits along the top of the screen.
    enum Spot: String { case left, center, right }

    /// Clicking the orb.
    var onStop: (() -> Void)?

    private let state = LiveBarState()
    private var panelStorage: NSPanel?
    private var problemWork: DispatchWorkItem?
    private var lastPhase: (LivePhase, String) = (.starting, "")
    private var mouseTimer: Timer?
    private var started = Date()

    /// The window: the orb, its bloom and the caption under it. Only the orb takes clicks.
    /// There is room below the orb for the expandable session strip. It is transparent and
    /// click-through until a user intentionally holds the orb to reveal it.
    static let size = NSSize(width: 600, height: 344)
    /// The orb's diameter, and where its centre sits in the window (from the top-left) for each spot.
    static let orb: CGFloat = 84
    static let orbTop: CGFloat = 42
    /// Where the words under the orb start, from the window's top: a little lower under the starling, for its rings.
    static var captionTop: CGFloat { orbTop + orb + 12 + (MascotFrames.shared.available ? LiveMascot.captionDrop : 0) }
    static let spotKey = "liveBarSpot"

    var isVisible: Bool { companion.isVisible || (panelStorage?.isVisible ?? false) }

    /// Live's look: the companion beside the pointer (the default), or this orb under the menu bar (`liveLook` "orb").
    static var companionLook: Bool { UserDefaults.standard.string(forKey: "liveLook") == "companion" }
    private let companion = LiveCompanion()

    /// The task waits for the user: what to do, and "Waiting for you" (or "Paused" when they took over).
    func waiting(_ ask: String, paused: Bool) {
        if Self.companionLook { companion.waiting(ask, paused: paused); return }
        guard !ended else { return }
        state.done = false
        state.expanded = false
        state.paused = paused
        state.ask = ask
    }

    /// A task's step, in the agent's words: "Thinking…" (a comet runs round the orb) or what it's doing (the orb
    /// pulses), with the words under it.
    func doing(_ text: String) {
        let thinking = text.hasPrefix("Thinking")
        if Self.companionLook {
            set(.working, "")
            TaskCursor.shared.working(thinking: thinking, doing: text)
            return
        }
        guard !ended, state.ask == nil else { return }  // waiting for you: a step's words don't take the card away
        set(thinking ? .thinking : .working, "")
        state.step = TaskCursor.pillWords(text)
        state.tasking = true
        state.record(phase: thinking ? .thinking : .working, detail: state.step)
    }

    /// The task ended or was stopped: the orb rests, a waiting card goes too. A "Done" or a problem stays its moment.
    func finished() {
        guard !Self.companionLook else { return }
        state.ask = nil
        state.tasking = false
        state.step = ""
        lastPhase = (.listening, "")
        if !state.done, !state.problem { set(.listening, "") }
    }

    private var notBusySince: Date?

    /// A step still showing with no task running for two seconds: the orb rests, however the task ended.
    private func restIfNothingRuns() {
        guard state.tasking, state.ask == nil, let isBusy = TaskCursor.shared.isBusy, !isBusy() else {
            notBusySince = nil
            return
        }
        guard let since = notBusySince else { notBusySince = Date(); return }
        guard Date().timeIntervalSince(since) > 2 else { return }
        notBusySince = nil
        finished()
    }

    /// The wait is over: back to work.
    func endWaiting() {
        if Self.companionLook { companion.endWaiting() } else {
            guard !ended else { return }
            state.ask = nil
            set(.working, "")
            state.tasking = true
        }
    }

    /// Closes the answer on screen, if one is up ("okay"). False when there was none.
    func dismissAnswer() -> Bool {
        guard companion.showsAnswer else { return false }
        companion.clearAnswer()
        return true
    }

    /// The window takes clicks though the pointer is off the orb (the check: it never should).
    var takesClicksOffTheOrb: Bool {
        if Self.companionLook { return false }
        guard let panel = panelStorage, let main = NSScreen.screens.first else { return false }
        let m = NSEvent.mouseLocation
        return !panel.ignoresMouseEvents && !contains(cgX: Double(m.x), cgY: Double(main.frame.maxY - m.y))
    }

    /// Open the orb for a session on `model`.
    func show(model: String) {
        ended = false
        if Self.companionLook {
            companion.onStop = { [weak self] in self?.onStop?() }
            companion.show()
            return
        }
        state.model = model
        state.phase = .starting
        state.detail = ""
        state.problem = false
        state.done = false
        state.tasking = false
        state.step = ""
        state.ask = nil
        state.level = 0
        state.activity = []
        state.expanded = false
        started = Date()
        let panel = self.panel
        let spot = Spot(rawValue: UserDefaults.standard.string(forKey: Self.spotKey) ?? "") ?? .center
        state.spot = spot
        place(panel, spot: spot)
        state.shown = false
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        DispatchQueue.main.async { [weak self] in self?.state.shown = true }
        OwnInput.overOwnWindow = { [weak self] x, y in
            MainActor.assumeIsolated {
                (self?.contains(cgX: x, cgY: y) ?? false) || LiveAnswers.shared.contains(cgX: x, cgY: y)
                    || TaskCursor.shared.contains(cgX: x, cgY: y)
            }
        }
        LiveAnswers.shared.onChange = { [weak self] showing in self?.state.answersShown = showing }
        startMouseWatch()
        NotificationCenter.default.post(name: .murmurLiveShown, object: nil)
    }

    func hide() {
        ended = true
        companion.hide()
        TaskCursor.shared.endSession()  // an answer on screen stays its reading time
        problemWork?.cancel()
        OwnInput.overOwnWindow = nil
        LiveAnswers.shared.acting = false
        stopMouseWatch()
        guard let panel = panelStorage, panel.isVisible else { return }
        state.shown = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, !self.state.shown else { return }
            panel.orderOut(nil)
        }
    }

    /// Live ended (the orb may still be fading out): a task that's winding down has no more to show.
    private var ended = false

    /// What Live is doing now.
    func set(_ phase: LivePhase, _ detail: String) {
        guard !ended else { return }
        if Self.companionLook {
            LiveAnswers.shared.acting = phase == .working
            companion.set(phase, detail)
            return
        }
        // In Live the orb alone shows the task: a bird left at the pointer from before goes.
        TaskCursor.shared.idle()
        if phase != .thinking, phase != .working { state.tasking = false }
        state.step = ""
        state.done = false
        lastPhase = (phase, detail)
        LiveAnswers.shared.acting = phase == .working
        guard !state.problem else { return }  // a problem stays up for its moment, then this shows
        state.phase = phase
        state.record(phase: phase, detail: detail)
        if !detail.isEmpty || phase == .listening || phase == .starting { state.detail = detail }
    }

    /// A command's result: typed on screen under the orb (LiveAnswers).
    func answer(_ text: String) {
        if Self.companionLook {
            companion.answer(text)
            return
        }
        set(.listening, "")
        LiveAnswers.shared.showAnswer(text, target: nil)
    }

    /// A status line from the code that runs commands: shown as work in progress. The session's own lines ("Live: …
    /// is listening · Esc twice stops", "You: …") are already on the orb as its phases.
    func status(_ line: String) {
        if Self.companionLook {
            // Only what you said shows (in the bubble); the steps stay in the log.
            if line.hasPrefix("You: ") { companion.set(.hearing, String(line.dropFirst(5))) }
            return
        }
        if line.hasPrefix("Live: ") { return }
        if line.hasPrefix("You: ") { set(.hearing, String(line.dropFirst(5))); return }
        set(.working, line.hasPrefix("Murmur: ") ? String(line.dropFirst(8)) : line)
    }

    /// Something that went wrong (or a short note): under the orb for a moment, then back to what Live is doing.
    func flash(_ text: String, problem: Bool) {
        if Self.companionLook {
            companion.flash(text, problem: problem)
            return
        }
        problemWork?.cancel()
        state.problem = problem
        state.done = !problem
        state.detail = text
        if !problem {
            // Done: a green check for its moment, then the orb rests.
            state.ask = nil
            state.tasking = false
            state.phase = .listening
            lastPhase = (.listening, "")
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.state.problem || self.state.done else { return }  // something newer shows already
            // A step that came while the problem showed keeps its words.
            let step = self.state.step
            self.state.problem = false
            self.state.detail = ""
            self.set(self.lastPhase.0, self.lastPhase.1)
            self.state.step = step
        }
        problemWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (problem ? 4 : 1.8), execute: work)
    }

    func level(_ value: Float) {
        if Self.companionLook {
            companion.level(value)
            return
        }
        // Eased, so the orb breathes with your voice rather than flickers.
        state.level = state.level * 0.6 + max(0, min(1, value)) * 0.4
    }

    // MARK: The window

    private var panel: NSPanel {
        if let panelStorage { return panelStorage }
        let panel = LiveBarPanel(contentRect: NSRect(origin: .zero, size: Self.size),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false  // the orb draws its own
        // Over full-screen apps and on every Space, never hidden because Murmur isn't the active app, and never
        // taking the keyboard from the app you're in. Clicks pass through everywhere but the orb (startMouseWatch).
        panel.level = .screenSaver
        panel.hidesOnDeactivate = false
        panel.canHide = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        PrivateWindows.apply(panel)
        let view = LiveOrbWindowView(state: state, stop: { [weak self] in self?.onStop?() },
                                     drag: { [weak self] dx, dy in self?.drag(dx, dy) },
                                     dropped: { [weak self] in self?.dropped() },
                                     stopTask: { [weak self] in
                                         TaskCursor.shared.onStop?()
                                         self?.finished()
                                     },
                                     reply: { words in TaskCursor.shared.onReply?(words) })
        let host = LiveOrbHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: Self.size)
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
        panelStorage = panel
        return panel
    }

    /// The screen the pointer is on (where you're looking).
    private func pointerScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
    }

    /// The orb's centre in the window (top-left origin) for a spot.
    static func orbCenter(_ spot: Spot) -> CGPoint {
        let half = orb / 2
        switch spot {
        case .left: return CGPoint(x: 34 + half, y: orbTop + half)
        case .center: return CGPoint(x: size.width / 2, y: orbTop + half)
        case .right: return CGPoint(x: size.width - 34 - half, y: orbTop + half)
        }
    }

    /// The window's frame: the orb's top 10 pt under the menu bar, at the spot's side.
    private func frame(for spot: Spot, on screen: NSScreen) -> NSRect {
        let area = screen.visibleFrame, size = Self.size
        let center = Self.orbCenter(spot)
        let orbX: CGFloat
        switch spot {
        case .left: orbX = area.minX + 16 + Self.orb / 2
        case .center: orbX = area.midX
        case .right: orbX = area.maxX - 16 - Self.orb / 2
        }
        let top = area.maxY - 10 + Self.orbTop  // the window's top edge, above the orb by orbTop
        return NSRect(x: (orbX - center.x).rounded(), y: (top - size.height).rounded(), width: size.width, height: size.height)
    }

    private func place(_ panel: NSPanel, spot: Spot, animated: Bool = false) {
        guard let screen = panel.isVisible ? (panel.screen ?? pointerScreen()) : pointerScreen() else { return }
        panel.setFrame(frame(for: spot, on: screen), display: true, animate: animated)
        publishHome(frame(for: spot, on: screen), spot: spot)
    }

    /// Tell the answers where "under the orb" is (below the caption), and what to keep clear of.
    private func publishHome(_ frame: NSRect, spot: Spot) {
        let mainTop = NSScreen.screens.first?.frame.maxY ?? frame.maxY
        let c = Self.orbCenter(spot)
        let orbX = frame.minX + c.x
        let orbBottom = mainTop - frame.maxY + Self.orbTop + Self.orb  // global, top-left origin
        LiveAnswers.shared.home = CGPoint(x: orbX, y: orbBottom + 62)
        LiveAnswers.shared.homeArea = CGRect(x: orbX - Self.orb / 2 - 8, y: orbBottom - Self.orb - 8,
                                             width: Self.orb + 16, height: Self.orb + 16)
    }

    private var dragStart: NSPoint?
    private var dragging = false

    private func drag(_ dx: CGFloat, _ dy: CGFloat) {
        guard let panel = panelStorage else { return }
        dragging = true
        if dragStart == nil { dragStart = panel.frame.origin }
        guard let start = dragStart else { return }
        panel.setFrameOrigin(NSPoint(x: start.x + dx, y: start.y - dy))
    }

    /// Let go: it settles at the nearest of the three spots along the top, and stays there next time.
    private func dropped() {
        dragStart = nil
        dragging = false
        guard let panel = panelStorage, let screen = panel.screen ?? pointerScreen() else { return }
        let area = screen.visibleFrame, third = area.width / 3
        let orbX = panel.frame.minX + Self.orbCenter(state.spot).x
        let spot: Spot = orbX < area.minX + third ? .left : orbX > area.maxX - third ? .right : .center
        UserDefaults.standard.set(spot.rawValue, forKey: Self.spotKey)
        let target = frame(for: spot, on: screen)
        // The orb moves within the window as the spot changes: jump the window so the orb stays put, then glide.
        let shift = Self.orbCenter(spot).x - Self.orbCenter(state.spot).x
        panel.setFrameOrigin(NSPoint(x: panel.frame.minX - shift, y: panel.frame.minY))
        state.spot = spot
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            panel.animator().setFrame(target, display: true)
        }
        publishHome(target, spot: spot)
    }

    /// The orb's circle in global points (top-left origin).
    private func orbRect() -> CGRect? {
        guard let panel = panelStorage, panel.isVisible, let main = NSScreen.screens.first else { return nil }
        let c = Self.orbCenter(state.spot)
        let x = panel.frame.minX + c.x, y = main.frame.maxY - panel.frame.maxY + c.y
        let r = Self.orb / 2 + 2
        return CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)
    }

    /// Whether a point in event coordinates (top-left origin, on the main display) is on the orb, or on the card
    /// under it while a task waits for you: a click or drag there is you using it, not taking over the step Live is
    /// doing.
    private func contains(cgX: Double, cgY: Double) -> Bool {
        onOrb(cgX: cgX, cgY: cgY) || onCard(cgX: cgX, cgY: cgY)
    }

    private func onCard(cgX: Double, cgY: Double) -> Bool {
        guard state.ask != nil, state.cardRect.width > 1, let panel = panelStorage, panel.isVisible,
              let main = NSScreen.screens.first else { return false }
        let top = Double(main.frame.maxY - panel.frame.maxY)
        return state.cardRect.contains(CGPoint(x: cgX - Double(panel.frame.minX), y: cgY - top))
    }

    private func onOrb(cgX: Double, cgY: Double) -> Bool {
        guard let r = orbRect() else { return false }
        let dx = cgX - Double(r.midX), dy = cgY - Double(r.midY)
        return dx * dx + dy * dy <= Double(r.width * r.width / 4)
    }

    /// The window lets every click through except on the orb: the bloom and the caption never take a click from the
    /// app under them.
    private func startMouseWatch() {
        mouseTimer?.invalidate()
        let t = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateMouse() }
        }
        RunLoop.main.add(t, forMode: .common)
        mouseTimer = t
    }

    private func stopMouseWatch() {
        mouseTimer?.invalidate()
        mouseTimer = nil
        panelStorage?.ignoresMouseEvents = true
    }

    private func updateMouse() {
        guard let panel = panelStorage, let main = NSScreen.screens.first else { return }
        let m = NSEvent.mouseLocation
        let x = Double(m.x), y = Double(main.frame.maxY - m.y)
        let over = onOrb(cgX: x, cgY: y)
        let takes = over || dragging || onCard(cgX: x, cgY: y)
        if panel.ignoresMouseEvents == takes { panel.ignoresMouseEvents = !takes }
        restIfNothingRuns()
        if state.hover != over { state.hover = over }
        // A tip for the first moments of a session.
        let tip = Date().timeIntervalSince(started) < 6
        if state.tip != tip { state.tip = tip }
    }
}

/// Never the key window: typing stays in the app you're in.
private final class LiveBarPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Takes the first click (the panel is never key).
private final class LiveOrbHostingView<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class LiveBarState: ObservableObject {
    struct Activity: Identifiable, Equatable {
        let id = UUID()
        let phase: LivePhase
        let detail: String
    }

    @Published var model = ""
    @Published var phase: LivePhase = .starting
    @Published var detail = ""
    @Published var problem = false
    @Published var level: Float = 0
    @Published var shown = false
    @Published var spot: LiveBar.Spot = .center
    @Published var hover = false
    @Published var tip = true
    /// An answer is typed on screen: the caption leaves out the step line.
    @Published var answersShown = false
    /// A task is running, and what its step is, in a few words (empty: just "Thinking" or "Working").
    @Published var tasking = false
    @Published var step = ""
    /// The task waits for you: what to do (nil: it doesn't), and whether that's because you took over.
    @Published var ask: String?
    @Published var paused = false
    /// "Done", for its moment.
    @Published var done = false
    /// Where the waiting card is in the window (top-left origin), for clicks.
    var cardRect: CGRect = .zero
    /// A short, inspectable account of the current turn. The orb stays minimal by
    /// default; holding it opens this without stealing focus from the active app.
    @Published var expanded = false
    @Published var activity: [Activity] = []

    func record(phase: LivePhase, detail: String) {
        let clean = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, phase != .listening else { return }
        if activity.last?.phase == phase && activity.last?.detail == clean { return }
        activity.append(Activity(phase: phase, detail: clean))
        if activity.count > 4 { activity.removeFirst(activity.count - 4) }
    }
}

/// The window's content: the orb at its spot, the caption under it.
private struct LiveOrbWindowView: View {
    @ObservedObject var state: LiveBarState
    let stop: () -> Void
    let drag: (CGFloat, CGFloat) -> Void
    let dropped: () -> Void
    let stopTask: () -> Void
    let reply: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Waiting for you, or done: the orb is still, in its colour, but shows that it hears you when you talk.
    private var look: LiveOrbLook {
        if state.done { return .resting }
        if state.ask != nil { return state.phase == .hearing || state.level > 0.12 ? .listening : .resting }
        return LiveOrbLook.look(for: state.phase, level: state.level, problem: state.problem)
    }

    private var tone: OrbTone {
        if state.problem { return .problem }
        if state.done { return .done }
        if state.ask != nil { return state.paused ? .paused : .waiting }
        return .usual
    }

    /// The task's step, or its state in a word: with a dot in the state's colour, as beside the pointer.
    private var isStep: Bool {
        if state.problem { return false }
        return state.done || (state.tasking && (state.phase == .thinking || state.phase == .working))
    }

    private var caption: (label: String?, text: String)? {
        if state.ask != nil { return nil }  // the card says it
        if state.problem { return ("Didn't work", state.detail) }
        if state.done { return (nil, state.detail.isEmpty ? "Done" : state.detail) }
        if isStep {
            if !state.step.isEmpty { return (nil, state.step) }
            return (nil, state.phase == .thinking ? "Thinking" : "Working")
        }
        if state.phase == .starting { return (nil, "Starting \(state.model) · Esc twice stops") }
        if let text = LiveOrbLook.caption(phase: state.phase, detail: state.detail, answersShown: state.answersShown) {
            return (state.phase == .thinking ? "Thinking" : nil, text)
        }
        if state.tip && state.phase == .listening { return (nil, "Say what to do · Esc twice stops") }
        return nil
    }

    var body: some View {
        let center = LiveBar.orbCenter(state.spot)
        ZStack(alignment: .topLeading) {
            Color.clear
            LiveOrb(look: look, level: CGFloat(state.level), tone: tone, hover: state.hover,
                    reduceMotion: reduceMotion)
                .frame(width: LiveOrb.canvas, height: LiveOrb.canvas)
                .contentShape(Circle().size(width: LiveBar.orb, height: LiveBar.orb)
                    .offset(x: (LiveOrb.canvas - LiveBar.orb) / 2, y: (LiveOrb.canvas - LiveBar.orb) / 2))
                .gesture(
                    LongPressGesture(minimumDuration: 0.45)
                        .onEnded { _ in state.expanded.toggle() }
                        .exclusively(before: TapGesture().onEnded { stop() })
                )
                .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
                    .onChanged { drag($0.translation.width, $0.translation.height) }
                    .onEnded { _ in dropped() })
                .help("Stop Live mode (or press Esc twice). Drag to move it.")
                .accessibilityElement()
                .accessibilityLabel("Murmur Live")
                .accessibilityValue(state.ask ?? caption?.text ?? "")
                .accessibilityHint("Stops Live mode")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction(.default, stop)
                .position(x: center.x, y: center.y)
            if let caption {
                LiveCaption(label: caption.label, text: caption.text, problem: state.problem,
                            bars: !isStep && (state.phase == .hearing || look == .listening), level: CGFloat(state.level),
                            reduceMotion: reduceMotion, dot: isStep ? (state.done ? tone.base : LiveLook.coral) : nil)
                    .frame(maxWidth: 560)
                    .frame(width: LiveBar.size.width - 24, alignment: captionAlignment)
                    .offset(x: 12, y: LiveBar.captionTop)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
            if let ask = state.ask {
                HandOverCard(phase: state.paused ? .paused : .waiting, ask: ask, stop: stopTask,
                             go: { reply(state.paused ? "continue" : "done") },
                             heard: state.problem || state.phase == .hearing ? state.detail : "", taps: true)
                    .background(GeometryReader { proxy in
                        Color.clear
                            .onAppear { state.cardRect = proxy.frame(in: .named(Self.space)) }
                            .onChange(of: proxy.frame(in: .named(Self.space))) { state.cardRect = $0 }
                    })
                    .frame(width: LiveBar.size.width - 24, alignment: captionAlignment)
                    .offset(x: 12, y: LiveBar.captionTop)
                    .transition(.opacity)
            }
            if state.expanded, state.ask == nil {
                LiveSessionStrip(phase: state.phase, activity: state.activity, problem: state.problem)
                    .frame(width: LiveBar.size.width - 40)
                    .offset(x: 20, y: LiveBar.orbTop + LiveBar.orb + 58)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                    .allowsHitTesting(false)
            }
        }
        .frame(width: LiveBar.size.width, height: LiveBar.size.height, alignment: .topLeading)
        .coordinateSpace(name: Self.space)
        .animation(.easeOut(duration: 0.2), value: caption?.text)
        .animation(.easeOut(duration: 0.2), value: state.ask)
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: state.expanded)
        .scaleEffect(state.shown ? 1 : 0.9, anchor: UnitPoint(x: center.x / LiveBar.size.width, y: center.y / LiveBar.size.height))
        .opacity(state.shown ? 1 : 0)
        .animation(.spring(response: 0.32, dampingFraction: 0.8), value: state.shown)
        .environment(\.colorScheme, .dark)
    }

    private static let space = "liveOrbWindow"

    private var captionAlignment: Alignment {
        switch state.spot {
        case .left: return .leading
        case .center: return .center
        case .right: return .trailing
        }
    }
}

/// The inspectable layer of Live. It gives the user the same at-a-glance sense
/// of progress as a fast computer-use session, but deliberately remains an
/// overlay rather than becoming another app window to manage.
private struct LiveSessionStrip: View {
    let phase: LivePhase
    let activity: [LiveBarState.Activity]
    let problem: Bool

    private var title: String {
        if problem { return "Needs attention" }
        switch phase {
        case .listening, .hearing: return "Listening"
        case .thinking: return "Planning next step"
        case .working: return "Working"
        case .speaking: return "Replying"
        case .starting: return "Starting Live"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle().fill(problem ? LiveLook.coralDeep : LiveLook.coralLight).frame(width: 7, height: 7)
                Text(title).font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("Hold orb to hide")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white.opacity(0.46))
            }
            ForEach(activity.suffix(3)) { event in
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Image(systemName: icon(for: event.phase))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(event.phase == .working ? LiveLook.peach : LiveLook.coralLight)
                        .frame(width: 12)
                    Text(event.detail)
                        .font(.system(size: 13))
                        .foregroundColor(LiveLook.cream.opacity(0.9))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            HStack(spacing: 5) {
                Text("Esc twice to stop")
                Text("•")
                Text("Your input takes over instantly")
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(.white.opacity(0.5))
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.13), lineWidth: 1))
        }
        .shadow(color: .black.opacity(0.34), radius: 18, y: 10)
    }

    private func icon(for phase: LivePhase) -> String {
        switch phase {
        case .listening, .hearing: return "waveform"
        case .thinking: return "sparkles"
        case .working: return "cursorarrow.click"
        case .speaking: return "text.bubble"
        case .starting: return "circle.dotted"
        }
    }
}

/// The frosted caption under the orb: sound bars while you talk, "Thinking" while it thinks, then the words.
private struct LiveCaption: View {
    let label: String?
    let text: String
    let problem: Bool
    let bars: Bool
    let level: CGFloat
    let reduceMotion: Bool
    /// A task's step: a dot in the state's colour, and the start of the words kept when they're long.
    var dot: Color?

    var body: some View {
        HStack(spacing: 9) {
            if let dot { Circle().fill(dot).frame(width: 7, height: 7) }
            if bars { LiveLevelBars(level: level, reduceMotion: reduceMotion).frame(width: 13, height: 14) }
            if let label {
                Text(label)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(problem ? LiveLook.coral : LiveLook.coralFresh)
            }
            Text(text)
                .font(.system(size: 15))
                .foregroundColor(LiveLook.cream)
                .lineLimit(1)
                .truncationMode(dot == nil ? .head : .tail)
        }
        .padding(.leading, 14)
        .padding(.trailing, 16)
        .padding(.vertical, 8)
        .background(CaptionGlass())
    }
}

private struct CaptionGlass: View {
    var body: some View {
        ZStack {
            LiveFrost().clipShape(Capsule())
            Capsule().fill(Color(red: 0.094, green: 0.071, blue: 0.110).opacity(0.5))
            Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.35), radius: 15, y: 12)
    }
}

/// Three little bars that move with your voice.
private struct LiveLevelBars: View {
    let level: CGFloat
    let reduceMotion: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 2) {
                ForEach(0..<3, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(LiveLook.coralLight)
                        .frame(width: 3, height: barHeight(i, t))
                }
            }
            .frame(height: 14)
        }
    }

    private func barHeight(_ i: Int, _ t: Double) -> CGFloat {
        if reduceMotion { return 8 }
        let wave = 0.5 + 0.5 * sin(t * 7 + Double(i) * 1.1)
        let k = 0.35 + 0.65 * min(1, Double(level) * 1.6 + 0.25) * wave
        return CGFloat(14 * k)
    }
}

/// What colour the orb is lit in, and the small mark on it: coral as usual, amber when a task waits for you, green
/// when it's done, red when it didn't work. The same as the bird beside the pointer.
enum OrbTone: Equatable {
    case usual, waiting, paused, done, problem

    var base: Color {
        switch self {
        case .usual: return LiveLook.coral
        case .waiting, .paused: return CursorLook.amber
        case .done: return CursorLook.green
        case .problem: return CursorLook.red
        }
    }

    var light: Color { self == .usual ? LiveLook.peach : LiveLook.cream }

    var mark: String? {
        switch self {
        case .usual: return nil
        case .waiting: return "hand.raised.fill"
        case .paused: return "pause.fill"
        case .done: return "checkmark"
        case .problem: return "exclamationmark"
        }
    }
}

/// The orb's place on screen: the starling itself, moving with what Murmur is doing (LiveMascot), over the orb's
/// light. Where its frames aren't there (a run from source without the app bundle), the orb as it was: a glass sphere
/// with the bird inside and a thin bright ring round it. Drawn on a canvas a little bigger than the orb, for its
/// bloom and ripples.
struct LiveOrb: View {
    let look: LiveOrbLook
    let level: CGFloat
    let tone: OrbTone
    let hover: Bool
    let reduceMotion: Bool

    static let canvas: CGFloat = 156

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion)) { context in
            LiveOrbFrame(look: look, t: reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate, level: level,
                         tone: tone, hover: hover, still: reduceMotion)
        }
    }
}

/// One frame of the orb at time `t`.
private struct LiveOrbFrame: View {
    let look: LiveOrbLook
    let t: Double
    let level: CGFloat
    let tone: OrbTone
    let hover: Bool
    let still: Bool

    private var d: CGFloat { LiveBar.orb }

    private var ringOpacity: Double {
        if tone != .usual { return 1 }
        switch look {
        case .resting: return hover ? 0.7 : 0.45
        case .starting: return 0.55 + 0.25 * sin(t * 3)
        case .listening, .speaking: return 0.95
        case .thinking: return 0.6  // the comet outside it is the bright one
        case .working: return 1
        }
    }

    /// The ring's angle, in degrees: slow while working, still otherwise (thinking has its own comet).
    private var ringAngle: Double {
        if still { return 0 }
        switch look {
        case .working: return t * 129
        case .starting: return t * 90
        default: return 0
        }
    }

    private var bloomOpacity: Double {
        let l = Double(level)
        if tone != .usual { return look == .listening ? min(0.75, 0.45 + 0.5 * l) : 0.5 }
        switch look {
        case .resting: return 0
        case .starting: return 0.15
        case .listening: return min(0.75, 0.35 + 0.5 * l)
        case .speaking: return 0.4
        case .thinking: return 0.45
        case .working: return still ? 0.85 : 0.7 + 0.3 * (0.5 + 0.5 * sin(t * 3.9))
        }
    }

    private var bloomScale: CGFloat {
        if still { return 1 }
        switch look {
        case .listening, .speaking: return 1 + 0.06 * CGFloat(sin(t * 3.5)) + 0.12 * level
        default: return 1
        }
    }

    private var auraOpacity: Double { look == .working ? 0.85 : 0 }

    var body: some View {
        if MascotFrames.shared.available { mascot } else { orb }
    }

    /// The starling itself in place of the glass orb: it breathes while it waits, leans in while you talk, looks up
    /// at its dots while Murmur thinks or works, and hops with a check when a task is done. The light behind it is
    /// the orb's: it swells with your voice, pulses while Murmur works, and takes the state's colour (amber when a
    /// task waits for you, green when it's done, red when it didn't work), with the same small mark.
    private var mascot: some View {
        ZStack {
            OrbBloom(tone: tone)
                .frame(width: d + 68, height: d + 68)
                .scaleEffect(bloomScale)
                .opacity(bloomOpacity)
            LiveMascot(clip: MascotClip.clip(look: look, done: tone == .done), still: still)
                .scaleEffect(hover ? 1.05 : 1, anchor: .bottom)
                .shadow(color: Color.black.opacity(0.3), radius: 5, y: 3)
                .offset(LiveMascot.offset)
            // Done has the bird's own check mark; the other states keep the orb's.
            if let mark = tone.mark, tone != .done {
                Image(systemName: mark)
                    .font(.system(size: 13, weight: .heavy))
                    .foregroundColor(.white)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(tone.base))
                    .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
                    .offset(x: d / 2 - 11, y: d / 2 - 11)
            }
        }
        .frame(width: LiveOrb.canvas, height: LiveOrb.canvas)
        .animation(.easeOut(duration: 0.5), value: look)
        .animation(.easeOut(duration: 0.25), value: tone)
        .animation(.easeOut(duration: 0.2), value: hover)
    }

    private var orb: some View {
        ZStack {
            OrbBloom(tone: tone)
                .frame(width: d + 68, height: d + 68)
                .scaleEffect(bloomScale)
                .opacity(bloomOpacity)
            if look == .listening && !still {
                OrbRipple(t: t, offset: 0, level: level).frame(width: d, height: d)
                OrbRipple(t: t, offset: 0.5, level: level).frame(width: d, height: d)
            }
            if look == .working && !still {
                // The ring pulses outwards while Murmur acts, as the bird's does beside the pointer.
                OrbPulse(t: t, offset: 0).frame(width: d, height: d)
                OrbPulse(t: t, offset: 0.5).frame(width: d, height: d)
            }
            OrbRing(tone: tone)
                .frame(width: d, height: d)
                .rotationEffect(.degrees(ringAngle))
                .opacity(ringOpacity)
            if look == .thinking { OrbComet(angle: still ? -90 : t * 300).frame(width: d + 14, height: d + 14) }
            OrbGlass(auraOpacity: auraOpacity, auraAngle: still ? 0 : t * 72, listening: look == .listening)
                .frame(width: d - 8, height: d - 8)
            if let mark = tone.mark {
                Image(systemName: mark)
                    .font(.system(size: 13, weight: .heavy))
                    .foregroundColor(.white)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(tone.base))
                    .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
                    .offset(x: d / 2 - 11, y: d / 2 - 11)
            }
        }
        .frame(width: LiveOrb.canvas, height: LiveOrb.canvas)
        .animation(.easeOut(duration: 0.5), value: look)
        .animation(.easeOut(duration: 0.25), value: tone)
    }
}

private struct OrbBloom: View {
    let tone: OrbTone
    var body: some View {
        Circle()
            .fill(RadialGradient(colors: [tone.base.opacity(0.6), tone.light.opacity(0.2), Color.clear],
                                 center: .center, startRadius: 0, endRadius: 76))
            .blur(radius: 6)
    }
}

private struct OrbRipple: View {
    let t: Double
    let offset: Double
    let level: CGFloat
    var body: some View {
        let p = (t / 1.9 + offset).truncatingRemainder(dividingBy: 1)
        Circle()
            .strokeBorder(LiveLook.coralLight.opacity(0.8), lineWidth: 1.5)
            .scaleEffect(1 + 0.7 * p)
            .opacity((1 - p) * Double(0.55 + 0.45 * min(1, level * 2)))
    }
}

/// A ring going outwards while Murmur works.
private struct OrbPulse: View {
    let t: Double
    let offset: Double
    var body: some View {
        let p = (t / 2.4 + offset).truncatingRemainder(dividingBy: 1)
        Circle()
            .strokeBorder(LiveLook.coral, lineWidth: 3)
            .scaleEffect(1 + 0.46 * p)
            .opacity(0.6 * (1 - p))
    }
}

/// A comet round the orb while Murmur works out the next step.
private struct OrbComet: View {
    let angle: Double
    var body: some View {
        Circle()
            .trim(from: 0, to: 0.28)
            .stroke(AngularGradient(gradient: Gradient(colors: [LiveLook.coral.opacity(0), LiveLook.cream]),
                                    center: .center, startAngle: .degrees(0), endAngle: .degrees(101)),
                    style: StrokeStyle(lineWidth: 4, lineCap: .round))
            .rotationEffect(.degrees(angle))
    }
}

/// The thin bright ring: a comet of coral and peach on a faint coral track; whole and in the state's colour when a
/// task waits, is done or didn't work.
private struct OrbRing: View {
    let tone: OrbTone
    var body: some View {
        if tone == .usual { comet } else { Circle().strokeBorder(tone.base, lineWidth: 3) }
    }

    private var comet: some View {
        let base = LiveLook.coral
        let stops: [Gradient.Stop] = [
            .init(color: base.opacity(0.12), location: 0),
            .init(color: base.opacity(0.12), location: 0.4),
            .init(color: base, location: 0.7),
            .init(color: LiveLook.peach, location: 0.84),
            .init(color: base.opacity(0.12), location: 1),
        ]
        return Circle().strokeBorder(AngularGradient(gradient: Gradient(stops: stops), center: .center), lineWidth: 3)
    }
}

/// The dark glass sphere: lit from the top left, warm light swirling inside while Murmur works, the bird in front.
private struct OrbGlass: View {
    let auraOpacity: Double
    let auraAngle: Double
    let listening: Bool

    var body: some View {
        let top = Color(red: 0.263, green: 0.224, blue: 0.243)     // #43393E
        let middle = Color(red: 0.118, green: 0.090, blue: 0.098)  // #1E1719
        let bottom = Color(red: 0.047, green: 0.035, blue: 0.039)  // #0C090A
        ZStack {
            Circle().fill(RadialGradient(colors: [top, middle, bottom], center: UnitPoint(x: 0.34, y: 0.26),
                                         startRadius: 0, endRadius: 62))
            OrbAura(angle: auraAngle).opacity(auraOpacity)
            Circle().fill(LinearGradient(colors: [Color.clear, Color.black.opacity(0.55)], startPoint: UnitPoint(x: 0.5, y: 0.5),
                                         endPoint: .bottom))
            Ellipse()
                .fill(RadialGradient(colors: [Color.white.opacity(0.26), Color.clear], center: .center, startRadius: 0, endRadius: 18))
                .frame(width: 36, height: 21)
                .offset(x: -8, y: -24)
            StarlingMark(.mono(LiveLook.coralLight), listening: listening)
                .frame(width: 48, height: 32)
                .shadow(color: LiveLook.coral.opacity(0.55), radius: 6)
        }
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(LinearGradient(colors: [Color.white.opacity(0.22), Color.clear],
                                                      startPoint: .top, endPoint: .center), lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 14, y: 10)
    }
}

/// Warm light swirling inside the sphere.
private struct OrbAura: View {
    let angle: Double
    var body: some View {
        let colors: [Color] = [LiveLook.coral.opacity(0), LiveLook.coral.opacity(0.75), LiveLook.peach.opacity(0.6),
                               LiveLook.coralDeep.opacity(0.7), LiveLook.coral.opacity(0)]
        Circle()
            .fill(AngularGradient(colors: colors, center: .center))
            .scaleEffect(1.15)
            .blur(radius: 9)
            .rotationEffect(.degrees(angle))
    }
}
