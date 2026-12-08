import Foundation

/// A meeting's notes as data (Phase 3): a title and summary, the topics it went through with their points, the
/// decisions, the to-dos with their owners, and the names and terms used. Every item carries its evidence, the ids of
/// the lines that said it, so the notes can show where each item came from, jump there and play it, and mark items
/// that rest on little. Owners are kept as voices ("voice:3", "you"), not names, so renaming a speaker shows everywhere.
///
/// The meeting's AI is asked for JSON (`livePrompt`, `finalPrompt`) and its reply merged in code (`merge`): topics
/// already settled are kept as they were and only the last two can change, at most one new topic a round and none within
/// two minutes of the last one's start, evidence that points at no line is dropped and so is an item left with none. A
/// reply that isn't JSON changes nothing (the caller falls back to Markdown notes for that round). Your edits are kept
/// apart and win over every later pass.
public struct MeetingNotes: Codable, Equatable, Sendable {
    public struct Point: Codable, Equatable, Sendable {
        public var text: String
        public var evidence: [Int]

        public init(text: String, evidence: [Int]) {
            self.text = text
            self.evidence = evidence
        }
    }

    public struct Branch: Codable, Equatable, Sendable {
        public var label: String
        public var detail: String
        public var evidence: [Int]
    }

    /// A cause-and-effect breakdown of a topic that was about why something happens.
    public struct Fishbone: Codable, Equatable, Sendable {
        public var question: String
        public var branches: [Branch]
    }

    public struct Topic: Codable, Equatable, Sendable {
        public var title: String
        /// Seconds into the meeting where it began (its first evidence line).
        public var start: Double
        public var summary: String
        public var points: [Point]
        public var evidence: [Int]
        public var fishbone: Fishbone?

        public init(title: String, start: Double, summary: String, points: [Point], evidence: [Int], fishbone: Fishbone? = nil) {
            self.title = title
            self.start = start
            self.summary = summary
            self.points = points
            self.evidence = evidence
            self.fishbone = fishbone
        }

        /// Every line the topic rests on.
        public var allEvidence: [Int] {
            Array(Set(evidence + points.flatMap(\.evidence) + (fishbone?.branches.flatMap(\.evidence) ?? []))).sorted()
        }
    }

    public struct Decision: Codable, Equatable, Sendable {
        public var text: String
        public var evidence: [Int]

        public init(text: String, evidence: [Int]) {
            self.text = text
            self.evidence = evidence
        }
    }

    public struct Todo: Codable, Equatable, Sendable {
        public var text: String
        /// "you", "voice:3", or a name nobody on the call carries; nil: no owner said.
        public var owner: String?
        /// When it's due, as said ("Friday").
        public var due: String?
        public var done: Bool
        public var evidence: [Int]

        public init(text: String, owner: String? = nil, due: String? = nil, done: Bool = false, evidence: [Int]) {
            self.text = text
            self.owner = owner
            self.due = due
            self.done = done
            self.evidence = evidence
        }
    }

    public struct Term: Codable, Equatable, Sendable {
        public var name: String
        public var note: String

        public init(name: String, note: String) {
            self.name = name
            self.note = note
        }
    }

    /// Something you changed by hand: which kind of item ("summary", "decision", "todo", "point", "topic"), its text as
    /// the AI had it and its evidence (to find it again after a later pass rewords it), and what you made it (empty: you
    /// deleted it). `done`: a to-do you ticked or unticked.
    public struct Edit: Codable, Equatable, Sendable {
        public var kind: String
        public var original: String
        public var evidence: [Int]
        public var text: String
        public var done: Bool?

        public init(kind: String, original: String, evidence: [Int], text: String, done: Bool? = nil) {
            self.kind = kind
            self.original = original
            self.evidence = evidence
            self.text = text
            self.done = done
        }
    }

    public var title: String
    public var summary: String
    public var topics: [Topic]
    public var decisions: [Decision]
    public var todos: [Todo]
    public var terms: [Term]
    public var edits: [Edit]

    public init(title: String = "", summary: String = "", topics: [Topic] = [], decisions: [Decision] = [],
                todos: [Todo] = [], terms: [Term] = [], edits: [Edit] = []) {
        self.title = title
        self.summary = summary
        self.topics = topics
        self.decisions = decisions
        self.todos = todos
        self.terms = terms
        self.edits = edits
    }

    public var isEmpty: Bool {
        summary.isEmpty && topics.isEmpty && decisions.isEmpty && todos.isEmpty
    }

    // MARK: Limits

    /// Topics left open to change in a live update (the rest are settled, sent by title only).
    public static let openTopics = 2
    /// No new topic within this long of the last one's start.
    public static let topicGap: Double = 120
    /// More topics than this: the two shortest neighbours are joined.
    public static let mostTopics = 12
    /// The final pass: at most one topic per this many seconds, and at most this many.
    public static let finalTopicSpan: Double = 180
    public static let finalMostTopics = 8
    public static let mostDecisions = 10
    public static let mostTodos = 20
    public static let mostTerms = 10
    public static let mostPoints = 4
    /// Meetings longer than this are noted in parts of at most `partLength` for the final pass.
    public static let splitAbove: Double = 100 * 60
    public static let partLength: Double = 60 * 60
    /// …and so is one whose transcript is longer than this (characters), in parts of at most this.
    public static let partCharacters = 30_000

    /// A meeting's lines in the parts its final notes are written in: one part, unless it's longer than `splitAbove`
    /// seconds or `characters`; then the fewest parts of about equal talk that each span at most `partLength` seconds
    /// and `characters`. `seconds`: each line's start; `sizes`: each line's length in the prompt.
    public static func parts(seconds: [Double], sizes: [Int], splitAbove: Double, partLength: Double,
                             characters: Int) -> [Range<Int>] {
        let count = min(seconds.count, sizes.count)
        guard count > 0 else { return [] }
        let span = seconds[count - 1] - seconds[0]
        let total = sizes.prefix(count).reduce(0, +)
        guard span > splitAbove || total > characters else { return [0..<count] }
        func split(_ n: Int) -> [Range<Int>] {
            var out: [Range<Int>] = []
            var from = 0, running = 0
            for index in 0..<count {
                running += sizes[index]
                // Cut where the talk so far reaches the next n-th of the whole.
                if out.count < n - 1, Double(running) >= Double(total) * Double(out.count + 1) / Double(n), index + 1 < count {
                    out.append(from..<(index + 1))
                    from = index + 1
                }
            }
            out.append(from..<count)
            return out
        }
        func fits(_ part: Range<Int>) -> Bool {
            let length = (part.upperBound < count ? seconds[part.upperBound] : seconds[count - 1]) - seconds[part.lowerBound]
            return part.count == 1 || (length <= partLength && sizes[part].reduce(0, +) <= characters)
        }
        var n = max(2, Int((span / partLength).rounded(.up)), Int((Double(total) / Double(characters)).rounded(.up)))
        while n < count, !split(n).allSatisfy(fits) { n += 1 }
        return split(min(n, count))
    }

    // MARK: The prompt

    /// A line as the AI reads it: "[L41 12:03 Priya] text", with its translation after it in brackets when it has
    /// one. L is the line's id, which its evidence names.
    public static func promptLine(_ line: MeetingLine, start: Date, label: String) -> String {
        let seconds = Int(max(0, line.at.timeIntervalSince(start)))
        let said = line.translation.map { "\(line.text) [\($0)]" } ?? line.text
        return "[L\(line.id) \(String(format: "%02d:%02d", seconds / 60, seconds % 60)) \(label)] \(said)"
    }

    /// The current notes for the AI: settled topics by title and summary only, the open ones whole, with the rest.
    public func promptJSON(_ owners: (String) -> String) -> String {
        let settled = topics.count > Self.openTopics ? Array(topics.dropLast(Self.openTopics)) : []
        let open = topics.suffix(Self.openTopics)
        var object: [String: Any] = ["title": title, "summary": summary]
        if !settled.isEmpty {
            object["settled_topics"] = settled.map { ["title": $0.title, "summary": $0.summary] }
        }
        object["topics"] = open.map(Self.topicObject)
        object["decisions"] = decisions.map { ["text": $0.text, "evidence": $0.evidence.map { "L\($0)" }] }
        object["todos"] = todos.map { todo -> [String: Any] in
            var item: [String: Any] = ["text": todo.text, "evidence": todo.evidence.map { "L\($0)" }]
            item["owner"] = todo.owner.map(owners) ?? NSNull()
            if let due = todo.due { item["due"] = due }
            return item
        }
        object["terms"] = terms.map { ["name": $0.name, "note": $0.note] }
        return Self.compact(object)
    }

    static func topicObject(_ topic: Topic) -> [String: Any] {
        var item: [String: Any] = ["title": topic.title, "summary": topic.summary,
                                   "start": topic.evidence.first.map { "L\($0)" } ?? NSNull(),
                                   "points": topic.points.map { ["text": $0.text, "evidence": $0.evidence.map { "L\($0)" }] },
                                   "evidence": topic.evidence.map { "L\($0)" }]
        if let fishbone = topic.fishbone {
            item["fishbone"] = ["question": fishbone.question,
                                "branches": fishbone.branches.map { ["label": $0.label, "detail": $0.detail,
                                                                     "evidence": $0.evidence.map { "L\($0)" }] }]
        }
        return item
    }

    static func compact(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    /// What the notes AI is told, whichever AI it is: what to write and the exact JSON to reply with.
    public static let system = """
        You keep the notes of the user's meeting, as an excellent note-taker would. The transcript is speech-to-text: \
        "You" is the user; the other people are "Them", "Speaker 1", "Speaker 2" or their names. Fix obvious mishearings \
        from context and ignore fragments that make no sense. Each line starts [L<id> <time> <speaker>]: every item you \
        write must list in "evidence" the ids of the lines that said it ("L41"), and nothing that no line says may go in.

        Reply with only this JSON (no Markdown, no comment):
        {"title": "what the meeting was about, at most 6 words, like a calendar entry",
         "summary": "2 to 3 sentences: what happened and where it landed",
         "topics": [{"title": "a few words", "start": "L<first line of the topic>", "summary": "one sentence, 25 words or fewer",
                     "points": [{"text": "a specific point: a number, a name, a reason", "evidence": ["L12"]}],
                     "evidence": ["L12", "L13"],
                     "fishbone": null}],
         "decisions": [{"text": "what was decided", "evidence": ["L30"]}],
         "todos": [{"text": "what is to be done", "owner": "the speaker label who will do it, \\"You\\", or null",
                    "due": "when, as said, or null", "evidence": ["L31"]}],
         "terms": [{"name": "a person, product, project or acronym used", "note": "what it is, in a few words"}]}

        Rules: up to 4 points per topic, each short and specific. A decision is something agreed, not something \
        discussed. A to-do needs someone to do it; use the speaker labels exactly as written. "fishbone" only for a \
        topic about why something happens: {"question": "…", "branches": [{"label": "…", "detail": "…", \
        "evidence": ["L…"]}]} with 3 to 5 branches. Don't invent a name, role or gender for a numbered speaker. \
        Write in English unless told another language.
        """

    /// A live update: the lines since the last one (with two before, for context), and the notes so far.
    public static func livePrompt(context: String, speakers: String, notes: MeetingNotes, earlier: [String],
                                  fresh: [String], owners: (String) -> String) -> String {
        var prompt = context.isEmpty ? "" : "\(context)\n\n"
        prompt += speakers
        prompt += notes.isEmpty ? "No notes yet.\n\n" : "The notes so far:\n\(notes.promptJSON(owners))\n\n"
        if !earlier.isEmpty {
            prompt += "Just before, for context (already in the notes):\n\(earlier.joined(separator: "\n"))\n\n"
        }
        prompt += "New since the notes were last updated:\n\(fresh.joined(separator: "\n"))\n\n"
        prompt += "Update the notes with what's new and reply with the whole notes as JSON. Settled topics are done: "
            + "don't return them. Change only the open topics and add a new topic only if the conversation clearly "
            + "moved on (at most one); with no notes yet, start with exactly one topic. Keep everything still true."
        return prompt
    }

    /// The final pass over the whole meeting (or one part of a long one).
    public static func finalPrompt(context: String, speakers: String, lines: [String], minutes: Double,
                                   part: (index: Int, count: Int)? = nil) -> String {
        var prompt = context.isEmpty ? "" : "\(context)\n\n"
        prompt += speakers
        let most = min(finalMostTopics, max(1, Int(minutes * 60 / finalTopicSpan)))
        if let part {
            prompt += "Part \(part.index) of \(part.count) of a long meeting (newest last):\n"
        } else {
            prompt += "The whole meeting (newest last):\n"
        }
        prompt += lines.joined(separator: "\n") + "\n\n"
        prompt += "The meeting has ended. Write its final notes as JSON, from \(part == nil ? "the whole meeting" : "this part"): "
            + "at most \(most) topic\(most == 1 ? "" : "s"), in the order they came up."
        return prompt
    }

    /// Joining a long meeting's parts: the AI names and summarises the whole from the parts' titles and summaries.
    public static func mergePrompt(_ parts: [MeetingNotes]) -> String {
        var prompt = "The parts of one long meeting, in order:\n"
        for (index, part) in parts.enumerated() {
            prompt += "Part \(index + 1): \(part.title). \(part.summary) Topics: "
                + part.topics.map(\.title).joined(separator: "; ") + "\n"
        }
        return prompt + "\nReply with only this JSON for the whole meeting: {\"title\": \"at most 6 words\", "
            + "\"summary\": \"2 to 3 sentences\"}"
    }

    // MARK: Reading the reply

    /// The AI's JSON reply as notes (lenient: "L41", 41 and "41" are all line 41), or nil when it isn't JSON notes.
    /// `owner`: a speaker label as the AI wrote it ("Priya", "You") to how it's kept ("voice:2", "you").
    /// `time`: a line's seconds into the meeting.
    public static func parse(_ reply: String, owner: (String) -> String?, time: (Int) -> Double?) -> MeetingNotes? {
        guard let object = jsonObject(reply) else { return nil }
        guard object["summary"] != nil || object["topics"] != nil || object["decisions"] != nil else { return nil }
        var notes = MeetingNotes()
        notes.title = string(object["title"])
        notes.summary = string(object["summary"])
        for item in array(object["topics"]) {
            let points = array(item["points"]).compactMap { point -> Point? in
                let text = point is String ? (point as! String) : string((point as? [String: Any])?["text"])
                guard !text.isEmpty else { return nil }
                return Point(text: text, evidence: ids((point as? [String: Any])?["evidence"]))
            }
            var evidence = ids(item["evidence"])
            if evidence.isEmpty { evidence = Array(Set(points.flatMap(\.evidence))).sorted() }
            let named = ids(item["start"]).first
            if let named, !evidence.contains(named) { evidence.insert(named, at: 0) }
            let first = named ?? evidence.min()
            var fishbone: Fishbone?
            if let bone = item["fishbone"] as? [String: Any] {
                let branches = array(bone["branches"]).compactMap { branch -> Branch? in
                    let label = string(branch["label"])
                    guard !label.isEmpty else { return nil }
                    return Branch(label: label, detail: string(branch["detail"]), evidence: ids(branch["evidence"]))
                }
                if !branches.isEmpty { fishbone = Fishbone(question: string(bone["question"]), branches: branches) }
            }
            let title = string(item["title"])
            guard !title.isEmpty else { continue }
            notes.topics.append(Topic(title: title, start: first.flatMap(time) ?? 0, summary: string(item["summary"]),
                                      points: points, evidence: evidence, fishbone: fishbone))
        }
        notes.decisions = array(object["decisions"]).compactMap { item in
            let text = string(item["text"])
            return text.isEmpty ? nil : Decision(text: text, evidence: ids(item["evidence"]))
        }
        notes.todos = array(object["todos"]).compactMap { item in
            let text = string(item["text"])
            guard !text.isEmpty else { return nil }
            let said = string(item["owner"])
            let due = string(item["due"])
            return Todo(text: text, owner: said.isEmpty || said.lowercased() == "null" ? nil : (owner(said) ?? said),
                        due: due.isEmpty || due.lowercased() == "null" ? nil : due, evidence: ids(item["evidence"]))
        }
        notes.terms = array(object["terms"]).compactMap { item in
            let name = string(item["name"])
            return name.isEmpty ? nil : Term(name: name, note: string(item["note"]))
        }
        return notes
    }

    /// The first { to the last } of a reply, as a JSON object.
    static func jsonObject(_ reply: String) -> [String: Any]? {
        guard let from = reply.firstIndex(of: "{"), let to = reply.lastIndex(of: "}"), from < to else { return nil }
        guard let data = String(reply[from...to]).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object
    }

    static func string(_ value: Any?) -> String {
        guard let text = value as? String else { return "" }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A list of objects (or of strings, kept as they are), whatever the reply held.
    static func array(_ value: Any?) -> [[String: Any]] {
        (value as? [Any] ?? []).compactMap { $0 as? [String: Any] ?? ($0 is String ? ["text": $0] : nil) }
    }

    /// Line ids from "L41", "L41-L43", 41, "41", or a list of those.
    static func ids(_ value: Any?) -> [Int] {
        var out: [Int] = []
        func add(_ item: Any) {
            if let number = item as? Int { out.append(number); return }
            if let number = item as? Double { out.append(Int(number)); return }
            guard let text = item as? String else { return }
            let numbers = text.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            // "L41-L43": the lines between too.
            if numbers.count == 2, text.contains("-"), numbers[1] > numbers[0], numbers[1] - numbers[0] <= 20 {
                out += Array(numbers[0]...numbers[1])
            } else {
                out += numbers
            }
        }
        if let list = value as? [Any] { list.forEach(add) } else if let value { add(value) }
        var seen = Set<Int>()
        return out.filter { seen.insert($0).inserted }
    }

    // MARK: Merging

    /// The notes after a live update: `reply` (what the AI returned) merged into `self` (the notes so far). `valid`: the
    /// ids of lines that exist; `time`: a line's seconds into the meeting.
    ///
    /// Settled topics stay exactly as they were (the reply's copies of them go). A reply topic that is an open topic
    /// (same title, or resting on the same lines) replaces it; an open topic the reply left out stays as it was. At most
    /// one new topic is added, and only two minutes or more after the topic before it began: any other is folded into
    /// the topic before it. Decisions and to-dos the reply left out stay too (nothing vanishes mid-meeting; the final
    /// pass writes them again from the whole meeting).
    public func merged(with reply: MeetingNotes, valid: Set<Int>, time: (Int) -> Double?) -> MeetingNotes {
        var out = reply
        let settled = topics.count > Self.openTopics ? Array(topics.dropLast(Self.openTopics)) : []
        let open = Array(topics.suffix(Self.openTopics))
        let settledKeys = Set(settled.map { Self.key($0.title) })
        let settledLines = Set(settled.flatMap(\.allEvidence))
        let candidates = reply.topics.filter { topic in
            let lines = Set(topic.allEvidence)
            return !settledKeys.contains(Self.key(topic.title)) && (lines.isEmpty || !lines.isSubset(of: settledLines))
        }.sorted { $0.start < $1.start }
        var updated: [Int: Topic] = [:]
        var fresh: [Topic] = []
        var added = 0
        for topic in candidates {
            if let at = open.indices.first(where: { updated[$0] == nil && Self.same(open[$0], topic) }) {
                updated[at] = topic
                continue
            }
            let before = (Array(updated.values) + fresh + open + settled).filter { $0.start <= topic.start }
                .max { $0.start < $1.start }
            let first = topics.isEmpty && fresh.isEmpty
            let soon = before.map { topic.start - $0.start < Self.topicGap } ?? false
            if first || (added == 0 && !soon) {
                if !first { added += 1 }
                fresh.append(topic)
                continue
            }
            // Folded into the topic before it (or the last topic, when none began before it).
            if let last = fresh.indices.last {
                fresh[last] = Self.join(fresh[last], topic)
            } else if let at = open.indices.last {
                updated[at] = Self.join(updated[at] ?? open[at], topic)
            }
        }
        let openNow = open.indices.map { updated[$0] ?? open[$0] }
        out.topics = (settled + openNow + fresh).sorted { $0.start < $1.start }
        out.decisions = Self.keepingLeftOut(decisions, reply.decisions, text: \.text, evidence: \.evidence)
        out.todos = Self.keepingLeftOut(todos, reply.todos, text: \.text, evidence: \.evidence)
        out.terms = reply.terms + terms.filter { old in !reply.terms.contains { Self.key($0.name) == Self.key(old.name) } }
        if out.title.isEmpty { out.title = title }
        if out.summary.isEmpty { out.summary = summary }
        out.edits = edits
        return out.cleaned(valid: valid, time: time, mostTopics: Self.mostTopics)
    }

    /// The final pass's notes: `reply` from the whole meeting, cleaned, at most one topic per three minutes (and 8),
    /// with your edits put back.
    public func finished(with reply: MeetingNotes, valid: Set<Int>, time: (Int) -> Double?, minutes: Double) -> MeetingNotes {
        var out = reply
        out.edits = edits
        if out.title.isEmpty { out.title = title }
        return out.cleaned(valid: valid, time: time, mostTopics: Self.finalTopicLimit(minutes: minutes))
    }

    public static func finalTopicLimit(minutes: Double) -> Int {
        min(finalMostTopics, max(1, Int(minutes * 60 / finalTopicSpan)))
    }

    /// A long meeting's parts as one: their topics, decisions, to-dos and terms in order, under the title and summary
    /// written for the whole.
    public static func joined(_ parts: [MeetingNotes], title: String, summary: String) -> MeetingNotes {
        MeetingNotes(title: title.isEmpty ? (parts.first?.title ?? "") : title,
                     summary: summary.isEmpty ? parts.map(\.summary).joined(separator: " ") : summary,
                     topics: parts.flatMap(\.topics), decisions: parts.flatMap(\.decisions), todos: parts.flatMap(\.todos),
                     terms: parts.flatMap(\.terms))
    }

    /// Whether a reply's topic is an open topic again: the same title, or mostly the same lines.
    static func same(_ old: Topic, _ new: Topic) -> Bool {
        if key(old.title) == key(new.title) { return true }
        let a = Set(old.allEvidence), b = Set(new.allEvidence)
        guard !a.isEmpty, !b.isEmpty else { return false }
        return Double(a.intersection(b).count) >= Double(min(a.count, b.count)) / 2
    }

    /// The reply's items, then the earlier ones it left out (neither the same words nor any of the same lines).
    static func keepingLeftOut<T>(_ before: [T], _ reply: [T], text: (T) -> String, evidence: (T) -> [Int]) -> [T] {
        reply + before.filter { old in
            !reply.contains { new in
                key(text(new)) == key(text(old)) || !Set(evidence(new)).isDisjoint(with: evidence(old))
            }
        }
    }

    /// Without evidence that points at no line, items left with none, and over-long lists; topics past `mostTopics`
    /// joined (the two shortest neighbours), and your edits put back.
    public func cleaned(valid: Set<Int>, time: (Int) -> Double?, mostTopics: Int) -> MeetingNotes {
        var out = self
        func keep(_ ids: [Int]) -> [Int] { ids.filter(valid.contains) }
        out.topics = out.topics.compactMap { topic in
            var topic = topic
            topic.evidence = keep(topic.evidence)
            topic.points = Array(topic.points.map { Point(text: $0.text, evidence: keep($0.evidence)) }
                .filter { !$0.evidence.isEmpty }.prefix(Self.mostPoints))
            if var bone = topic.fishbone {
                bone.branches = bone.branches.map { Branch(label: $0.label, detail: $0.detail, evidence: keep($0.evidence)) }
                    .filter { !$0.evidence.isEmpty }
                topic.fishbone = bone.branches.count >= 2 ? bone : nil
            }
            if topic.evidence.isEmpty { topic.evidence = Array(Set(topic.points.flatMap(\.evidence))).sorted() }
            guard !topic.evidence.isEmpty else { return nil }
            // It begins at one of its lines: when the line it named is gone (or it named none), at its first.
            let times = topic.evidence.compactMap(time)
            if !times.contains(where: { abs($0 - topic.start) < 0.05 }), let first = times.min() { topic.start = first }
            return topic
        }.sorted { $0.start < $1.start }
        while out.topics.count > mostTopics, out.topics.count >= 2 {
            // The two neighbours with the fewest lines between them.
            let sizes: [Int] = out.topics.map { $0.allEvidence.count }
            let pairs: [Int] = (0..<(out.topics.count - 1)).map { sizes[$0] + sizes[$0 + 1] }
            let at: Int = pairs.indices.min { pairs[$0] < pairs[$1] } ?? 0
            out.topics[at] = Self.join(out.topics[at], out.topics[at + 1])
            out.topics.remove(at: at + 1)
        }
        out.decisions = Array(Self.unique(out.decisions.map { Decision(text: $0.text, evidence: keep($0.evidence)) }
            .filter { !$0.evidence.isEmpty }, by: { Self.key($0.text) }).prefix(Self.mostDecisions))
        out.todos = Array(Self.unique(out.todos.map { todo -> Todo in
            var todo = todo
            todo.evidence = keep(todo.evidence)
            return todo
        }.filter { !$0.evidence.isEmpty }, by: { Self.key($0.text) }).prefix(Self.mostTodos))
        out.terms = Array(Self.unique(out.terms.filter { !$0.name.isEmpty }, by: { Self.key($0.name) }).prefix(Self.mostTerms))
        return out.applyingEdits()
    }

    /// Two topics as one: the first's title, both summaries' points and evidence.
    static func join(_ a: Topic, _ b: Topic) -> Topic {
        var joined = a
        joined.points = Array((a.points + b.points).prefix(mostPoints))
        joined.evidence = Array(Set(a.evidence + b.evidence)).sorted()
        joined.start = min(a.start, b.start)
        if joined.fishbone == nil { joined.fishbone = b.fishbone }
        return joined
    }

    static func key(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber }
    }

    static func unique<T>(_ items: [T], by key: (T) -> String) -> [T] {
        var seen = Set<String>()
        return items.filter { seen.insert(key($0)).inserted }
    }

    // MARK: Your edits

    /// You changed an item by hand: kept, and put back after every later pass.
    public mutating func edit(_ kind: String, original: String, evidence: [Int], to text: String, done: Bool? = nil) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // An item edited twice keeps one edit: the AI's original and the newest text.
        if let at = edits.firstIndex(where: { $0.kind == kind && ($0.text == original || $0.original == original) }) {
            edits[at].text = text
            if let done { edits[at].done = done }
        } else {
            edits.append(Edit(kind: kind, original: original, evidence: evidence, text: text, done: done))
        }
        self = applyingEdits()
    }

    /// The notes with your edits in place of what the AI wrote: each found by its text, or by the lines it rests on
    /// once the AI has reworded it.
    public func applyingEdits() -> MeetingNotes {
        var out = self
        /// The item an edit is about: the one with its words (as the AI had them, or as you made them), else the first
        /// resting on the same lines.
        func find<T>(_ edit: Edit, in items: [T], text: (T) -> String, evidence: (T) -> [Int]) -> Int? {
            items.firstIndex { Self.key(text($0)) == Self.key(edit.original) || Self.key(text($0)) == Self.key(edit.text) }
                ?? (edit.evidence.isEmpty ? nil : items.firstIndex { !Set(edit.evidence).isDisjoint(with: evidence($0)) })
        }
        for edit in edits {
            switch edit.kind {
            case "summary":
                out.summary = edit.text
            case "title":
                out.title = edit.text
            case "decision":
                if let at = find(edit, in: out.decisions, text: \.text, evidence: \.evidence) {
                    if edit.text.isEmpty { out.decisions.remove(at: at) } else { out.decisions[at].text = edit.text }
                }
            case "todo":
                if let at = find(edit, in: out.todos, text: \.text, evidence: \.evidence) {
                    if edit.text.isEmpty {
                        out.todos.remove(at: at)
                    } else {
                        out.todos[at].text = edit.text
                        if let done = edit.done { out.todos[at].done = done }
                    }
                }
            case "point":
                for t in out.topics.indices {
                    if let at = find(edit, in: out.topics[t].points, text: \.text, evidence: \.evidence) {
                        if edit.text.isEmpty { out.topics[t].points.remove(at: at) } else { out.topics[t].points[at].text = edit.text }
                        break
                    }
                }
            case "topic":
                if let at = out.topics.firstIndex(where: { Self.key($0.title) == Self.key(edit.original) || Self.key($0.title) == Self.key(edit.text) }) {
                    if !edit.text.isEmpty { out.topics[at].title = edit.text }
                }
            default:
                break
            }
        }
        return out
    }

    // MARK: Showing them

    /// Whether an item rests on little: one short line.
    public static func thin(_ evidence: [Int], words: (Int) -> Int) -> Bool {
        evidence.count <= 1 && evidence.map(words).reduce(0, +) < 6
    }

    /// The notes as Markdown (the panel, the exports, and anything that reads the Markdown): title, summary, decisions,
    /// action items with owners, a section per topic with its points (and fishbone), then names and terms.
    /// `owner`: how a to-do's owner is shown ("voice:2" → "Priya").
    public func markdown(owner: (String) -> String) -> String {
        var out: [String] = []
        if !title.isEmpty { out.append("# \(title)") }
        if !summary.isEmpty { out.append(summary) }
        if !decisions.isEmpty {
            out.append("## Decisions\n" + decisions.map { "- \($0.text)" }.joined(separator: "\n"))
        }
        if !todos.isEmpty {
            out.append("## Action items\n" + todos.map { todo in
                let who = todo.owner.map(owner).map { "\($0): " } ?? ""
                let due = todo.due.map { " (by \($0))" } ?? ""
                return "- [\(todo.done ? "x" : " ")] \(who)\(todo.text)\(due)"
            }.joined(separator: "\n"))
        }
        for topic in topics {
            var section = "## \(topic.title)"
            if !topic.summary.isEmpty { section += "\n\(topic.summary)" }
            if !topic.points.isEmpty { section += "\n" + topic.points.map { "- \($0.text)" }.joined(separator: "\n") }
            if let bone = topic.fishbone {
                section += "\n- Why: \(bone.question)\n" + bone.branches.map { "  - \($0.label): \($0.detail)" }.joined(separator: "\n")
            }
            out.append(section)
        }
        if !terms.isEmpty {
            out.append("## Names and terms\n" + terms.map { "- **\($0.name)**: \($0.note)" }.joined(separator: "\n"))
        }
        return out.joined(separator: "\n\n")
    }

    /// The names and terms, for the answers' prompt ("Priya: head of sales; Acme: the customer").
    public var glossary: String {
        terms.map { $0.note.isEmpty ? $0.name : "\($0.name): \($0.note)" }.joined(separator: "; ")
    }

    /// Every speaker label in the free text replaced (`MeetingRecord.rename`): "Speaker 2" becomes "Priya".
    public func replacingWord(_ old: String, with new: String) -> MeetingNotes {
        var out = self
        let swap = { (text: String) in MeetingRecord.replacingWord(old, with: new, in: text) }
        out.title = swap(title)
        out.summary = swap(summary)
        out.topics = topics.map { topic in
            var topic = topic
            topic.title = swap(topic.title)
            topic.summary = swap(topic.summary)
            topic.points = topic.points.map { Point(text: swap($0.text), evidence: $0.evidence) }
            return topic
        }
        out.decisions = decisions.map { Decision(text: swap($0.text), evidence: $0.evidence) }
        out.todos = todos.map { todo in
            var todo = todo
            todo.text = swap(todo.text)
            return todo
        }
        return out
    }

    /// Keys of the items in `self` that aren't in `before` (marked "New" for a minute).
    public func newKeys(since before: MeetingNotes) -> Set<String> {
        func keys(_ notes: MeetingNotes) -> Set<String> {
            Set(notes.decisions.map { "d:" + Self.key($0.text) } + notes.todos.map { "t:" + Self.key($0.text) }
                + notes.topics.flatMap { topic in ["s:" + Self.key(topic.title)] + topic.points.map { "p:" + Self.key($0.text) } })
        }
        return keys(self).subtracting(keys(before))
    }

    public static func itemKey(_ kind: String, _ text: String) -> String { kind + ":" + key(text) }
}
