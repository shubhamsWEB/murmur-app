import AppKit
import MurmurScreenAgent
import SwiftUI

/// Live mode's orb: a glass sphere with Murmur's starling inside, just under the menu bar while a session is on, like
/// OpenAI's Skydive. Only the light changes: the ring breathes and ripples while you talk (your words under it), a
/// comet runs round it while Murmur thinks, it fills with warm light while Murmur works, and it rests while it waits.
/// Click it to stop; drag it and it snaps to the left, centre or right of the top. Esc twice still stops Live.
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
    static let size = NSSize(width: 600, height: 216)
    /// The orb's diameter, and where its centre sits in the window (from the top-left) for each spot.
    static let orb: CGFloat = 84
    static let orbTop: CGFloat = 42
    static let spotKey = "liveBarSpot"

    var isVisible: Bool { panelStorage?.isVisible ?? false }

    /// The window takes clicks though the pointer is off the orb (the check: it never should).
    var takesClicksOffTheOrb: Bool {
        guard let panel = panelStorage, let main = NSScreen.screens.first else { return false }
        let m = NSEvent.mouseLocation
        return !panel.ignoresMouseEvents && !contains(cgX: Double(m.x), cgY: Double(main.frame.maxY - m.y))
    }

    /// Open the orb for a session on `model`.
    func show(model: String) {
        state.model = model
        state.phase = .starting
        state.detail = ""
        state.problem = false
        state.level = 0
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
            }
        }
        LiveAnswers.shared.onChange = { [weak self] showing in self?.state.answersShown = showing }
        startMouseWatch()
    }

    func hide() {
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

    /// What Live is doing now.
    func set(_ phase: LivePhase, _ detail: String) {
        lastPhase = (phase, detail)
        LiveAnswers.shared.acting = phase == .working
        guard !state.problem else { return }  // a problem stays up for its moment, then this shows
        state.phase = phase
        if !detail.isEmpty || phase == .listening || phase == .starting { state.detail = detail }
    }

    /// A command's result: typed on screen under the orb (LiveAnswers).
    func answer(_ text: String) {
        set(.listening, "")
        LiveAnswers.shared.show(text)
    }

    /// A status line from the code that runs commands: shown as work in progress. The session's own lines ("Live: …
    /// is listening · Esc twice stops", "You: …") are already on the orb as its phases.
    func status(_ line: String) {
        if line.hasPrefix("Live: ") { return }
        if line.hasPrefix("You: ") { set(.hearing, String(line.dropFirst(5))); return }
        set(.working, line.hasPrefix("Murmur: ") ? String(line.dropFirst(8)) : line)
    }

    /// Something that went wrong (or a short note): under the orb for a moment, then back to what Live is doing.
    func flash(_ text: String, problem: Bool) {
        problemWork?.cancel()
        state.problem = problem
        state.phase = problem ? state.phase : .working
        state.detail = text
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.state.problem = false
            self.set(self.lastPhase.0, self.lastPhase.1)
        }
        problemWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    func level(_ value: Float) {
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
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        PrivateWindows.apply(panel)
        let view = LiveOrbWindowView(state: state, stop: { [weak self] in self?.onStop?() },
                                     drag: { [weak self] dx, dy in self?.drag(dx, dy) },
                                     dropped: { [weak self] in self?.dropped() })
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

    /// Whether a point in event coordinates (top-left origin, on the main display) is on the orb: a click or drag
    /// there is you using it, not taking over the step Live is doing.
    private func contains(cgX: Double, cgY: Double) -> Bool {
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
        let over = contains(cgX: Double(m.x), cgY: Double(main.frame.maxY - m.y))
        let takes = over || dragging
        if panel.ignoresMouseEvents == takes { panel.ignoresMouseEvents = !takes }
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
}

/// The window's content: the orb at its spot, the caption under it.
private struct LiveOrbWindowView: View {
    @ObservedObject var state: LiveBarState
    let stop: () -> Void
    let drag: (CGFloat, CGFloat) -> Void
    let dropped: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var look: LiveOrbLook { LiveOrbLook.look(for: state.phase, level: state.level, problem: state.problem) }

    private var caption: (label: String?, text: String)? {
        if state.problem { return ("Didn't work", state.detail) }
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
            LiveOrb(look: look, level: CGFloat(state.level), problem: state.problem, hover: state.hover,
                    reduceMotion: reduceMotion)
                .frame(width: LiveOrb.canvas, height: LiveOrb.canvas)
                .contentShape(Circle().size(width: LiveBar.orb, height: LiveBar.orb)
                    .offset(x: (LiveOrb.canvas - LiveBar.orb) / 2, y: (LiveOrb.canvas - LiveBar.orb) / 2))
                .onTapGesture(perform: stop)
                .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
                    .onChanged { drag($0.translation.width, $0.translation.height) }
                    .onEnded { _ in dropped() })
                .help("Stop Live mode (or press Esc twice). Drag to move it.")
                .accessibilityElement()
                .accessibilityLabel("Murmur Live")
                .accessibilityHint("Stops Live mode")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction(.default, stop)
                .position(x: center.x, y: center.y)
            if let caption {
                LiveCaption(label: caption.label, text: caption.text, problem: state.problem,
                            bars: state.phase == .hearing || look == .listening, level: CGFloat(state.level),
                            reduceMotion: reduceMotion)
                    .frame(maxWidth: 560)
                    .frame(width: LiveBar.size.width - 24, alignment: captionAlignment)
                    .offset(x: 12, y: LiveBar.orbTop + LiveBar.orb + 12)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: LiveBar.size.width, height: LiveBar.size.height, alignment: .topLeading)
        .animation(.easeOut(duration: 0.2), value: caption?.text)
        .scaleEffect(state.shown ? 1 : 0.9, anchor: UnitPoint(x: center.x / LiveBar.size.width, y: center.y / LiveBar.size.height))
        .opacity(state.shown ? 1 : 0)
        .animation(.spring(response: 0.32, dampingFraction: 0.8), value: state.shown)
        .environment(\.colorScheme, .dark)
    }

    private var captionAlignment: Alignment {
        switch state.spot {
        case .left: return .leading
        case .center: return .center
        case .right: return .trailing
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

    var body: some View {
        HStack(spacing: 9) {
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
                .truncationMode(.head)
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

/// The orb: a glass sphere with the bird inside and a thin bright ring round it. Drawn on a canvas a little bigger
/// than the orb, for its bloom and ripples.
struct LiveOrb: View {
    let look: LiveOrbLook
    let level: CGFloat
    let problem: Bool
    let hover: Bool
    let reduceMotion: Bool

    static let canvas: CGFloat = 156

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion)) { context in
            LiveOrbFrame(look: look, t: reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate, level: level,
                         problem: problem, hover: hover, still: reduceMotion)
        }
    }
}

/// One frame of the orb at time `t`.
private struct LiveOrbFrame: View {
    let look: LiveOrbLook
    let t: Double
    let level: CGFloat
    let problem: Bool
    let hover: Bool
    let still: Bool

    private var d: CGFloat { LiveBar.orb }

    private var ringOpacity: Double {
        switch look {
        case .resting: return hover ? 0.7 : 0.45
        case .starting: return 0.55 + 0.25 * sin(t * 3)
        case .listening, .speaking: return 0.95
        case .thinking, .working: return 1
        }
    }

    /// The comet's angle, in degrees: fast while thinking, slow while working, still otherwise.
    private var ringAngle: Double {
        if still { return 0 }
        switch look {
        case .thinking: return t * 400
        case .working: return t * 129
        case .starting: return t * 90
        default: return 0
        }
    }

    private var bloomOpacity: Double {
        let l = Double(level)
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
        ZStack {
            OrbBloom(problem: problem)
                .frame(width: d + 68, height: d + 68)
                .scaleEffect(bloomScale)
                .opacity(bloomOpacity)
            if look == .listening && !still {
                OrbRipple(t: t, offset: 0, level: level).frame(width: d, height: d)
                OrbRipple(t: t, offset: 0.5, level: level).frame(width: d, height: d)
            }
            OrbRing(problem: problem)
                .frame(width: d, height: d)
                .rotationEffect(.degrees(ringAngle))
                .opacity(ringOpacity)
            OrbGlass(auraOpacity: auraOpacity, auraAngle: still ? 0 : t * 72, listening: look == .listening)
                .frame(width: d - 8, height: d - 8)
        }
        .frame(width: LiveOrb.canvas, height: LiveOrb.canvas)
        .animation(.easeOut(duration: 0.5), value: look)
    }
}

private struct OrbBloom: View {
    let problem: Bool
    var body: some View {
        let core = problem ? LiveLook.coralDeep : LiveLook.coral
        Circle()
            .fill(RadialGradient(colors: [core.opacity(0.6), LiveLook.peach.opacity(0.2), Color.clear],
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

/// The thin bright ring: a comet of coral and peach on a faint coral track.
private struct OrbRing: View {
    let problem: Bool
    var body: some View {
        let base = problem ? LiveLook.coralDeep : LiveLook.coral
        let stops: [Gradient.Stop] = [
            .init(color: base.opacity(0.12), location: 0),
            .init(color: base.opacity(0.12), location: 0.4),
            .init(color: base, location: 0.7),
            .init(color: LiveLook.peach, location: 0.84),
            .init(color: base.opacity(0.12), location: 1),
        ]
        Circle().strokeBorder(AngularGradient(gradient: Gradient(stops: stops), center: .center), lineWidth: 3)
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
