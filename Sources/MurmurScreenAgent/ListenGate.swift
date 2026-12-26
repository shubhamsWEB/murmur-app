// What Live acts on, and what it lets pass. A microphone that's always on hears everything near the Mac: a film the
// Mac is playing, a TV, other people, a phone call, the user talking to someone else. Each sentence heard goes through
// here before anything is done with it, with what's known about it: was Murmur named, whose voice it was, does it ask
// for something, and what's going on around it. The clear cases are decided at once (a request in the user's own
// voice costs no time); the doubtful ones are put to a small model, and only those.
//
// Foundation only, and tested on Linux. The Mac's half (the voiceprint model, what's playing, the model that judges)
// reaches it through SarvamLive's hooks.

import Foundation

/// "Murmur, open my mail" or "open my mail, Murmur": said to Murmur by name, however the speech model spelled it.
public enum LiveName {
    static let spellings: Set<String> = ["murmur", "murmer", "mermer", "mermur", "marmar", "marmur", "murmar", "marmer",
                                         "murmurs", "murmers", "marmars", "murma", "merma", "mirmir", "mamur", "mormor"]
    static let halves: Set<String> = ["mur", "mar", "mer", "mor"]
    static let greetings: Set<String> = ["hey", "hi", "ok", "okay", "yo", "hello", "arre", "are", "so", "and", "please"]

    /// Words after the name that make it the subject of the sentence ("Murmur is…", "murmurs of the heart"), and
    /// words before it that make it the object ("switch to Murmur", "a heart murmur"): talk about it, not to it.
    static let after: Set<String> = ["is", "are", "was", "were", "of", "has", "had", "will", "does", "did", "can", "and",
                                     "app", "s", "in", "on", "from", "at"]
    static let before: Set<String> = ["open", "close", "quit", "launch", "start", "in", "of", "on", "about", "kholo", "khol",
                                      "band", "to", "for", "into", "from", "with", "is", "a", "an", "the", "called", "named",
                                      "heart", "by", "and", "or", "like", "as", "use", "using", "this", "that", "my", "your",
                                      "restart", "update", "install", "hide", "show", "say", "said", "word"]

    public static func addressed(_ text: String) -> Bool {
        var said = SarvamRealtime.words(text)
        while let first = said.first, greetings.contains(first), said.count > 1 { said.removeFirst() }
        guard let first = said.first else { return false }
        // "Murmur, …": with the comma it's a call, whatever comes next.
        let called = commaAfter.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        if spellings.contains(first) { return said.count == 1 || called || !after.contains(said[1]) }
        // "Mur mur", "mar mar": the name heard as two words.
        if said.count >= 2, halves.contains(first), halves.contains(said[1]) {
            return said.count == 2 || called || !after.contains(said[2])
        }
        // "…, Murmur" at the end of a sentence ("open Murmur" is the app, "a heart murmur" isn't a name at all).
        if said.count >= 3, let last = said.last, spellings.contains(last) {
            return commaBefore.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
                || !before.contains(said[said.count - 2])
        }
        return false
    }

    private static let name = "(?:" + (["(?:mur|mar|mer|mor)[\\s-]?(?:mur|mar|mer|mor)s?"]
        + spellings.sorted { $0.count > $1.count }).joined(separator: "|") + ")"
    private static let leading = try! NSRegularExpression(
        pattern: "^\\s*(?:(?:" + greetings.sorted().joined(separator: "|") + ")[\\s,]+)*" + name + "\\b[\\s,.!:;-]*",
        options: [.caseInsensitive])
    private static let trailing = try! NSRegularExpression(
        pattern: "[\\s,]+" + name + "[\\s.!?]*$", options: [.caseInsensitive])
    private static let commaAfter = try! NSRegularExpression(
        pattern: "^\\s*(?:(?:" + greetings.sorted().joined(separator: "|") + ")[\\s,]+)*" + name + "\\s*[,:!]",
        options: [.caseInsensitive])
    private static let commaBefore = try! NSRegularExpression(
        pattern: ",\\s*" + name + "[\\s.!?]*$", options: [.caseInsensitive])

    /// The sentence without the name it was addressed by ("Murmur, open my mail" is "open my mail"); as it is when
    /// it wasn't addressed by name.
    public static func without(_ text: String) -> String {
        guard addressed(text) else { return text }
        let all = NSRange(text.startIndex..., in: text)
        var out = leading.stringByReplacingMatches(in: text, range: all, withTemplate: "")
        if out == text {
            out = trailing.stringByReplacingMatches(in: text, range: all, withTemplate: "")
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Whose voice a sentence was in.
public enum VoiceMatch: Equatable, Sendable {
    /// The Mac's owner.
    case owner
    /// Someone the owner added.
    case known(String)
    /// Plainly none of the voices Murmur knows.
    case other
    /// Can't tell: nobody's voice is known yet, too little was said, or it's somewhere in between.
    case unsure

    public var isTrusted: Bool {
        switch self {
        case .owner, .known: return true
        case .other, .unsure: return false
        }
    }
}

/// One voice Murmur obeys in Live: the average of its voiceprints (256 numbers from the model on this Mac). The sound
/// itself is never kept.
public struct KnownVoice: Codable, Equatable, Sendable {
    public var name: String
    public var isOwner: Bool
    /// The average print, at length one.
    public var print: [Float]
    /// How many stretches of speech it was learned from, and how long they were together.
    public var count: Int
    public var seconds: Double
}

/// The voices Live obeys, and whether a print is one of them.
public struct KnownVoices: Codable, Equatable, Sendable {
    public var voices: [KnownVoice] = []

    /// At or above this, a print is that voice; below `different`, plainly not (measured on prints of one microphone;
    /// in between says nothing). `defaults write com.copico.Murmur liveVoiceSame 0.5` and `liveVoiceDifferent` change them.
    public static let same: Float = 0.5
    public static let different: Float = 0.2
    /// The owner's voice counts as known after this many stretches and this much speech.
    public static let enoughCount = 4
    public static let enoughSeconds = 10.0
    /// A stretch shorter than this (seconds of speech) can match a voice but can't rule every voice out.
    public static let shortest = 1.5
    /// No more than this many stretches weigh in an average: a voice changes over the months, and the print follows.
    static let heaviest = 40

    public init() {}

    public var owner: KnownVoice? { voices.first { $0.isOwner } }
    public var others: [KnownVoice] { voices.filter { !$0.isOwner } }

    /// The owner's voice has been heard enough to say "this isn't it".
    public var ownerIsKnown: Bool {
        owner.map { $0.count >= Self.enoughCount && $0.seconds >= Self.enoughSeconds } ?? false
    }

    public static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0, aa: Float = 0, bb: Float = 0
        for i in a.indices { dot += a[i] * b[i]; aa += a[i] * a[i]; bb += b[i] * b[i] }
        let length = (aa * bb).squareRoot()
        return length > 0 && length.isFinite ? dot / length : 0
    }

    static func unit(_ v: [Float]) -> [Float]? {
        let length = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard length > 0, length.isFinite else { return nil }
        return v.map { $0 / length }
    }

    /// Adds a stretch of `name`'s speech to their voice. False when it was left out: an empty print, or (once the
    /// voice has settled) one plainly not theirs, so someone else at the keyboard can't shift it.
    @discardableResult
    public mutating func learn(_ name: String, isOwner: Bool, print: [Float], seconds: Double) -> Bool {
        guard let fresh = Self.unit(print) else { return false }
        let at = voices.firstIndex { isOwner ? $0.isOwner : (!$0.isOwner && $0.name.lowercased() == name.lowercased()) }
        guard let at else {
            voices.append(KnownVoice(name: name, isOwner: isOwner, print: fresh, count: 1, seconds: seconds))
            return true
        }
        var voice = voices[at]
        guard voice.print.count == fresh.count else {
            // A different model's print: start over with it.
            voices[at] = KnownVoice(name: voice.name, isOwner: isOwner, print: fresh, count: 1, seconds: seconds)
            return true
        }
        if voice.count >= 3, Self.cosine(voice.print, fresh) < 0.3 { return false }
        let weight = Float(min(voice.count, Self.heaviest))
        let mixed = zip(voice.print, fresh).map { ($0 * weight + $1) / (weight + 1) }
        voice.print = Self.unit(mixed) ?? voice.print
        voice.count += 1
        voice.seconds += seconds
        voices[at] = voice
        return true
    }

    public mutating func forget(_ name: String) {
        voices.removeAll { !$0.isOwner && $0.name.lowercased() == name.lowercased() }
    }

    /// Whose voice a print is, and how alike it was to the closest one. `seconds`: how much speech it was taken from.
    public func match(_ print: [Float], seconds: Double, same: Float = KnownVoices.same,
                      different: Float = KnownVoices.different) -> (who: VoiceMatch, alike: Float?) {
        var best: (voice: KnownVoice, alike: Float)?
        for voice in voices where voice.print.count == print.count {
            let alike = Self.cosine(voice.print, print)
            if best == nil || alike > best!.alike { best = (voice, alike) }
        }
        guard let best else { return (.unsure, nil) }
        if best.alike >= same { return (best.voice.isOwner ? .owner : .known(best.voice.name), best.alike) }
        // "Not a voice I know" needs the owner's voice well known and enough said: a short or unclear stretch says nothing.
        if ownerIsKnown, seconds >= Self.shortest, best.alike < different { return (.other, best.alike) }
        return (.unsure, best.alike)
    }

    public static func load(_ url: URL) -> KnownVoices {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(KnownVoices.self, from: $0) } ?? KnownVoices()
    }

    public func save(_ url: URL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// One sentence heard, and what's known about it.
public struct Heard: Equatable, Sendable {
    public var text: String
    public var named: Bool
    public var voice: VoiceMatch
    /// It has a word that asks for something (`SarvamRealtime.asksForSomething`).
    public var asks: Bool
    /// It goes with what was just asked: the rest of a sentence cut at a pause, a correction, a word about the task
    /// that's running.
    public var continues: Bool
    /// What the old rules would take it for.
    public var kind: Kind

    public enum Kind: Equatable, Sendable {
        /// "Stop", "ruko", "wait".
        case stop
        /// A task is waiting for the user's answer, and this would be it.
        case reply
        /// "Okay", "got it" while an answer is on screen: closes it.
        case okay
        case request
    }

    public init(text: String, named: Bool, voice: VoiceMatch, asks: Bool, continues: Bool = false, kind: Kind) {
        self.text = text
        self.named = named
        self.voice = voice
        self.asks = asks
        self.continues = continues
        self.kind = kind
    }
}

/// What's going on around a sentence.
public struct ListenScene: Equatable, Sendable {
    /// A task is running.
    public var working = false
    /// Another app is playing sound, and it comes out of speakers the microphone can hear.
    public var macPlaying = false
    /// Another app is playing sound at all, heard by the microphone or not (headphones): "pause" then means it.
    public var mediaPlaying = false
    /// …and that sound is being taken out of the microphone.
    public var echoCancelled = false
    /// Another app has the microphone on (a call).
    public var onCall = false
    /// Murmur itself is listening to the Mac's sound for a task (a voice note, a video).
    public var hearingMac = false
    /// The owner's voice is known well enough to tell it from others.
    public var ownerKnown = false
    /// A lot was ignored in the last minute: there's talk around that isn't for Murmur.
    public var noisy = false
    /// What the running task asked the user, when it's waiting for an answer.
    public var asked: String?
    /// The task running or last done, and how long ago (seconds) Murmur last acted on something said.
    public var task: String?
    public var sinceActed: Double?
    public var frontApp: String?

    public init() {}

    /// Other voices are about (a film that isn't being taken out of the microphone, a call, talk that was just
    /// ignored): a sentence in a voice Murmur can't place isn't taken at its word. While a film is being taken out,
    /// it's only doubted once the owner's voice is known, since then a voice that doesn't match says something.
    public var doubtful: Bool {
        onCall || noisy || hearingMac || (macPlaying && (!echoCancelled || ownerKnown))
    }
}

public enum ListenVerdict: Equatable, Sendable {
    case act(String)
    case ignore(String)
    /// Not clear either way: a model is asked whether it was said to Murmur.
    case ask(String)
}

public enum ListenGate {
    /// Words that make a sentence a request for the gate, besides `SarvamRealtime.asksForSomething`'s (which what a
    /// running task does with a sentence also reads, so it stays as it is): "refresh the page", "new tab", "undo",
    /// "timer for 5 minutes", "volume badhao". Such a sentence on a quiet desk never waits for a model's word.
    static let commandWords: Set<String> = [
        "quit", "email", "mail", "draft", "refresh", "reload", "rename", "bookmark", "undo", "redo", "zoom", "run",
        "restart", "hide", "unhide", "resume", "skip", "forward", "rewind", "timer", "alarm", "increase", "decrease",
        "raise", "lower", "weather", "volume", "brightness", "tab", "tabs", "window", "windows", "screenshot", "record",
        "dictate", "translate", "louder", "quieter", "unmute", "fullscreen", "screen", "desktop", "battery", "wifi",
        "bluetooth", "calendar", "reminder", "reminders", "note", "notes", "bolo", "badhao", "ghatao", "badlo",
        "kitni", "chalu", "sunao", "hatao", "nikalo",
    ]

    /// Whether a sentence reads as a request, for the gate.
    public static func asks(_ text: String) -> Bool {
        SarvamRealtime.asksForSomething(text) || SarvamRealtime.words(text).contains(where: commandWords.contains)
    }

    /// What to do with a sentence. A request in a voice Murmur knows, or by name, goes straight through; another
    /// voice is ignored; what doesn't ask for anything, or comes with other sound around, is asked about.
    public static func decide(_ heard: Heard, _ scene: ListenScene) -> ListenVerdict {
        guard !SarvamRealtime.words(heard.text).isEmpty else { return .ignore("nothing said") }
        // With the Mac's own sound loud in the microphone, a voiceprint is of the mix: it can't rule the user out.
        let voice: VoiceMatch = heard.voice == .other && scene.macPlaying && !scene.echoCancelled ? .unsure : heard.voice
        // Murmur is playing a recording to listen to it, and the microphone hears it too (speakers, and not taken
        // out): what's heard may be the recording's own words. Only a voice Murmur knows counts then, and a stop by name.
        let recording = scene.hearingMac && scene.macPlaying && !scene.echoCancelled
        if recording, !voice.isTrusted {
            if heard.named, heard.kind == .stop { return .act("stop, by name") }
            return .ignore("Murmur is listening to the Mac's sound")
        }
        // "Murmur, …" always counts, whoever says it: the one way that never fails.
        if heard.named { return .act("said to Murmur by name") }
        if voice == .other { return .ignore("not a voice Murmur knows") }
        // A stop that isn't plainly someone else's is obeyed: missing a real one is worse than stopping for a film's.
        if heard.kind == .stop { return .act("stop") }
        if voice.isTrusted {
            if heard.kind == .reply || heard.kind == .okay { return .act("your answer") }
            if heard.continues { return .act("goes with what you just asked") }
            if scene.onCall { return .ask("you're on a call") }
            // Your own voice with nobody else about: taken at its word, as it always was.
            if heard.asks || !scene.doubtful { return .act("in a voice Murmur knows") }
            return .ask("doesn't ask for anything, with other sound around")
        }
        // Nobody's voice to go by.
        switch heard.kind {
        case .okay: return .act("closes the answer")
        case .reply:
            return scene.doubtful || scene.macPlaying ? .ask("an answer, with other sound around")
                : .act("an answer to what Murmur asked")
        case .stop, .request: break
        }
        if scene.doubtful { return .ask(heard.asks ? "a request, with other sound around" : "other sound around") }
        // A film being taken out of the microphone still leaks a few words now and then (26 Dec: "sukh le." went to
        // the running task): while it plays, what asks for nothing is asked about, even as the rest of a sentence.
        if scene.macPlaying, !heard.asks { return .ask("asks for nothing, while the Mac plays") }
        if heard.continues { return .act("goes with what was just asked") }
        return heard.asks ? .act("a request") : .ask("doesn't ask for anything")
    }

    /// When the model didn't answer (it's slow, it's down, or too much was asked in the last minute): on a quiet
    /// desk the sentence is taken as before, so a hiccup never loses a command; with other sound around, only a
    /// known voice asking for something is.
    public static func unanswered(_ heard: Heard, _ scene: ListenScene) -> Bool {
        if scene.doubtful { return heard.voice.isTrusted && (heard.asks || heard.kind == .reply) }
        return true
    }

    public static let judgeSystem = """
        You decide whether one sentence, heard by an always-on microphone, was said TO Murmur, a voice assistant on \
        the user's Mac, as something for it to do or answer. The microphone also hears things that are not for \
        Murmur: a film, video or song playing, a TV, other people talking, a phone or video call, and the user \
        talking to someone else or to themselves. The user speaks English, Hindi or Hinglish (Hindi in English \
        letters), and speech recognition may have misheard words.
        Answer "murmur" when it is a request, question or instruction a person would give their computer assistant \
        (open, find, play, write, send, show, change something; "isko band karo"; "what's on my calendar"), or a plain \
        answer to what Murmur just asked. Answer "other" for dialogue, narration, lyrics, small talk, one side of a \
        call, remarks that ask for nothing, and requests plainly meant for a person ("can you pass the salt", \
        "call me when you reach home"). When it could be either, go by what is going on around it: with \
        nothing playing and no call, a short phrase naming something a computer does ("weather today", "new tab", \
        "timer for 5 minutes", "louder") is for Murmur; while a film plays or on a call, only what is plainly a \
        computer task is.
        """

    /// The question for the model: the sentence, and what's going on around it.
    public static func judgeUser(_ heard: Heard, _ scene: ListenScene) -> String {
        var lines: [String] = []
        if !scene.macPlaying, !scene.onCall, !scene.hearingMac, !scene.noisy {
            lines.append("Nothing else is playing on the Mac and no call is on.")
        }
        if scene.macPlaying { lines.append("The Mac is playing sound from another app (a film, a video or music).") }
        if scene.onCall { lines.append("Another app is using the microphone: the user is probably on a call.") }
        if scene.hearingMac { lines.append("Murmur is playing a recording to listen to it.") }
        if scene.noisy { lines.append("Several sentences in the last minute were not for Murmur.") }
        switch heard.voice {
        case .owner: lines.append("The voice is the user's own.")
        case .known(let name): lines.append("The voice is \(name)'s, whom the user lets give Murmur commands.")
        case .other, .unsure: lines.append("Whose voice it is isn't known.")
        }
        if let asked = scene.asked, !asked.isEmpty {
            lines.append("Murmur is waiting for the user's answer to: \"\(asked.prefix(200))\"")
        } else if let task = scene.task, !task.isEmpty {
            let when = scene.working ? "Murmur is working on" : "Murmur last did"
            let ago = scene.sinceActed.map { !scene.working && $0 < 600 ? " (\(Int($0)) seconds ago)" : "" } ?? ""
            lines.append("\(when): \"\(task.prefix(200))\"\(ago)")
        }
        if let app = scene.frontApp, !app.isEmpty { lines.append("App in front: \(app).") }
        lines.append("Sentence heard: \"\(heard.text.prefix(400))\"")
        return lines.joined(separator: "\n")
    }

    public static let judgeOptions = ["murmur", "other"]

    /// `work`'s result, or nil when it took longer than `seconds` (it's left to finish on its own; nothing waits for it).
    public static func within<T: Sendable>(_ seconds: Double, _ work: @escaping @Sendable () async -> T) async -> T? {
        let once = Once<T?>()
        return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            once.wait(continuation)
            Task { once.finish(await work()) }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                once.finish(nil)
            }
        }
    }
}

/// A continuation resumed once, by whichever of two tasks gets there first.
final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var early: T?
    private var done = false

    func wait(_ continuation: CheckedContinuation<T, Never>) {
        lock.lock()
        if done, let early {
            lock.unlock()
            continuation.resume(returning: early)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func finish(_ value: T) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        let waiting = continuation
        continuation = nil
        if waiting == nil { early = value }
        lock.unlock()
        waiting?.resume(returning: value)
    }
}

/// `HeardAudio`, written from the microphone's thread and read from the main one.
public final class HeardTape: @unchecked Sendable {
    private let lock = NSLock()
    private var audio = HeardAudio()

    public init() {}

    public func restart() { lock.lock(); audio.restart(); lock.unlock() }
    public func append(_ pcm: Data) { lock.lock(); audio.append(pcm); lock.unlock() }
    /// Seconds of sound sent since the connection opened.
    public var seconds: Double { lock.lock(); defer { lock.unlock() }; return Double(audio.sent) / Double(HeardAudio.rate) }
    public func cut(from start: Double, to end: Double) -> [Float]? { lock.lock(); defer { lock.unlock() }; return audio.cut(from: start, to: end) }
    public func last(_ seconds: Double) -> [Float]? { lock.lock(); defer { lock.unlock() }; return audio.last(seconds) }
}

/// How much has been asked and ignored lately, so a room full of talk doesn't turn into a model call a sentence.
public struct ListenBudget: Sendable {
    private var asked: [Date] = []
    private var ignored: [Date] = []
    /// Model calls a minute, at most.
    public static let asksAMinute = 8
    /// This many ignored in a minute: there's talk around that isn't for Murmur.
    public static let noisyAt = 4

    public init() {}

    public mutating func mayAsk(_ now: Date = Date()) -> Bool {
        asked = asked.filter { now.timeIntervalSince($0) < 60 }
        guard asked.count < Self.asksAMinute else { return false }
        asked.append(now)
        return true
    }

    public mutating func ignored(_ now: Date = Date()) {
        ignored = ignored.filter { now.timeIntervalSince($0) < 60 } + [now]
    }

    public func noisy(_ now: Date = Date()) -> Bool {
        ignored.filter { now.timeIntervalSince($0) < 60 }.count >= Self.noisyAt
    }
}

/// The last half minute of what the microphone sent (16 kHz, PCM16), so the sound of one sentence can be cut out of
/// it for its voiceprint. Sarvam says where each sentence began and ended, in seconds of the sound it was sent.
public struct HeardAudio: Sendable {
    public static let rate = 16_000
    static let kept = 30 * rate
    private var samples: [Int16] = []
    /// Samples sent since the connection opened (Sarvam's clock starts there), and how many of them fell off the front.
    public private(set) var sent = 0
    private var dropped = 0

    public init() {}

    /// A new connection: Sarvam counts from zero again.
    public mutating func restart() {
        samples = []
        sent = 0
        dropped = 0
    }

    public mutating func append(_ pcm: Data) {
        let count = pcm.count / 2
        guard count > 0 else { return }
        pcm.withUnsafeBytes { raw in
            let s = raw.bindMemory(to: Int16.self)
            samples.reserveCapacity(samples.count + count)
            for i in 0..<count { samples.append(Int16(littleEndian: s[i])) }
        }
        sent += count
        if samples.count > Self.kept + Self.rate {
            let extra = samples.count - Self.kept
            samples.removeFirst(extra)
            dropped += extra
        }
    }

    /// The sound from `start` to `end` (seconds since the connection opened), with a little either side, at most the
    /// last 12 seconds of it; nil when it's gone or too short to be worth a look.
    public func cut(from start: Double, to end: Double) -> [Float]? {
        slice(from: Int((start - 0.15) * Double(Self.rate)), to: Int((end + 0.15) * Double(Self.rate)))
    }

    private func slice(from first: Int, to last: Int) -> [Float]? {
        var from = first, to = last
        to = min(to, sent)
        from = max(from, to - 12 * Self.rate, dropped)
        guard to - from >= Self.rate / 2 else { return nil }
        return samples[(from - dropped)..<(to - dropped)].map { Float($0) / 32768 }
    }

    /// The last `seconds` sent, when Sarvam gave no times.
    public func last(_ seconds: Double) -> [Float]? {
        slice(from: sent - Int(seconds * Double(Self.rate)), to: sent)
    }

    /// How much of a stretch is speech (seconds): its 30 ms frames well above the quietest ones.
    public static func speechSeconds(_ samples: [Float]) -> Double {
        let frame = rate * 30 / 1000
        guard samples.count >= frame else { return 0 }
        var levels: [Float] = []
        var i = 0
        while i + frame <= samples.count {
            var sum: Float = 0
            for j in i..<(i + frame) { sum += samples[j] * samples[j] }
            levels.append((sum / Float(frame)).squareRoot())
            i += frame
        }
        // Three times the quiet between words, but never more than a third of the loud: a stretch that's speech from
        // end to end has no quiet in it to measure.
        let sorted = levels.sorted()
        let floor = sorted[sorted.count / 10], loud = sorted[min(sorted.count - 1, sorted.count * 95 / 100)]
        let bar = max(0.006, min(floor * 3, loud * 0.3))
        return Double(levels.filter { $0 > bar }.count) * 0.03
    }
}
