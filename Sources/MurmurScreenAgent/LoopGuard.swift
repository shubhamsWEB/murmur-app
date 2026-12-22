import Foundation

/// Notices a brain going round in circles and says what to do about it.
///
/// 21 Dec log: asked to "solve this logo on screen", the text-only brain ran `inspect 0 0 1280 831` 45 times in 45
/// seconds with nothing else in between, until the user pressed Esc. `inspect` zooms into a picture, which a text-only
/// model never gets, so it can only answer the same nothing; the brain's own repeat guard did not catch it. This one
/// counts the same step run again with no different step between, and escalates: a nudge, then a stop.
public struct LoopGuard: Sendable {
    public enum Verdict: Equatable, Sendable {
        case fine
        /// Tell the brain to do something else.
        case nudge(String)
        /// Give up: the task is going nowhere.
        case stop(String)
    }

    /// The same step this many times in the last `recent` steps earns a nudge, and more of them a stop.
    public var nudgeAt = 3
    public var stopAt = 6
    public var recent = 10

    private var steps: [String] = []
    private var nudged: Set<String> = []

    public init() {}

    /// Steps that read or zoom and change nothing: running one again can only return the same thing.
    static let looks: Set<String> = ["inspect", "wait", "highlight"]

    /// Steps a task legitimately repeats (page down again, tab again, wait again).
    static let repeatable: Set<String> = ["scroll", "press", "type", "hold", "release", "wait", "move"]

    /// A step's identity: the verb and its arguments, with the spacing and case gone.
    static func signature(_ line: String) -> String {
        line.lowercased().split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
    }

    public mutating func record(_ line: String, textOnly: Bool) -> Verdict {
        let sig = Self.signature(line)
        guard !sig.isEmpty else { return .fine }
        let verb = sig.split(separator: " ").first.map(String.init) ?? ""
        // Bookkeeping lines (note, say, done, task) change nothing and are not a different step.
        if ["note", "say", "done", "task"].contains(verb) { return .fine }
        if Self.repeatable.contains(verb) { return .fine }
        steps.append(sig)
        if steps.count > recent { steps.removeFirst(steps.count - recent) }
        let same = steps.filter { $0 == sig }.count
        // `inspect` on a model that is sent no pictures can never show anything new: one repeat is already too many.
        let blind = textOnly && verb == "inspect"
        if same >= stopAt || (blind && same >= 4) {
            return .stop("It kept repeating the same step without getting anywhere, so I stopped.")
        }
        if same >= nudgeAt || (blind && same >= 2), !nudged.contains(sig) {
            nudged.insert(sig)
            return .nudge(blind
                ? "`inspect` zooms into a picture and you are not sent pictures, so it will show you nothing new. "
                  + "Work from the element list or the screen text you were given. If the page has no element list, "
                  + "use keyboard steps (press, type), open a link by its address, or ask the user what to do."
                : "You have run the same step (\(line.prefix(80))) \(same) times and the screen is not changing. "
                  + "Do something different: another element, a keyboard step, or tell the user what is in the way.")
        }
        return .fine
    }

    /// A real change on screen (a new page, a click that landed): earlier repeats no longer count.
    public mutating func progressed() { steps.removeAll(); nudged.removeAll() }
}
