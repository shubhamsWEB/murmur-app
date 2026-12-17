#if canImport(AppKit)
import AppKit
import Combine
import StarlingClient
import StarlingCore
import SwiftUI

/// Live's answers, typed on the screen itself: a frosted box beside what it's about, joined to it by a short line and
/// a glowing dot, typing at about 45 characters a second, then hiding by itself (LiveAnswerTiming). Point at a box to
/// keep it; click it, or say "okay", to close it; three at most, a new one pushes out the oldest. An answer about
/// nothing on screen sits under the orb. Boxes are Murmur's own windows, so they're left out of what Live sends the
/// model, and while Murmur is working they let clicks through to the app under them.
///
/// The model's `answer` and `card` drawings come here from the drawing layer (`attach`): the drawing layer keeps them
/// (so `erase`, `clear` and Esc still work, and the brain hears when one is closed) but no longer draws them.
@MainActor
public final class LiveAnswers {
    public static let shared = LiveAnswers()

    /// Under the orb (global points, top-left origin): where an answer about nothing on screen goes. Set by the orb.
    public var home: CGPoint?
    /// The orb and its caption, which boxes keep clear of.
    public var homeArea: CGRect?
    /// Murmur is working: boxes let every click through, so its own clicks reach the app under them.
    public var acting = false
    /// Boxes came or went (the orb hides its step line while an answer is up).
    public var onChange: ((Bool) -> Void)?
    /// Each box shown and closed, and why (for app.log).
    public var log: ((String) -> Void)?

    private var boxes: [Box] = []
    private var timer: Timer?
    private var store: DrawingStore?
    private var storeWatch: AnyCancellable?
    /// Drawing-layer item id -> when it would have faded there (an item that leaves the layer on its own clock keeps
    /// its box; one erased or cleared closes it).
    private var mirrored: [String: Double] = [:]
    private var recent: [(text: String, at: Date)] = []

    public init() {}

    public var isShowing: Bool { boxes.contains { !$0.closing } }

    /// Frames of the boxes on screen (global points, top-left origin).
    public var frames: [CGRect] { boxes.filter { !$0.closing }.map(\.place.box) }

    /// True when a box is at this point (event coordinates): a click there is the person using the box.
    public func contains(cgX: Double, cgY: Double) -> Bool {
        frames.contains { $0.insetBy(dx: -4, dy: -4).contains(CGPoint(x: cgX, y: cgY)) }
    }

    /// Every box is left out of screen sharing (the window server's own setting); Live's frames leave out all of
    /// Murmur's windows anyway.
    public var hiddenFromSharing: Bool { boxes.allSatisfy { $0.panel.sharingType == .none } }

    /// A screen's whole frame in global points, top-left origin.
    public static func cgFrame(of screen: NSScreen) -> CGRect { cgRect(screen.frame) }

    /// The model wrote an answer on screen itself (its `answer` line) in the last `seconds`: the words it finishes
    /// with are then not typed again as a second box.
    public func answeredOnScreen(within seconds: Double) -> Bool {
        lastDrawnAnswer.map { Date().timeIntervalSince($0) <= seconds } ?? false
    }

    private var lastDrawnAnswer: Date?

    /// A new request starts: what the model wrote on screen before belongs to the one before.
    public func newRequest() { lastDrawnAnswer = nil }

    /// The same answer was shown in the last 30 s (the model drew it and then said it again).
    public func shownRecently(_ text: String) -> Bool {
        let key = Self.key(text)
        recent.removeAll { Date().timeIntervalSince($0.at) > 30 }
        return !key.isEmpty && recent.contains { $0.text == key }
    }

    // MARK: Showing and closing

    /// Type `text` on screen beside `target` (global points, top-left origin; nil: under the orb).
    public func show(_ text: String, target: CGRect? = nil) {
        show(text, target: target, item: nil)
    }

    private func show(_ raw: String, target: CGRect?, item: String?) {
        // Only an answer: never the model's thinking, a log line or a secret (LiveAnswerFilter).
        let text = LiveAnswerText.plain(LiveAnswerFilter.clean(raw))
        guard !text.isEmpty else { return }
        recent.append((Self.key(text), Date()))
        // Three at most: a new one pushes out the oldest.
        while boxes.filter({ !$0.closing }).count >= 3, let oldest = boxes.first(where: { !$0.closing }) {
            close(oldest, byUser: false, why: "a fourth one came")
        }
        let size = Self.boxSize(text)
        let screen = Self.screen(containing: target.map { CGPoint(x: $0.midX, y: $0.midY) } ?? home)
        var avoid = boxes.filter { !$0.closing }.map(\.place.box)
        if let homeArea { avoid.append(homeArea) }
        let fallbackHome = CGPoint(x: screen.midX, y: screen.minY + 150)
        let place = LiveAnswerPlacement.place(size: size, target: target, home: home ?? fallbackHome, screen: screen,
                                              avoid: avoid)
        let box = Box(text: text, item: item, target: target, place: place, scrolls: size.height >= Self.maxHeight)
        box.onClose = { [weak self, weak box] in
            guard let self, let box else { return }
            self.close(box, byUser: true)
        }
        boxes.append(box)
        log?("shown \(item == nil ? "from Murmur" : "from the model's drawing") (\(place.side.rawValue)): \(text.prefix(80))")
        box.panel.orderFrontRegardless()
        OwnWindows.set(box.panel.windowNumber, ignoresMouseEvents: true)
        DispatchQueue.main.async { box.state.shown = true }
        startTimer()
        onChange?(true)
    }

    /// "Okay": every box goes.
    public func dismissAll() {
        for box in boxes where !box.closing { close(box, byUser: true) }
    }

    /// The newest box goes.
    public func dismissNewest() {
        if let box = boxes.last(where: { !$0.closing }) { close(box, byUser: true) }
    }

    private func close(_ box: Box, byUser: Bool, why: String = "") {
        guard !box.closing else { return }
        log?("closed (\(why.isEmpty ? (byUser ? "by you" : "its time was up") : why)): \(box.text.prefix(40))")
        box.closing = true
        box.state.shown = false
        box.panel.ignoresMouseEvents = true
        OwnWindows.set(box.panel.windowNumber, ignoresMouseEvents: true)
        if let id = box.item, mirrored.removeValue(forKey: id) != nil {
            store?.dismiss(id: id, byUser: byUser)  // the brain hears the user closed it
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak box] in
            guard let self, let box else { return }
            box.panel.orderOut(nil)
            OwnWindows.set(box.panel.windowNumber, ignoresMouseEvents: false)
            self.boxes.removeAll { $0 === box }
            self.publishClicks()
            if self.boxes.isEmpty { self.stopTimer() }
        }
        onChange?(isShowing)
    }

    // MARK: The drawing layer

    /// Show the drawing layer's answers and notes as typed boxes (it stops drawing them itself).
    public func attach(_ store: DrawingStore) {
        detach()
        self.store = store
        store.cardsShownElsewhere = true
        storeWatch = store.$board.sink { [weak self] board in
            let items = board.items
            DispatchQueue.main.async { self?.sync(items) }
        }
    }

    /// Stop following the drawing layer (the session or command ended). Boxes already up keep their own time.
    public func detach(_ only: DrawingStore? = nil) {
        if let only, only !== store { return }  // another layer is attached now: leave it
        storeWatch?.cancel()
        storeWatch = nil
        store?.cardsShownElsewhere = false
        store = nil
        mirrored.removeAll()
        for box in boxes { box.item = nil }
    }

    private func sync(_ items: [DrawItem]) {
        guard let store else { return }
        let cards = items.filter { $0.spec.shape == .answer || $0.spec.shape == .card }
        let ids = Set(cards.map(\.id))
        for (id, until) in mirrored where !ids.contains(id) {
            mirrored[id] = nil
            // Faded on the drawing layer's own clock: the box keeps to its own. Erased, cleared or Esc: it goes.
            if store.now >= until { continue }
            if let box = boxes.first(where: { $0.item == id }) {
                box.item = nil
                close(box, byUser: false, why: "the model erased it, or it was cleared")
            }
        }
        for item in cards where mirrored[item.id] == nil {
            mirrored[item.id] = item.until
            if item.spec.shape == .answer { lastDrawnAnswer = Date() }
            let free = item.spec.shape == .answer && item.spec.nums.isEmpty && item.spec.element == nil
            let target: CGRect? = free ? nil
                : (item.onElement ? item.place.rect : CGRect(origin: item.place.anchor, size: .zero))
            show(item.spec.text ?? "", target: target, item: item.id)
        }
    }

    // MARK: The clock: typing, the time line, hiding, hover

    private func startTimer() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private var lastTick = Date()

    private func tick() {
        let now = Date()
        let dt = now.timeIntervalSince(lastTick)
        lastTick = now
        let mouse = Self.cgPoint(NSEvent.mouseLocation)
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for box in boxes where !box.closing {
            let over = box.place.box.contains(mouse)
            // Pointing at a box keeps it: its clock stops while the pointer is on it.
            if over && !acting { box.started += dt }
            let elapsed = now.timeIntervalSince(box.started)
            let count = box.text.count
            let typed = LiveAnswerTiming.typed(count, elapsed: elapsed, reduceMotion: reduce)
            if typed != box.state.typed { box.state.typed = typed }
            let left = LiveAnswerTiming.timeLeft(elapsed: elapsed, typing: box.typing, reading: box.reading)
            if abs(left - box.state.timeLeft) > 0.004 { box.state.timeLeft = left }
            let takes = over && !acting
            if box.panel.ignoresMouseEvents == takes {
                box.panel.ignoresMouseEvents = !takes
                OwnWindows.set(box.panel.windowNumber, ignoresMouseEvents: !takes)
            }
            if left <= 0 && !over { close(box, byUser: false) }
        }
        publishClicks()
    }

    /// The boxes that take clicks right now, for drive mode's click check.
    private func publishClicks() {
        let rects = boxes.filter { !$0.closing && !$0.panel.ignoresMouseEvents }.map(\.place.box)
        OwnWindows.setTakingClicks(rects, source: "answers")
    }

    // MARK: Geometry

    static let width: CGFloat = 380
    static let maxHeight: CGFloat = 420
    static let font = NSFont.systemFont(ofSize: 15)
    /// Padding 12 + 12, the header 18 + 4, the time line 10 + 2.
    static let chrome: CGFloat = 58

    /// The box's full size once typed: narrower for a short answer.
    static func boxSize(_ text: String) -> CGSize {
        let one = (text as NSString).size(withAttributes: [.font: font])
        let width = min(width, max(220, ceil(one.width) + 36))
        let r = (text as NSString).boundingRect(with: CGSize(width: width - 32, height: 4000),
                                                options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                attributes: [.font: font, .paragraphStyle: Self.paragraph])
        // Line height 23 (the design's): 5 pt more per line than the font's own.
        let lines = max(1, (ceil(r.height) / font.boundingRectForFont.height).rounded())
        let height = ceil(r.height) + 5 * lines + chrome + 4
        return CGSize(width: width, height: min(maxHeight, height))
    }

    static let paragraph: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byWordWrapping
        return p
    }()

    /// The usable area of the screen at a point (global points, top-left origin); the main screen when unknown.
    static func screen(containing point: CGPoint?) -> CGRect {
        let screens = NSScreen.screens
        guard let main = screens.first else { return CGRect(x: 0, y: 0, width: 1440, height: 900) }
        let chosen = point.flatMap { p in screens.first { cgRect($0.frame).contains(p) } } ?? NSScreen.main ?? main
        return cgRect(chosen.visibleFrame)
    }

    /// AppKit (bottom-left origin) to global points with the origin at the top left of the main screen.
    static func cgRect(_ r: NSRect) -> CGRect {
        let h = NSScreen.screens.first?.frame.maxY ?? r.maxY
        return CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
    }

    static func nsRect(_ r: CGRect) -> NSRect {
        let h = NSScreen.screens.first?.frame.maxY ?? r.maxY
        return NSRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
    }

    static func cgPoint(_ p: NSPoint) -> CGPoint {
        let h = NSScreen.screens.first?.frame.maxY ?? p.y
        return CGPoint(x: p.x, y: h - p.y)
    }

    static func key(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(80))
    }

    // MARK: One box

    @MainActor
    final class Box {
        let text: String
        var item: String?
        let place: LiveAnswerPlacement
        let state: AnswerBoxState
        let panel: AnswerPanel
        var started = Date()
        var closing = false
        let typing: Double
        let reading: Double
        var onClose: (() -> Void)?

        init(text: String, item: String?, target: CGRect?, place: LiveAnswerPlacement, scrolls: Bool) {
            self.text = text
            self.item = item
            self.place = place
            typing = LiveAnswerTiming.typingTime(text.count)
            reading = LiveAnswerTiming.readingTime(words: LiveAnswerTiming.wordCount(text))
            // The window holds the box, its line and dot, and the glow round the target: nothing else of it takes clicks.
            var area = place.box.insetBy(dx: -28, dy: -28)
            if let dot = place.dot { area = area.union(CGRect(x: dot.x - 16, y: dot.y - 16, width: 32, height: 32)) }
            let glow: CGRect? = target.flatMap { t -> CGRect? in
                guard t.width > 4, t.height > 4, t.width < 900, t.height < 500 else { return nil }
                return t.insetBy(dx: -5, dy: -3)
            }
            if let glow { area = area.union(glow.insetBy(dx: -14, dy: -14)) }
            area = area.integral
            func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - area.minX, y: p.y - area.minY) }
            state = AnswerBoxState(text: text, size: area.size,
                                   box: place.box.offsetBy(dx: -area.minX, dy: -area.minY),
                                   dot: place.dot.map(local), joint: place.joint.map(local),
                                   glow: glow.map { $0.offsetBy(dx: -area.minX, dy: -area.minY) }, scrolls: scrolls)
            panel = AnswerPanel(contentRect: LiveAnswers.nsRect(area), styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false  // the box draws its own
            panel.level = .screenSaver
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.canHide = false
            panel.becomesKeyOnlyIfNeeded = true
            panel.isMovable = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.isReleasedWhenClosed = false
            panel.sharingType = .none
            let host = AnswerHostingView(rootView: AnswerBoxView(state: state, close: { [weak self] in self?.onClose?() }))
            host.frame = NSRect(origin: .zero, size: area.size)
            panel.contentView = host
        }
    }
}

/// Never key or main: typing stays in the app you're in.
final class AnswerPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Takes the first click (the panel is never key).
final class AnswerHostingView<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class AnswerBoxState: ObservableObject {
    let text: String
    let size: CGSize
    let box: CGRect
    let dot: CGPoint?
    let joint: CGPoint?
    let glow: CGRect?
    let scrolls: Bool
    @Published var typed = 0
    @Published var timeLeft: Double = 1
    @Published var shown = false

    init(text: String, size: CGSize, box: CGRect, dot: CGPoint?, joint: CGPoint?, glow: CGRect?, scrolls: Bool) {
        self.text = text
        self.size = size
        self.box = box
        self.dot = dot
        self.joint = joint
        self.glow = glow
        self.scrolls = scrolls
    }
}

// MARK: - The look (the design's colours)

public enum LiveLook {
    public static let coral = Color(red: 1.0, green: 0.435, blue: 0.380)            // #FF6F61
    public static let coralLight = Color(red: 1.0, green: 0.541, blue: 0.478)       // #FF8A7A
    public static let coralFresh = Color(red: 1.0, green: 0.690, blue: 0.620)       // #FFB09E
    public static let coralDeep = Color(red: 0.886, green: 0.333, blue: 0.290)      // #E2554A
    public static let peach = Color(red: 1.0, green: 0.878, blue: 0.784)            // #FFE0C8
    public static let cream = Color(red: 0.984, green: 0.957, blue: 0.933)          // #FBF4EE
    public static let header = Color(red: 0.851, green: 0.722, blue: 0.682)         // #D9B8AE
    public static let glass = Color(red: 0.102, green: 0.078, blue: 0.102)          // #1A141A
}

/// The window server's blur of whatever is behind (frosted glass).
public struct LiveFrost: NSViewRepresentable {
    public init() {}

    public func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        v.appearance = NSAppearance(named: .darkAqua)
        return v
    }

    public func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Murmur's starling as one coral shape, for small sizes (the box's header).
struct LiveBirdShape: Shape {
    func path(in rect: CGRect) -> Path {
        // The 100-unit grid of the app icon; the bird spans x 12…89, y 29…79.
        let s = min(rect.width / 77, rect.height / 50)
        let ox = rect.midX - 50.5 * s, oy = rect.midY - 54 * s
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }
        var path = Path()
        path.move(to: p(30, 58)); path.addLine(to: p(12, 47)); path.addLine(to: p(16, 67)); path.closeSubpath()
        path.addEllipse(in: CGRect(origin: p(24, 41), size: CGSize(width: 48 * s, height: 38 * s)))
        path.addEllipse(in: CGRect(origin: p(53, 29), size: CGSize(width: 26 * s, height: 26 * s)))
        path.move(to: p(78, 40.5)); path.addLine(to: p(89, 44)); path.addLine(to: p(78, 47.5)); path.closeSubpath()
        return path
    }
}

/// One box with its line, its dot and the glow round what it's about.
struct AnswerBoxView: View {
    @ObservedObject var state: AnswerBoxState
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if let glow = state.glow { TargetGlow(rect: glow) }
            if let dot = state.dot, let joint = state.joint {
                Leader(from: dot, to: joint, size: state.size)
                PulseDot(at: dot, reduceMotion: reduceMotion)
            }
            AnswerCardBody(state: state, close: close)
                .frame(width: state.box.width, alignment: .topLeading)
                .offset(x: state.box.minX, y: state.box.minY + (state.shown ? 0 : 8))
        }
        .frame(width: state.size.width, height: state.size.height, alignment: .topLeading)
        .opacity(state.shown ? 1 : 0)
        .animation(.easeOut(duration: 0.45), value: state.shown)
        .environment(\.colorScheme, .dark)
    }
}

/// A soft coral outline round the element the answer is about.
private struct TargetGlow: View {
    let rect: CGRect
    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(LiveLook.coral.opacity(0.16))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(LiveLook.coralLight.opacity(0.45), lineWidth: 1))
            .shadow(color: LiveLook.coral.opacity(0.25), radius: 9)
            .frame(width: rect.width, height: rect.height)
            .offset(x: rect.minX, y: rect.minY)
            .allowsHitTesting(false)
    }
}

/// The line from the dot to the box, bright at the dot and fading towards the box.
private struct Leader: View {
    let from: CGPoint
    let to: CGPoint
    let size: CGSize
    var body: some View {
        let gradient = LinearGradient(colors: [LiveLook.coralLight.opacity(0.95), LiveLook.coralLight.opacity(0.25)],
                                      startPoint: UnitPoint(x: from.x / max(1, size.width), y: from.y / max(1, size.height)),
                                      endPoint: UnitPoint(x: to.x / max(1, size.width), y: to.y / max(1, size.height)))
        Path { p in
            p.move(to: from)
            p.addLine(to: to)
        }
        .stroke(gradient, style: StrokeStyle(lineWidth: 2, lineCap: .round))
        .allowsHitTesting(false)
    }
}

/// The glowing dot on the target, with a ring pulsing out of it.
private struct PulseDot: View {
    let at: CGPoint
    let reduceMotion: Bool
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
            let p = reduceMotion ? 0.4 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.8) / 1.8
            ZStack {
                Circle().strokeBorder(LiveLook.coralLight, lineWidth: 1.5)
                    .frame(width: 10, height: 10)
                    .scaleEffect(0.6 + 1.8 * p)
                    .opacity(0.9 * (1 - p))
                Circle().fill(LiveLook.coralLight)
                    .frame(width: 10, height: 10)
                    .shadow(color: LiveLook.coral, radius: 6)
            }
            .position(x: at.x, y: at.y)
        }
        .allowsHitTesting(false)
    }
}

/// The box: "Murmur", the typed answer (the newest letters coral, a caret while it types) and the time line.
private struct AnswerCardBody: View {
    @ObservedObject var state: AnswerBoxState
    let close: () -> Void

    private var typing: Bool { state.typed < state.text.count }

    private var typedText: Text {
        let chars = Array(state.text)
        let n = min(state.typed, chars.count)
        let freshCount = typing ? min(LiveAnswerTiming.fresh, n) : 0
        let settled = String(chars[0..<(n - freshCount)])
        let fresh = String(chars[(n - freshCount)..<n])
        var t = Text(settled).foregroundColor(LiveLook.cream)
        if !fresh.isEmpty { t = t + Text(fresh).foregroundColor(LiveLook.coralFresh) }
        if typing { t = t + Text("\u{258F}").foregroundColor(LiveLook.coralLight) }
        return t
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                LiveBirdShape().fill(LiveLook.coralLight).frame(width: 14, height: 10)
                Text("Murmur").font(.system(size: 11.5, weight: .medium)).foregroundColor(LiveLook.header)
            }
            .frame(height: 18)
            words
            Capsule().fill(Color.white.opacity(0.1))
                .frame(height: 2)
                .overlay(alignment: .leading) {
                    GeometryReader { g in
                        Capsule()
                            .fill(LinearGradient(colors: [LiveLook.coral, LiveLook.peach], startPoint: .leading, endPoint: .trailing))
                            .frame(width: g.size.width * CGFloat(state.timeLeft), height: 2)
                    }
                }
                .padding(.top, 6)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(width: state.box.width, alignment: .leading)
        .background(BoxGlass())
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onTapGesture(perform: close)
        .contextMenu {
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(state.text, forType: .string)
            }
            Button("Close", action: close)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Murmur: \(state.text)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, close)
    }

    @ViewBuilder private var words: some View {
        if state.scrolls {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    typedText.font(.system(size: 15)).lineSpacing(5)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Color.clear.frame(height: 1).id("end")
                }
                .frame(maxHeight: LiveAnswers.maxHeight - LiveAnswers.chrome)
                .onChange(of: state.typed) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
            }
        } else {
            typedText.font(.system(size: 15)).lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Frosted dark glass with a coral edge, as in the design.
private struct BoxGlass: View {
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let edge = LinearGradient(colors: [LiveLook.coralLight.opacity(0.9), Color.white.opacity(0.14), Color.white.opacity(0.05)],
                                  startPoint: .topLeading, endPoint: .bottomTrailing)
        ZStack {
            LiveFrost().clipShape(shape)
            shape.fill(LiveLook.glass.opacity(0.72))
            shape.strokeBorder(edge, lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.45), radius: 22, y: 12)
    }
}
#endif
