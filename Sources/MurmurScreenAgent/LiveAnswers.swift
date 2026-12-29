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
    private var drawnAnswers: [String] = []

    /// What the model wrote on screen as its answer to this request, when that was in the last `seconds`.
    public func writtenAnswer(within seconds: Double) -> String {
        answeredOnScreen(within: seconds) ? drawnAnswers.joined(separator: "\n") : ""
    }

    /// A new request starts: what the model wrote on screen before belongs to the one before.
    public func newRequest() {
        lastDrawnAnswer = nil
        drawnAnswers = []
    }

    /// The same answer was shown in the last 30 s (the model drew it and then said it again).
    public func shownRecently(_ text: String) -> Bool {
        let key = Self.key(text)
        recent.removeAll { Date().timeIntervalSince($0.at) > 30 }
        return !key.isEmpty && recent.contains { $0.text == key }
    }

    // MARK: A task's answer

    /// What a finished task answers: one box, the newest only, beside `target` (what it's about on screen, which glows)
    /// or beside the pointer when it's about nothing in view. It closes by itself once read, at a click anywhere else,
    /// and at "okay". `low`: at the bottom of the screen, clear of what's marked on it. `insert` types it into the app the user was in. False when there was nothing to show.
    @discardableResult
    /// `now`: where what it's about is at this moment; its highlight shows only while that's where it was drawn.
    public func showAnswer(_ text: String, target: CGRect?, now: (() -> CGRect?)? = nil, low: Bool = false,
                           insert: ((String) -> Void)? = nil) -> Bool {
        dismissAnswer()
        let words = Double(LiveAnswerTiming.wordCount(text))
        guard let box = show(text, target: target, item: nil, nearPointer: target == nil, low: low,
                             reading: min(60, 5 + 0.28 * words)) else { return false }
        box.isAnswer = true
        if let now, let target {
            box.target = target
            box.now = now
        }
        if let insert {
            box.state.insert = { [weak self, weak box] in
                guard let self, let box else { return }
                self.close(box, byUser: true)
                insert(box.text)
            }
        }
        watchElsewhere(true)
        return true
    }

    /// The task's answer goes (a new task starts, or a new answer comes). Boxes the model drew stay.
    public func dismissAnswer() {
        for box in boxes where box.isAnswer && !box.closing { close(box, byUser: false, why: "a new request") }
    }

    private var elsewhere: [Any] = []
    private var appSwitch: NSObjectProtocol?

    /// While a task's answer is up: a click anywhere else closes it, and once what's behind it moves (a scroll, another
    /// app) its highlight goes, as it would point at the wrong place. The words stay their time.
    private func watchElsewhere(_ on: Bool) {
        if !on {
            elsewhere.forEach(NSEvent.removeMonitor)
            elsewhere = []
            if let appSwitch { NSWorkspace.shared.notificationCenter.removeObserver(appSwitch) }
            appSwitch = nil
            return
        }
        guard elsewhere.isEmpty, appSwitch == nil else { return }
        if let clicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.answers { self?.close($0, byUser: true, why: "a click elsewhere") } }
        }) { elsewhere.append(clicks) }
        if let scrolls = NSEvent.addGlobalMonitorForEvents(matching: [.scrollWheel], handler: { [weak self] event in
            guard abs(event.scrollingDeltaY) + abs(event.scrollingDeltaX) > 1 else { return }
            MainActor.assumeIsolated { self?.answers { if $0.now == nil { $0.state.anchored = false } } }
        }) { elsewhere.append(scrolls) }
        appSwitch = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.answers { $0.state.anchored = false } }
            }
    }

    /// The task's answers on screen, once they've been up a moment (Murmur's own last click isn't the user's).
    private func answers(_ act: (Box) -> Void) {
        guard !acting else { return }
        for box in boxes where box.isAnswer && !box.closing && Date().timeIntervalSince(box.opened) > 0.5 { act(box) }
    }

    // MARK: Showing and closing

    /// Type `text` on screen beside `target` (global points, top-left origin; nil: under the orb).
    public func show(_ text: String, target: CGRect? = nil) {
        show(text, target: target, item: nil)
    }

    @discardableResult
    private func show(_ raw: String, target: CGRect?, item: String?, nearPointer: Bool = false, low: Bool = false,
                      reading: Double? = nil) -> Box? {
        // Only an answer: never the model's thinking, a log line or a secret (LiveAnswerFilter).
        let cleaned = LiveAnswerFilter.clean(raw)
        let text = LiveAnswerText.plain(cleaned)
        guard !text.isEmpty else { return nil }
        recent.append((Self.key(text), Date()))
        // Three at most: a new one pushes out the oldest.
        while boxes.filter({ !$0.closing }).count >= 3, let oldest = boxes.first(where: { !$0.closing }) {
            close(oldest, byUser: false, why: "a fourth one came")
        }
        let mouse = Self.cgPoint(NSEvent.mouseLocation)
        let screen = Self.screen(containing: target.map { CGPoint(x: $0.midX, y: $0.midY) } ?? (nearPointer ? mouse : home))
        // A small table is drawn as one; anything else is plain lines.
        let table = AnswerTable.split(cleaned).flatMap { parts -> AnswerTableLayout? in
            parts.table.fits ? AnswerTableLayout(parts, room: min(620, screen.width - 80) - 32) : nil
        }
        let size = table?.boxSize ?? Self.boxSize(text)
        var avoid = boxes.filter { !$0.closing }.map(\.place.box)
        if let homeArea { avoid.append(homeArea) }
        let fallbackHome = low ? CGPoint(x: screen.midX, y: screen.maxY - size.height - 24)
            : nearPointer ? LiveAnswerPlacement.beside(mouse, size: size, screen: screen)
            : home ?? CGPoint(x: screen.midX, y: screen.minY + 150)
        let place = LiveAnswerPlacement.place(size: size, target: target, home: fallbackHome, screen: screen,
                                              avoid: avoid)
        let box = Box(text: text, table: table, item: item, target: target, place: place,
                      scrolls: size.height >= Self.maxHeight, reading: reading)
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
        return box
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
        if box.isAnswer, !boxes.contains(where: { $0.isAnswer && !$0.closing }) { watchElsewhere(false) }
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
            if item.spec.shape == .answer {
                lastDrawnAnswer = Date()
                if let text = item.spec.text, !drawnAnswers.contains(text) { drawnAnswers.append(text) }
            }
            let free = item.spec.shape == .answer && item.spec.nums.isEmpty && item.spec.element == nil
            let target: CGRect? = free ? nil
                : (item.onElement ? item.place.rect : CGRect(origin: item.place.anchor, size: .zero))
            show(item.spec.text ?? "", target: target, item: item.id)
        }
    }

    // MARK: The clock: typing, hiding, hover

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

    private var ticks = 0

    private func tick() {
        let now = Date()
        let dt = now.timeIntervalSince(lastTick)
        lastTick = now
        let mouse = Self.cgPoint(NSEvent.mouseLocation)
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for box in boxes where !box.closing {
            // Its highlight and line only while what it's about is where they were drawn.
            if let now = box.now, let target = box.target {
                ticks += 1
                if ticks % 2 == 0 {
                    let asked = Date()
                    let there = now().map { MarkFollow.same($0, target) } ?? false
                    if Date().timeIntervalSince(asked) > 0.2 { box.now = nil }  // that app isn't answering: not asked again
                    if there != box.state.anchored { box.state.anchored = there }
                }
            }
            let over = box.place.box.contains(mouse)
            // Pointing at a box keeps it: its clock stops while the pointer is on it (a minute and a half at most). Only
            // once it's typed in and the pointer has moved: Murmur may have left the pointer where the box opened.
            if mouse != box.pointerAtStart { box.pointed = true }
            if over && !acting && box.pointed && box.held < 90 && box.state.typed >= box.text.count {
                box.started += dt
                box.held += dt
            }
            let hovered = over && !acting && box.pointed
            if hovered != box.state.hovered { box.state.hovered = hovered }
            let elapsed = now.timeIntervalSince(box.started)
            let count = box.text.count
            let typed = LiveAnswerTiming.typed(count, elapsed: elapsed, reduceMotion: reduce)
            if typed != box.state.typed { box.state.typed = typed }
            let left = LiveAnswerTiming.timeLeft(elapsed: elapsed, typing: box.typing, reading: box.reading)
            let takes = over && !acting
            if box.panel.ignoresMouseEvents == takes {
                box.panel.ignoresMouseEvents = !takes
                OwnWindows.set(box.panel.windowNumber, ignoresMouseEvents: !takes)
            }
            if left <= 0 && (!over || !box.pointed || box.held >= 90) { close(box, byUser: false) }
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
    /// Padding 12 + 12.
    static let chrome: CGFloat = 24

    /// The box's full size once typed: narrower for a short answer.
    static func boxSize(_ text: String) -> CGSize {
        let one = (text as NSString).size(withAttributes: [.font: font])
        let width = min(width, max(120, ceil(one.width) + 40))
        let r = (text as NSString).boundingRect(with: CGSize(width: width - 32, height: 4000),
                                                options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                attributes: [.font: font, .paragraphStyle: Self.paragraph])
        // Line height 23 (the design's): 5 pt more per line than the font's own.
        let lines = max(1, (ceil(r.height) / font.boundingRectForFont.height).rounded())
        let height = ceil(r.height) + 5 * lines + chrome + 4
        return CGSize(width: width, height: min(maxHeight, height))
    }

    /// The height of `text` in the box's own type, `width` wide.
    static func textHeight(_ text: String, width: CGFloat) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let r = (text as NSString).boundingRect(with: CGSize(width: width, height: 4000),
                                                options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                attributes: [.font: font, .paragraphStyle: paragraph])
        return ceil(r.height) + 5 * max(1, (ceil(r.height) / font.boundingRectForFont.height).rounded())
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
        /// A finished task's answer (not a box the model drew while it works).
        var isAnswer = false
        /// What it's about: where it was, and where it is now.
        var target: CGRect?
        var now: (() -> CGRect?)?
        let opened = Date()
        let pointerAtStart = LiveAnswers.cgPoint(NSEvent.mouseLocation)
        var pointed = false
        /// Seconds the pointer has kept it open.
        var held = 0.0

        init(text: String, table: AnswerTableLayout? = nil, item: String?, target: CGRect?, place: LiveAnswerPlacement,
             scrolls: Bool, reading: Double? = nil) {
            self.text = text
            self.item = item
            self.place = place
            typing = LiveAnswerTiming.typingTime(text.count)
            self.reading = reading ?? LiveAnswerTiming.readingTime(words: LiveAnswerTiming.wordCount(text))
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
            state = AnswerBoxState(text: text, table: table, size: area.size,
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
            panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.isReleasedWhenClosed = false
            panel.sharingType = .none
            let host = AnswerHostingView(rootView: AnswerBoxView(state: state, close: { [weak self] in self?.onClose?() }))
            host.safeAreaRegions = []  // drawn where it's meant to be, by the menu bar and the notch too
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
    let table: AnswerTableLayout?
    let size: CGSize
    let box: CGRect
    let dot: CGPoint?
    let joint: CGPoint?
    let glow: CGRect?
    let scrolls: Bool
    @Published var typed = 0
    @Published var shown = false
    /// What it's about is still where it was: the highlight and the line to it show.
    @Published var anchored = true
    @Published var hovered = false
    /// Types it into the app the user was in, when it can go there.
    var insert: (() -> Void)?

    init(text: String, table: AnswerTableLayout? = nil, size: CGSize, box: CGRect, dot: CGPoint?, joint: CGPoint?, glow: CGRect?,
         scrolls: Bool) {
        self.text = text
        self.table = table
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

/// One box with its line, its dot and the glow round what it's about.
struct AnswerBoxView: View {
    @ObservedObject var state: AnswerBoxState
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            Group {
                if let glow = state.glow { TargetGlow(rect: glow) }
                if let dot = state.dot, let joint = state.joint {
                    Leader(from: dot, to: joint, size: state.size)
                    PulseDot(at: dot, reduceMotion: reduceMotion)
                }
            }
            .opacity(state.anchored ? 1 : 0)
            .animation(.easeOut(duration: 0.2), value: state.anchored)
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
            .fill(LiveLook.coral.opacity(0.18))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(LiveLook.coral.opacity(0.9), lineWidth: 1.5))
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

/// The box: only the answer, typed in (the newest letters coral, a caret while it types). Copy and Insert come up in its
/// corner while the pointer is on it.
private struct AnswerCardBody: View {
    @ObservedObject var state: AnswerBoxState
    let close: () -> Void

    private var typing: Bool { state.typed < state.text.count }

    private var typedText: Text { typed(state.text, state.typed) }

    /// The first `count` letters of `words`, the newest of them coral, with a caret until they're all there.
    private func typed(_ words: String, _ count: Int) -> Text {
        let chars = Array(words)
        let n = max(0, min(count, chars.count))
        let typing = n < chars.count
        let freshCount = typing ? min(LiveAnswerTiming.fresh, n) : 0
        let settled = String(chars[0..<(n - freshCount)])
        let fresh = String(chars[(n - freshCount)..<n])
        var t = Text(settled).foregroundColor(LiveLook.cream)
        if !fresh.isEmpty { t = t + Text(fresh).foregroundColor(LiveLook.coralFresh) }
        if typing { t = t + Text("\u{258F}").foregroundColor(LiveLook.coralLight) }
        return t
    }

    var body: some View {
        words
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(width: state.box.width, alignment: .leading)
        .background(BoxGlass())
        .overlay(alignment: .topTrailing) {
            if state.hovered { actions.padding(6).transition(.opacity) }
        }
        .animation(.easeOut(duration: 0.12), value: state.hovered)
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onTapGesture(perform: close)
        .contextMenu {
            Button("Copy", action: copy)
            if let insert = state.insert { Button("Insert", action: insert) }
            Button("Close", action: close)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Murmur: \(state.text)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, close)
        .accessibilityAction(named: "Copy", copy)
    }

    @State private var copied = false

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(state.text, forType: .string)
        copied = true
    }

    private var actions: some View {
        HStack(spacing: 2) {
            action(copied ? "checkmark" : "doc.on.doc", "Copy", copy)
            if let insert = state.insert { action("text.cursor", "Type it into the app you were in", insert) }
        }
        .padding(2)
        .background(Capsule().fill(LiveLook.glass.opacity(0.92)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }

    private func action(_ symbol: String, _ name: String, _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                .foregroundColor(LiveLook.cream)
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(name)
    }

    /// The words before the table as they're typed, then the table, then the words after it.
    private func tabled(_ table: AnswerTableLayout) -> some View {
        let start = table.before.count
        let end = state.text.count - table.after.count
        return VStack(alignment: .leading, spacing: AnswerTableLayout.gap) {
            if !table.before.isEmpty {
                typed(table.before, state.typed).font(.system(size: 15)).lineSpacing(5)
                    .fixedSize(horizontal: false, vertical: true)
            }
            AnswerTableView(layout: table)
                .opacity(state.typed >= start ? 1 : 0)
                .animation(.easeOut(duration: 0.35), value: state.typed >= start)
            if !table.after.isEmpty {
                typed(table.after, state.typed - end).font(.system(size: 15)).lineSpacing(5)
                    .fixedSize(horizontal: false, vertical: true)
                    .opacity(state.typed > end ? 1 : 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var words: some View {
        if let table = state.table {
            if state.scrolls {
                ScrollView(.vertical) { tabled(table) }.frame(maxHeight: LiveAnswers.maxHeight - LiveAnswers.chrome)
            } else {
                tabled(table)
            }
        } else if state.scrolls {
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

/// A small table laid out for the box: how wide each column and how high each row is, and the words around it.
@MainActor
struct AnswerTableLayout {
    static let gap: CGFloat = 10
    static let font = NSFont.systemFont(ofSize: 13)
    static let bold = NSFont.systemFont(ofSize: 13, weight: .semibold)
    static let side: CGFloat = 10
    static let edge: CGFloat = 7

    let table: AnswerTable
    let before: String
    let after: String
    let widths: [CGFloat]
    /// The header's height, then each row's.
    let heights: [CGFloat]
    let boxSize: CGSize

    init(_ parts: (before: String, table: AnswerTable, after: String), room: CGFloat) {
        table = parts.table
        before = LiveAnswerText.plain(parts.before)
        after = LiveAnswerText.plain(parts.after)
        let lines = [parts.table.header] + parts.table.rows
        // Each column as wide as its longest cell; when that's too much, the widest ones wrap.
        var want: [CGFloat] = []
        for column in 0..<parts.table.columns {
            var longest: CGFloat = 0
            for line in lines {
                longest = max(longest, ceil((line[column].text as NSString).size(withAttributes: [.font: Self.bold]).width))
            }
            want.append(max(44, longest + 2 * Self.side + 2))
        }
        var over = want.reduce(0, +) - room
        while over > 0.5, let widest = want.max(), widest > 60 {
            let wide = want.indices.filter { want[$0] >= widest - 0.5 }
            let next = max(60, want.filter { $0 < widest - 0.5 }.max() ?? 60)
            let cut = min(widest - next, over / CGFloat(wide.count))
            for i in wide { want[i] -= max(0.5, cut) }
            over = want.reduce(0, +) - room
        }
        let columnWidths = want.map { $0.rounded(.down) }
        widths = columnWidths
        var rowHeights: [CGFloat] = []
        for row in lines {
            var tallest: CGFloat = 16
            for (cell, width) in zip(row, columnWidths) {
                let r = (cell.text as NSString).boundingRect(with: CGSize(width: width - 2 * Self.side, height: 2000),
                                                             options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                             attributes: [.font: Self.bold, .paragraphStyle: LiveAnswers.paragraph])
                tallest = max(tallest, ceil(r.height))
            }
            rowHeights.append(tallest + 2 * Self.edge)
        }
        heights = rowHeights
        // The box: at least wide enough for the words around the table to read well.
        let inner = max(columnWidths.reduce(0, +), before.isEmpty && after.isEmpty ? 0 : min(room, 330))
        var height: CGFloat = rowHeights.reduce(0, +) + LiveAnswers.chrome + 4
        for words in [before, after] where !words.isEmpty { height += LiveAnswers.textHeight(words, width: inner) + Self.gap }
        boxSize = CGSize(width: ceil(inner) + 32, height: min(LiveAnswers.maxHeight, ceil(height)))
    }
}

/// The table itself: the better value tinted, a row where nothing differs fainter.
private struct AnswerTableView: View {
    let layout: AnswerTableLayout

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row(layout.table.header, height: layout.heights[0], head: true, faint: false)
            ForEach(layout.table.rows.indices, id: \.self) { i in
                Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1)
                    .padding(.bottom, -1)
                row(layout.table.rows[i], height: layout.heights[i + 1], head: false, faint: layout.table.same(i))
            }
        }
    }

    private func row(_ cells: [AnswerTable.Cell], height: CGFloat, head: Bool, faint: Bool) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(cells.indices, id: \.self) { i in
                let best = !head && i > 0 && cells[i].strong
                Text(cells[i].text)
                    .font(.system(size: 13, weight: head || best ? .semibold : .regular))
                    .foregroundColor(best ? LiveLook.coralFresh : head || i == 0 ? LiveLook.header : LiveLook.cream)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, AnswerTableLayout.side)
                    .padding(.vertical, AnswerTableLayout.edge)
                    .frame(width: layout.widths[i], height: height, alignment: .topLeading)
                    .background(best ? LiveLook.coral.opacity(0.16) : Color.clear)
            }
        }
        .opacity(faint ? 0.5 : 1)
    }
}

/// Plain frosted dark glass.
private struct BoxGlass: View {
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        ZStack {
            LiveFrost().clipShape(shape)
            shape.fill(LiveLook.glass.opacity(0.72))
            shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.45), radius: 22, y: 12)
    }
}
#endif
