#if canImport(AppKit)
import AppKit
import StarlingClient
import StarlingCore

/// Live mode on screen, as the companion: the little pointer that rides beside your cursor with one word on its pill
/// (Listening, Thinking, Working, Done, or a few plain words when something's wrong), what you said in a bubble while
/// you speak, a short answer in a bubble beside it, and a longer one as a card you can copy or close. Only that: the
/// steps it takes, the tools and the model's thinking stay in the log, never on screen. When Murmur moves the pointer
/// the companion flies with it. Its windows are left out of screen capture, so the model never sees them.
@MainActor
public final class LiveCompanion {
    /// The pill's stop button.
    public var onStop: (() -> Void)? {
        didSet { overlay.model.onStop = onStop }
    }

    private let overlay = OverlayController()
    private var shown = false
    private var answerID: String?
    private var phase: LivePhase = .starting

    /// Answers longer than this (or with more than one line) go on a card, not in the bubble.
    static let bubbleLimit = 160

    public init() {
        overlay.companionHidden = false
        overlay.drawing.store.cardsShownElsewhere = false
    }

    public var isVisible: Bool { shown }

    public func show() {
        guard !shown else { return }
        shown = true
        overlay.model.set(state: .listening)
        overlay.show()
    }

    public func hide() {
        guard shown else { return }
        shown = false
        overlay.model.bubble = nil
        overlay.model.set(state: .idle)
        overlay.hide()
    }

    /// What Live is doing now: one word on the pill. While you speak, your words in the bubble.
    public func set(_ phase: LivePhase, _ detail: String) {
        self.phase = phase
        let model = overlay.model
        // An error or "Done" stays its moment; the next real phase takes over after it.
        if model.state == .error || model.state == .done, phase == .listening { return }
        switch phase {
        case .starting, .listening:
            if model.state != .listening { model.set(state: .listening) }
        case .hearing:
            if model.state != .listening { model.set(state: .listening) }
            let words = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            if !words.isEmpty { model.transcript(String(words.suffix(90))) }
        case .thinking:
            if model.bubble?.style == .transcript { model.bubble = nil }
            if model.state != .thinking { model.set(state: .thinking) }
        case .working, .speaking:
            if model.bubble?.style == .transcript { model.bubble = nil }
            if model.state != .working { model.set(state: .working) }
        }
    }

    /// The answer: a short one in the bubble, a longer one on a card beside the pointer (Copy, close). Replaces the
    /// last card.
    public func answer(_ text: String) {
        let said = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !said.isEmpty else { return }
        clearAnswer()
        let model = overlay.model
        if said.count <= Self.bubbleLimit, !said.contains("\n") {
            model.say(Self.plain(said))
        } else {
            model.bubble = nil
            let id = "murmur-answer-\(UUID().uuidString.prefix(8))"
            let pointer = Displays.pointer
            let item = DrawItem(id: id, spec: DrawSpec(shape: .answer, text: said),
                                place: DrawPlacement(rect: CGRect(x: pointer.x, y: pointer.y, width: 1, height: 1)),
                                start: BuddyModel.now)
            if (try? overlay.drawing.store.add(item)) != nil { answerID = id } else { model.say(Self.plain(String(said.prefix(Self.bubbleLimit)))) }
        }
        model.set(state: .done)
    }

    /// The task waits for the user: "Waiting for you" (or "Paused") on the pill, and what to do on a card that stays
    /// until they're back.
    public func waiting(_ ask: String, paused: Bool) {
        clearAnswer()
        overlay.model.bubble = nil
        overlay.model.set(state: paused ? .paused : .waiting)
        if !card(ask) { overlay.model.say(Self.plain(ask)) }
    }

    /// The user is back: the card goes, and the pill says it's working again.
    public func endWaiting() {
        clearAnswer()
        overlay.model.set(state: .working)
    }

    /// `text` on a card beside the pointer. False when it couldn't be drawn.
    private func card(_ text: String) -> Bool {
        let id = "murmur-answer-\(UUID().uuidString.prefix(8))"
        let pointer = Displays.pointer
        let item = DrawItem(id: id, spec: DrawSpec(shape: .answer, text: text),
                            place: DrawPlacement(rect: CGRect(x: pointer.x, y: pointer.y, width: 1, height: 1)),
                            start: BuddyModel.now)
        guard (try? overlay.drawing.store.add(item)) != nil else { return false }
        answerID = id
        return true
    }

    /// The card or bubble of the last answer goes (a new request, Esc).
    public func clearAnswer() {
        if let id = answerID { overlay.drawing.store.dismiss(id: id, byUser: false) }
        answerID = nil
        if overlay.model.bubble?.style == .say { overlay.model.bubble = nil }
    }

    /// Whether an answer is on screen now.
    public var showsAnswer: Bool {
        answerID.map { id in overlay.drawing.store.items.contains { $0.id == id } } ?? false
            || overlay.model.bubble?.style == .say
    }

    /// A moment's note: a problem in a few plain words on the pill, or "Done".
    public func flash(_ text: String, problem: Bool) {
        if problem {
            overlay.model.showError(text)
        } else {
            overlay.model.set(state: .done)
        }
    }

    /// The microphone's level: the rings follow your voice.
    public func level(_ value: Float) { overlay.model.setMicLevel(Double(value)) }

    /// Markdown's marks out of a one-line answer for the bubble (the card renders them itself).
    static func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
    }
}
#endif
