import Foundation

/// One ledger of what Live is doing, so a sentence is never run as a stranger.
///
/// Before this, every sentence you said started a brain session that knew nothing about the one before: "Click play for
/// free" went to a small model that had never heard of the Sudoku site, the router picked a model size per sentence, and
/// a misheard word ran literally (21 Dec log). The conductor keeps a short list of recent tasks (the goal, what you said
/// since, how it ended, whether it's waiting on you) and, for each new sentence, decides in context:
///   - a reply or follow-up to the task in hand (it continues that task, on the same or a stronger model, with a brief
///     that carries the goal, what has happened and what the assistant last asked), or
///   - a new task (a self-contained request, or nothing recent to follow).
/// Pure logic, no UI and no model call, so it is unit-tested. The brief is plain text for the brain's request.
public struct TaskConductor: Sendable {
    public enum Status: String, Sendable { case running, waiting, done, failed, stopped }

    public struct Task: Sendable, Equatable {
        public let id: Int
        /// What the task was first asked, as heard.
        public var goal: String
        /// What you said after it, in order (follow-ups, replies, corrections).
        public var said: [String] = []
        /// The largest model tier any step of this task has needed. It only goes up.
        public var tier: TaskTier
        public var status: Status = .running
        /// How it ended, or what it last asked you.
        public var outcome: String?
        public var updated: Date
    }

    public struct Plan: Sendable, Equatable {
        public let taskID: Int
        /// The request text for the brain: the sentence alone for a new task, the brief for a follow-up.
        public let brief: String
        public let tier: TaskTier
        public let isFollowUp: Bool
    }

    /// How long a task stays "the one in hand" after its last activity.
    public var window: TimeInterval = 180
    /// Tasks kept (oldest dropped).
    public var keep = 6
    public private(set) var tasks: [Task] = []
    private var nextID = 1

    public init() {}

    /// Live's own "carry on with the task put aside" request: it already carries its task, so it is not planned again.
    public static func isResume(_ text: String) -> Bool { text.hasPrefix("Carry on with this task") }

    // MARK: Planning

    /// The task this sentence belongs to and the request text for it. Records it in the ledger.
    /// `interrupting`: it was said while the task before was still going, which is put aside for it.
    public mutating func plan(_ utterance: String, interrupting: Bool = false, now: Date = Date()) -> Plan {
        let said = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        let sentenceTier = TaskRouter.tier(for: said)
        if let index = current(now: now), Self.follows(said, tasks[index]) {
            tasks[index].said.append(said)
            tasks[index].tier = Self.higher(tasks[index].tier, sentenceTier)
            let task = tasks[index]  // the brief is written from it as it stands (a waiting task says what it asked)
            tasks[index].status = .running
            tasks[index].updated = now
            return Plan(taskID: task.id, brief: Self.brief(for: task, saying: said, interrupting: interrupting), tier: task.tier,
                        isFollowUp: true)
        }
        let task = Task(id: nextID, goal: said, tier: sentenceTier, updated: now)
        nextID += 1
        tasks.append(task)
        if tasks.count > keep { tasks.removeFirst(tasks.count - keep) }
        return Plan(taskID: task.id, brief: said, tier: task.tier, isFollowUp: false)
    }

    /// How a task ended. A closing question leaves it waiting for your reply.
    public mutating func finish(_ id: Int, status: Status, message: String, now: Date = Date()) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        tasks[index].outcome = text.isEmpty ? nil : String(text.prefix(300))
        tasks[index].status = status == .done && text.hasSuffix("?") ? .waiting : status
        tasks[index].updated = now
    }

    /// The model stepped up mid-task: later sentences of this task start at that tier.
    public mutating func raise(_ id: Int, to tier: TaskTier) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[index].tier = Self.higher(tasks[index].tier, tier)
    }

    /// Esc or "stop": nothing is in hand any more, so the next sentence starts clean.
    public mutating func clear() { tasks.removeAll() }

    /// The newest task still in the window.
    func current(now: Date) -> Int? {
        guard let index = tasks.indices.last, now.timeIntervalSince(tasks[index].updated) < window else { return nil }
        return index
    }

    // MARK: Is this sentence part of that task?

    /// Words that begin a next step or an answer, never a request of their own.
    static let leaders: Set<String> = [
        "and", "also", "then", "now", "next", "okay", "ok", "yes", "yeah", "yep", "no", "nope", "sure", "please", "aur",
        "phir", "fir", "haan", "nahi", "click", "tap", "press", "choose", "select", "pick", "scroll", "type", "enter",
        "sign", "log", "login", "allow", "accept", "confirm", "submit", "continue", "go", "back", "play", "start",
        "close", "that", "this", "it", "them", "the", "first", "second", "third", "last", "same", "again", "wait",
    ]

    /// A reply to what it asked, a next step ("click play"), a correction, or a sentence that shares words with the task.
    /// A long sentence of its own, with nothing in common, is a new task.
    static func follows(_ text: String, _ task: Task) -> Bool {
        let words = SarvamRealtime.words(text)
        guard !words.isEmpty else { return false }
        // Waiting on a reply, or still in hand when this came (it was put aside for it): what they say is about it.
        if task.status == .waiting || task.status == .running { return words.count <= 25 }
        // A question about the task ("how long will you take?", "can you start with one box?") is about it.
        if text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?"), words.count <= 25 { return true }
        if SarvamRealtime.isCorrection(text) { return true }
        if let first = words.first, leaders.contains(first), words.count <= 10 { return true }
        if words.count <= 4 { return true }
        let context = ([task.goal] + task.said + [task.outcome ?? ""]).joined(separator: " ")
        return SarvamRealtime.relates(text, to: context)
    }

    static func higher(_ a: TaskTier, _ b: TaskTier) -> TaskTier { rank(a) >= rank(b) ? a : b }
    private static func rank(_ t: TaskTier) -> Int { t == .quick ? 0 : t == .standard ? 1 : 2 }

    // MARK: The brief

    /// What the brain is told for a follow-up: the task so far, then the new sentence, with the speech-recognition caveat.
    static func brief(for task: Task, saying text: String, interrupting: Bool = false) -> String {
        var lines = ["You are partway through a task for the user. Task: \"\(task.goal.prefix(240))\"."]
        let earlier = task.said.dropLast().suffix(4)
        if !earlier.isEmpty {
            lines.append("They added: " + earlier.map { "\"\($0.prefix(160))\"" }.joined(separator: "; ") + ".")
        }
        if let outcome = task.outcome, !outcome.isEmpty {
            lines.append(task.status == .waiting ? "You last asked them: \"\(outcome.prefix(300))\"."
                                                 : "The last run ended with: \"\(outcome.prefix(300))\".")
        }
        lines.append("They now say: \"\(text.prefix(400))\". Take it as a reply or the next step of this task if it fits, "
                     + "or as a new request if it plainly doesn't.")
        if interrupting {
            lines.append("That task was still going when they said this: do what they say now, then finish the task in the same go, "
                         + "unless this changes it or it's already done.")
        }
        lines.append("This was heard by speech recognition and may have misheard words: read it in light of the task, "
                     + "and look at the screen first, since earlier steps may already be done.")
        return lines.joined(separator: " ")
    }
}
