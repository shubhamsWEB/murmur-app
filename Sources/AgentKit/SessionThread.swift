import Foundation

/// The session: what the user asked Murmur in the last while and what Murmur did about each, kept as one thread, so
/// the next command carries on from it.
///
/// Before, each command began almost from nothing. `RecentWork` handed the next one only the last request, its
/// answer and any shell output, and only when it was spoken in the *same window*: with one tab switch (Gmail to
/// LinkedIn) the window's title changed and nothing was handed on at all. `TaskResume` kept the task list, but
/// only for a literal "continue". On 15 Dec a screenshot-and-post job took six commands, and each one redid the
/// post from the start, took the screenshot again and failed again at the step the one before had failed at
/// ("the screenshot is not there yet" started a new task; it didn't know a draft was open or that a file was saved).
///
/// What's kept for each command (an episode): the request, where it was said, the steps that changed something and
/// every step that failed (failures are kept on purpose: a wrong turn the model can see isn't taken twice), the task
/// list as it stood, the files it made, what it worked out, and how it ended. The next command, in any window, is
/// given the thread and decides for itself whether it follows on. Kept on this Mac only, for forty minutes after
/// the last command (and across a restart of Murmur): `session.json` beside the unfinished task.
public enum SessionThread {
    public struct Step: Codable, Sendable, Equatable {
        public let tool: String
        /// Its arguments, briefly ("path: /Users/…/shot.png, button: Media").
        public let what: String
        public let result: String
        public let failed: Bool

        public init(tool: String, what: String, result: String, failed: Bool) {
            self.tool = tool
            self.what = what
            self.result = result
            self.failed = failed
        }
    }

    public enum Ending: String, Codable, Sendable {
        /// It called the job done.
        case finished
        /// It answered or reported, with the job (or its list) not finished.
        case unfinished
        /// It ran out of steps or time.
        case ranOut
        /// The user stopped it.
        case stopped
        /// It ended on a question to the user.
        case asked
    }

    public struct Episode: Codable, Sendable, Equatable {
        public let request: String
        public let at: Date
        public let app: String
        public let window: String
        public let steps: [Step]
        public let plan: [TaskResume.Step]
        public let notes: [String]
        public let files: [String]
        public let workedOut: [String]
        public let answer: String?
        public let ending: Ending

        public init(request: String, at: Date = Date(), app: String, window: String, steps: [Step],
                    plan: [TaskResume.Step] = [], notes: [String] = [], files: [String] = [], workedOut: [String] = [],
                    answer: String? = nil, ending: Ending) {
            self.request = request
            self.at = at
            self.app = app
            self.window = window
            self.steps = steps
            self.plan = plan
            self.notes = notes
            self.files = files
            self.workedOut = workedOut
            self.answer = answer
            self.ending = ending
        }

        public var openSteps: [String] { plan.filter { !$0.done }.map(\.text) }
    }

    /// How long after the last command the thread is still the same session.
    public static let keptFor: TimeInterval = 40 * 60
    /// The most episodes handed on.
    public static let most = 6

    private static let lock = NSLock()
    nonisolated(unsafe) private static var episodes: [Episode] = []
    nonisolated(unsafe) private static var loaded = false

    nonisolated(unsafe) public static var file: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Murmur/session.json")
    }()

    // MARK: Keeping

    public static func record(_ episode: Episode) {
        lock.lock(); defer { lock.unlock() }
        load()
        episodes.append(episode)
        episodes = Array(live(episodes, now: episode.at).suffix(most * 2))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(episodes) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: [.atomic])
    }

    /// The session's episodes, oldest first: the commands since the last gap of more than `keptFor`.
    public static func recent(now: Date = Date()) -> [Episode] {
        lock.lock(); defer { lock.unlock() }
        load()
        return Array(live(episodes, now: now).suffix(most))
    }

    /// "Start over", "new task", "forget that": the thread ends here.
    public static func clear() {
        lock.lock(); defer { lock.unlock() }
        episodes = []
        loaded = true
        try? FileManager.default.removeItem(at: file)
    }

    /// Forget what was read, so the next look reads the file again (tests).
    static func reload() {
        lock.lock(); defer { lock.unlock() }
        loaded = false
        episodes = []
    }

    /// Call with the lock held.
    private static func load() {
        guard !loaded else { return }
        loaded = true
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        episodes = (try? Data(contentsOf: file)).flatMap { try? decoder.decode([Episode].self, from: $0) } ?? []
    }

    /// The run of episodes that reaches `now` with no gap longer than `keptFor` between one and the next.
    static func live(_ all: [Episode], now: Date) -> [Episode] {
        var kept: [Episode] = []
        var edge = now
        for episode in all.sorted(by: { $0.at < $1.at }).reversed() {
            guard edge.timeIntervalSince(episode.at) < keptFor, episode.at <= now.addingTimeInterval(1) else { break }
            kept.append(episode)
            edge = episode.at
        }
        return kept.reversed()
    }

    // MARK: Making an episode

    /// Tools that only look: left out of an episode unless they failed.
    static let looking: Set<String> = [
        "read_screen", "look", "browser_read", "read_whole_page", "read_everything", "read_document", "wait",
        "browser_tabs", "plan", "note", "more_tools", "use_skill", "read_skill_file", "recall", "ask_memory",
        "list_running_apps", "find_apps", "app_dictionary", "read_clipboard", "hover", "scroll", "browser_scroll",
        "scroll_at", "reply", "done",
    ]

    /// One action as a step: what it was called with (the arguments that say what, briefly) and what came back.
    public static func step(tool: String, args: [String: String], result: String) -> Step? {
        let failed = TaskHealth.isFailure(result) || result.contains("Nothing changed")
            || result.contains("Nothing was attached") || result.hasPrefix("Unknown tool")
        if looking.contains(tool), !failed { return nil }
        let order = ["path", "url", "name", "app", "target", "text", "field", "button", "tab", "keys", "command", "site",
                     "query", "of", "id", "to", "purpose"]
        let named = args.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let keys = order.filter { named[$0] != nil } + named.keys.filter { !order.contains($0) }.sorted()
        let what = keys.prefix(3).map { key in
            "\(key): \(oneLine(named[key] ?? "", limit: key == "text" || key == "command" ? 90 : 120))"
        }.joined(separator: ", ")
        return Step(tool: tool, what: what, result: oneLine(result, limit: failed ? 220 : 150), failed: failed)
    }

    /// The files a run made or named as saved, from its results ("saved to /Users/…/shot.png", "wrote ~/x.txt").
    public static func files(in results: [String]) -> [String] {
        let pattern = #"(?:(?:~|/Users|/tmp|/private|/var|/Volumes)/[^\n"“”<>|]*?\.[A-Za-z0-9]{2,5})(?=[\s"”),;:]|\.(?:\s|$)|$)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var found: [String] = []
        for result in results {
            // Only results that speak of making something: a path merely read or listed isn't this run's file.
            guard result.range(of: #"(?i)\b(saved|wrote|written|created|exported|downloaded|copied) "#,
                               options: .regularExpression) != nil else { continue }
            for match in regex.matches(in: result, range: NSRange(result.startIndex..., in: result)) {
                guard let range = Range(match.range, in: result) else { continue }
                let path = result[range].trimmingCharacters(in: .whitespaces)
                if !found.contains(path) { found.append(path) }
            }
        }
        return Array(found.suffix(6))
    }

    /// How a run ended, from what's known at its end. A reply that says it couldn't, with nothing asked, is an
    /// unfinished job even without a task list.
    public static func ending(stoppedByUser: Bool, ranOut: Bool, answer: String?, plan: [TaskResume.Step],
                              lastActionFailed: Bool) -> Ending {
        if stoppedByUser { return .stopped }
        if ranOut { return .ranOut }
        let said = answer ?? ""
        let admits = said.range(of: #"(?i)\b(couldn[’']?t|could not|can[’']?t|cannot|haven[’']?t|wasn[’']?t able|unable to|not (yet )?(done|finished|attached|posted|sent|ready|able)|isn[’']?t (ready|attached|done|finished)|blocked|didn[’']?t (work|take|attach|open)|still (to do|left|open))\b"#,
                                options: .regularExpression) != nil
        if plan.contains(where: { !$0.done }) || admits { return .unfinished }
        if said.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?") { return .asked }
        if lastActionFailed, said.isEmpty { return .unfinished }
        return .finished
    }

    static func oneLine(_ text: String, limit: Int) -> String {
        let flat = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ⏎ ")
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }

    // MARK: For the model

    /// The thread, for the next command's context. The latest episode in full (its steps, list, files); earlier ones
    /// shorter, the further back the shorter; all of it within `limit` characters (a small local model gets less).
    public static func context(_ episodes: [Episode], now: Date = Date(), limit: Int = 7000) -> String? {
        guard !episodes.isEmpty else { return nil }
        let head = "This session so far: the user's earlier commands to you, oldest first, and what you did (newest "
            + "last). The new request may carry one of them on, correct it or add to it (\"it's not there yet\", "
            + "\"also…\", \"now attach it\", the same thing said again in other words): then it is the SAME job, not a "
            + "new one. Don't start it over. What's marked done is done: check on screen that it's still there, and "
            + "don't redo it. Use the files and drafts already made, by their paths. Never repeat a step the way it "
            + "FAILED below: take another route. Then do what's left. If the new request is about something else, "
            + "leave this aside."
        var blocks: [String] = []
        let last = episodes.count - 1
        for (index, episode) in episodes.enumerated() {
            let back = last - index                       // 0 for the newest
            blocks.append(describe(episode, now: now, steps: back == 0 ? 16 : back == 1 ? 8 : back == 2 ? 4 : 0,
                                   detail: back <= 1))
        }
        // Over the limit: the oldest episodes go first, then the newest one's detail is all that's kept.
        while blocks.count > 1, head.count + blocks.reduce(0, { $0 + $1.count + 1 }) > limit { blocks.removeFirst() }
        var text = ([head] + blocks).joined(separator: "\n")
        if text.count > limit { text = String(text.prefix(limit)) + "…" }
        // The unfinished list is said last, where it's read most closely.
        // (The latest job that had a list: a quick question asked since doesn't close it.)
        if let job = episodes.last(where: { !$0.plan.isEmpty }), job.ending != .finished, !job.openSteps.isEmpty {
            text += "\nIf the new request carries the unfinished job on: call plan first with its task list brought up "
                + "to date (keep what's ticked), then go on from the first open step: “\(job.openSteps[0].prefix(120))”."
        }
        return text
    }

    static func describe(_ episode: Episode, now: Date, steps limit: Int, detail: Bool) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(episode.at) / 60))
        let place = [episode.app, episode.window].filter { !$0.isEmpty }.joined(separator: " · ")
        var lines = ["• \(minutes == 0 ? "Just now" : "\(minutes) min ago")"
            + (place.isEmpty ? "" : ", in \(place.prefix(90))") + ": \"\(oneLine(episode.request, limit: 320))\""]
        if limit > 0, !episode.steps.isEmpty {
            // Every failure, the steps that made something, and the latest ones; in their order.
            var keep = Set<Int>()
            for (index, step) in episode.steps.enumerated() where step.failed { keep.insert(index) }
            for index in episode.steps.indices.suffix(max(2, limit / 2)) { keep.insert(index) }
            for index in episode.steps.indices.prefix(max(1, limit / 4)) { keep.insert(index) }
            var chosen = keep.sorted()
            if chosen.count > limit {
                // Too many: the failures, then the latest.
                let failures = chosen.filter { episode.steps[$0].failed }.suffix(limit / 2)
                let latest = chosen.filter { !episode.steps[$0].failed }.suffix(limit - failures.count)
                chosen = (failures + latest).sorted()
            }
            var previous = -1
            for index in chosen {
                if index > previous + 1 { lines.append("    …") }
                let step = episode.steps[index]
                lines.append("    \(step.failed ? "FAILED " : "")\(step.tool)(\(step.what)) → \(step.result)")
                previous = index
            }
        }
        if detail, !episode.plan.isEmpty {
            lines.append("  Task list when it ended: "
                + episode.plan.map { "[\($0.done ? "x" : " ")] \($0.text)" }.joined(separator: " · "))
        } else if !episode.openSteps.isEmpty {
            lines.append("  Left open: " + episode.openSteps.prefix(4).joined(separator: " · "))
        }
        if !episode.files.isEmpty { lines.append("  Files it made: " + episode.files.joined(separator: ", ")) }
        if detail {
            for note in episode.notes.suffix(3) { lines.append("  Noted: \(oneLine(note, limit: 300))") }
            for item in episode.workedOut.suffix(2) { lines.append("  Worked out: \(oneLine(item, limit: 700))") }
        }
        let ended: String
        switch episode.ending {
        case .finished: ended = "It was done"
        case .unfinished: ended = "It ended NOT finished"
        case .ranOut: ended = "It ran out of steps, NOT finished"
        case .stopped: ended = "The user stopped it, NOT finished"
        case .asked: ended = "It ended on a question to the user"
        }
        if let answer = episode.answer, !answer.isEmpty {
            lines.append("  \(ended); it told the user: \"\(oneLine(answer, limit: detail ? 500 : 200))\"")
        } else {
            lines.append("  \(ended).")
        }
        return lines.joined(separator: "\n")
    }
}
