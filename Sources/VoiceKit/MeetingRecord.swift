import Foundation

/// A meeting as kept on this Mac: what each line was, when, from which side and voice, who the voices are, the notes,
/// and the meeting's sound (`call.m4a`, `you.m4a`), so it can be played back from any line, searched, have its
/// speakers renamed afterwards, be transcribed again and exported. The Windows app reads and writes the same folder.
///
/// `~/Library/Application Support/Murmur/Meetings/<id>/meeting.json`, the id being the start time
/// ("2026-11-24T14-30-05"), so folders sort by date. The Markdown in Documents › Murmur Meetings is an export of it.
public struct MeetingRecord: Codable, Equatable, Sendable, Identifiable {
    public struct Line: Codable, Equatable, Sendable, Identifiable {
        public var id: Int
        /// Seconds from the start of the meeting (the start of its sound files too).
        public var t: Double
        /// When it ended, in the same seconds. Missing in records from 1.9.2.
        public var end: Double?
        /// "you" or "them".
        public var side: String
        /// The voice on the call (MeetingVoices), when Murmur could tell.
        public var voice: Int?
        public var text: String
        /// The language it was said in ("hi"), and its translation into the meeting's language (Phase 4).
        public var lang: String?
        public var translation: String?
        /// Said through the interpreter (Phase 5): `translation` is what the call heard. Missing: no.
        public var interpreted: Bool?

        public init(id: Int, t: Double, end: Double? = nil, side: String, voice: Int? = nil, text: String,
                    lang: String? = nil, translation: String? = nil, interpreted: Bool? = nil) {
            self.id = id
            self.t = t
            self.end = end
            self.side = side
            self.voice = voice
            self.text = text
            self.lang = lang
            self.translation = translation
            self.interpreted = interpreted
        }

        public var isYou: Bool { side == "you" }

        /// What's shown of it: the words as said, their translation, or both.
        public func shown(_ show: MeetingExport.Show) -> String {
            guard let translation, !translation.isEmpty else { return text }
            switch show {
            case .original: return text
            case .translation: return translation
            case .both: return text + "\n↳ " + translation
            }
        }
    }

    public struct Voice: Codable, Equatable, Sendable {
        public var voice: Int
        /// Speaker number as shown; nil for a voice that never came on show.
        public var number: Int?
        public var name: String?
        /// Where the name came from: user, library, window, conversation.
        public var source: String?
        public var evidence: String?

        public init(voice: Int, number: Int? = nil, name: String? = nil, source: String? = nil, evidence: String? = nil) {
            self.voice = voice
            self.number = number
            self.name = name
            self.source = source
            self.evidence = evidence
        }
    }

    /// The meeting's sound files, by side, as names inside its folder.
    public struct Audio: Codable, Equatable, Sendable {
        public var call: String?
        public var you: String?

        public init(call: String? = nil, you: String? = nil) {
            self.call = call
            self.you = you
        }

        public var isEmpty: Bool { call == nil && you == nil }
    }

    /// A follow-up email drafted after the meeting.
    public struct Email: Codable, Equatable, Sendable {
        public var subject: String
        public var body: String

        public init(subject: String, body: String) {
            self.subject = subject
            self.body = body
        }
    }

    public var version = 2
    public var id: String
    public var started: Date
    public var ended: Date
    public var app: String?
    public var about: String?
    /// A title you gave it; otherwise it's the notes' heading (`title`).
    public var customTitle: String?
    public var lines: [Line]
    public var voices: [Voice]
    public var notesMarkdown: String
    /// The notes as data (title, summary, topics, decisions, to-dos, each with the lines it came from), when the AI
    /// wrote them that way; `notesMarkdown` is then their Markdown. nil: notes from before 1.10, or written as Markdown
    /// because the AI's JSON didn't come through.
    public var notes: MeetingNotes?
    /// Its sound, when kept.
    public var audio: Audio?
    /// The file it came from, for a recording you imported.
    public var imported: String?
    /// Its export in Documents › Murmur Meetings (a name in that folder), rewritten when the meeting changes, and when
    /// Murmur last wrote it: an export changed after that was edited by you, and is left alone.
    public var markdownFile: String?
    public var markdownWritten: Date?
    /// The follow-up email, when one was drafted.
    public var email: Email?
    /// Its copy in the folder you chose (an Obsidian vault), and when Murmur last wrote it: a copy changed after that
    /// was edited by you, and is left alone.
    public var vaultFile: String?
    public var vaultWritten: Date?

    public init(started: Date, ended: Date, app: String?, about: String?, lines: [MeetingLine],
                numbers: [Int: Int], names: [Int: VoiceName], notes: String) {
        id = Self.id(for: started)
        self.started = started
        self.ended = ended
        self.app = app
        self.about = about?.isEmpty == true ? nil : about
        self.lines = lines.map {
            Line(id: $0.id, t: Self.tenths($0.at.timeIntervalSince(started)),
                 end: $0.seconds > 0 ? Self.tenths($0.end.timeIntervalSince(started)) : nil,
                 side: $0.speaker == .you ? "you" : "them", voice: $0.voice, text: $0.text, lang: $0.lang,
                 translation: $0.translation, interpreted: $0.interpreted ? true : nil)
        }
        let heard = Set(lines.compactMap(\.voice)).union(names.keys)
        voices = heard.sorted().map { voice in
            let name = names[voice].flatMap { $0.name.isEmpty ? nil : $0 }
            return Voice(voice: voice, number: numbers[voice], name: name?.name, source: name?.source.rawValue,
                         evidence: name?.evidence)
        }
        notesMarkdown = notes
    }

    public init(id: String, started: Date, ended: Date, app: String? = nil, lines: [Line], voices: [Voice] = [],
                notes: String = "") {
        self.id = id
        self.started = started
        self.ended = ended
        self.app = app
        self.lines = lines
        self.voices = voices
        notesMarkdown = notes
    }

    static func tenths(_ seconds: Double) -> Double { (max(0, seconds) * 10).rounded() / 10 }

    // MARK: What it's called and who said what

    /// What it's called: your title, else the notes' heading, else the app's meeting.
    public var title: String {
        if let customTitle, !customTitle.isEmpty { return customTitle }
        if let notes, !notes.title.isEmpty { return notes.title }
        if let heading = notesMarkdown.components(separatedBy: .newlines).first(where: { $0.hasPrefix("# ") }) {
            let text = heading.dropFirst(2).trimmingCharacters(in: .whitespaces)
            if !text.isEmpty, text != "Meeting notes" { return text }
        }
        if let imported { return (imported as NSString).deletingPathExtension }
        return app.map { "\($0) meeting" } ?? "Meeting"
    }

    /// How long it ran: start to end, or to its last line's end when that's later (an import, a scripted run).
    public var duration: TimeInterval {
        max(0, ended.timeIntervalSince(started), lines.last.map { end(of: $0) } ?? 0)
    }

    /// Who said a line, as shown: "You", a name, "Speaker 2", or "Them".
    public func label(_ line: Line) -> String {
        if line.interpreted == true { return "You (interpreted)" }
        if line.isYou { return "You" }
        guard let id = line.voice, let voice = voices.first(where: { $0.voice == id }) else { return "Them" }
        return Self.label(voice)
    }

    static func label(_ voice: Voice) -> String {
        if let name = voice.name, !name.isEmpty { return name }
        return voice.number.map { "Speaker \($0)" } ?? "Them"
    }

    /// The people in it as shown, in the order they first spoke: "You" first if you said anything.
    public var participants: [String] {
        var seen: [String] = []
        for line in lines {
            let who = line.isYou ? "You" : label(line)
            if !seen.contains(who) { seen.append(who) }
        }
        if let you = seen.firstIndex(of: "You"), you > 0 { seen.insert(seen.remove(at: you), at: 0) }
        return seen
    }

    /// A to-do's owner as shown: "you" → "You", "voice:2" → that voice's label ("Priya", "Speaker 2"), a name as it is.
    public func ownerLabel(_ owner: String) -> String {
        if owner == "you" { return "You" }
        if owner.hasPrefix("voice:"), let id = Int(owner.dropFirst(6)) {
            return voices.first { $0.voice == id }.map(Self.label) ?? "Them"
        }
        return owner
    }

    /// The other way: a label the AI wrote ("Priya", "Speaker 2", "You") to how an owner is kept; nil for a name no
    /// voice carries.
    public func ownerKey(_ label: String) -> String? {
        let folded = Self.fold(label.trimmingCharacters(in: .whitespacesAndNewlines))
        if folded == "you" || folded == "me" { return "you" }
        return voices.first { Self.fold(Self.label($0)) == folded }.map { "voice:\($0.voice)" }
    }

    /// The notes' Markdown as it should read now (speaker names as they are now).
    public func renderedNotes() -> String {
        guard let notes, !notes.isEmpty else { return notesMarkdown }
        return notes.markdown(owner: ownerLabel)
    }

    /// The voices you can rename: every voice heard on the call, in the order it first spoke.
    public var speakers: [(voice: Int, label: String)] {
        var out: [(Int, String)] = []
        for line in lines where !line.isYou {
            guard let id = line.voice, !out.contains(where: { $0.0 == id }),
                  let voice = voices.first(where: { $0.voice == id }) else { continue }
            out.append((id, Self.label(voice)))
        }
        return out
    }

    /// When a line ends: as heard, else just before the next line on that side (at most 30 s on).
    public func end(of line: Line) -> Double {
        if let end = line.end, end > line.t { return end }
        let next = lines.first { $0.t > line.t && $0.side == line.side }?.t ?? (line.t + 30)
        let words = Double(line.text.split(whereSeparator: \.isWhitespace).count)
        return min(next, line.t + max(1.5, min(30, words * 0.45)))
    }

    /// The line being said `seconds` into the meeting (the last to have begun), for following along.
    public func line(at seconds: Double) -> Line? {
        var found: Line?
        for line in lines where line.t <= seconds + 0.05 {
            if found == nil || line.t >= found!.t { found = line }
        }
        return found
    }

    // MARK: Changing it afterwards

    /// You named a voice after the meeting (an empty name: back to its number). Its lines are labelled with it, and
    /// the notes say it where they said its old label ("Speaker 2"), whole words only. "Them" and "You" are never
    /// replaced in the notes: they aren't one person.
    public mutating func rename(voice id: Int, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = voices.firstIndex(where: { $0.voice == id }) else { return }
        let old = Self.label(voices[index])
        voices[index].name = name.isEmpty ? nil : name
        voices[index].source = name.isEmpty ? nil : "user"
        voices[index].evidence = nil
        // A voice that never came on show gets a number when it's named back to nothing: "Them" says too little.
        if name.isEmpty, voices[index].number == nil {
            voices[index].number = (voices.compactMap(\.number).max() ?? 0) + 1
        }
        let new = Self.label(voices[index])
        if old != new, old != "Them", old != "You" {
            if let structured = notes {
                // The owners follow by themselves (they're voices); the free text says the new label.
                notes = structured.replacingWord(old, with: new)
                notesMarkdown = renderedNotes()
            } else {
                notesMarkdown = Self.replacingWord(old, with: new, in: notesMarkdown)
            }
        } else if notes != nil {
            notesMarkdown = renderedNotes()
        }
    }

    /// `text` with every whole-word `word` replaced (a word: not inside a longer run of letters and digits).
    static func replacingWord(_ word: String, with new: String, in text: String) -> String {
        guard !word.isEmpty else { return text }
        let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: word) + "(?![\\p{L}\\p{N}])"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range,
                                              withTemplate: NSRegularExpression.escapedTemplate(for: new))
    }

    // MARK: Search

    /// Whether every word of `query` is in the meeting (title, notes or what was said), ignoring case and accents.
    public func matches(_ query: String) -> Bool {
        let words = Self.words(query)
        guard !words.isEmpty else { return true }
        let haystack = Self.fold(title + " " + notesMarkdown + " "
            + lines.map { label($0) + " " + $0.text + " " + ($0.translation ?? "") }.joined(separator: " "))
        return words.allSatisfy { haystack.contains($0) }
    }

    /// The lines that say the query's words (all of them, or for a query of several words, any line holding one of
    /// them when no line holds all), for showing where a meeting matched.
    public func lines(matching query: String) -> [Line] {
        let words = Self.words(query)
        guard !words.isEmpty else { return [] }
        let all = lines.filter { line in
            let text = Self.fold(label(line) + " " + line.text)
            return words.allSatisfy { text.contains($0) }
        }
        if !all.isEmpty || words.count == 1 { return all }
        return lines.filter { line in
            let text = Self.fold(line.text)
            return words.contains { text.contains($0) }
        }
    }

    static func words(_ query: String) -> [String] {
        fold(query).split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    // MARK: Files

    /// "2026-11-24T14-30-05" in the Mac's time zone.
    public static func id(for date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        return f.string(from: date)
    }

    /// Where meetings are kept: Application Support › Murmur › Meetings.
    public static var folder: URL? {
        if let debug = UserDefaults.standard.string(forKey: "debugMeetingsFolder") {
            return URL(fileURLWithPath: (debug as NSString).expandingTildeInPath, isDirectory: true)
                .appendingPathComponent("Records", isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Murmur/Meetings", isDirectory: true)
    }

    public static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    public static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// Its folder under `root` (Meetings).
    public func folder(under root: URL) -> URL { root.appendingPathComponent(id, isDirectory: true) }

    /// A sound file of it, when it's there.
    public func audioURL(_ side: String, under root: URL) -> URL? {
        guard let name = side == "you" ? audio?.you : audio?.call else { return nil }
        let url = folder(under: root).appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Writes the record into its folder under `root` (Meetings), only this user able to read it.
    @discardableResult
    public func write(under root: URL) throws -> URL {
        let fm = FileManager.default
        let folder = folder(under: root)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent("meeting.json")
        try Self.encoder.encode(self).write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    /// The record in a meeting's folder.
    public static func read(_ folder: URL) -> MeetingRecord? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("meeting.json")) else { return nil }
        return try? decoder.decode(MeetingRecord.self, from: data)
    }

    /// Every meeting kept under `root`, newest first.
    public static func all(under root: URL) -> [MeetingRecord] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { read($0) }.sorted { $0.started > $1.started }
    }

    /// A copy of the record as it is now, beside it, before something rewrites it (Transcribe again).
    @discardableResult
    public func backUp(under root: URL, now: Date = Date()) throws -> URL {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        let url = folder(under: root).appendingPathComponent("meeting.before-\(f.string(from: now)).json")
        try Self.encoder.encode(self).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }
}
