// Live mode on Sarvam: the microphone streams to Sarvam's realtime speech-to-text (saaras:v4, Hindi, English and
// both mixed), and what you say runs as you say it. A quick command ("open WhatsApp", "volume 30") runs on the partial
// transcript the moment its words are steady, with no model at all; anything else runs on the new agent brain with
// Sarvam-105B when the utterance ends, given the final transcript (and the partial one when Sarvam's final rewrote it).
// No screenshot leaves the Mac: the brain on Sarvam reads the screen's element list, as it does for commands.
//
// The protocol half (the URL, the messages, the events, 24 kHz to 16 kHz) is Foundation only and tested on Linux;
// the session (the microphone, the socket, the queue) is the Mac's.

import Foundation
#if canImport(AVFoundation)
import AVFoundation
import StarlingClient
#endif

/// One event from Sarvam's realtime speech-to-text WebSocket.
public enum SarvamRealtimeEvent: Equatable, Sendable {
    case begun
    case speechStart(Int)
    case partial(Int, String)
    case final(Int, String)
    case speechEnd(Int)
    case error(code: String, message: String, fatal: Bool)
    case ended
}

/// Sarvam's realtime speech-to-text protocol (docs.sarvam.ai, "Realtime Streaming Speech-to-Text API"): JSON text
/// frames with an `event` field both ways; audio as base64 linear16 mono at 16 kHz in `audio_input`.
public enum SarvamRealtime {
    public static let endpoint = "wss://api.sarvam.ai/speech-to-text-realtime/ws"

    /// `codemix`: Hindi in Devanagari and English words in English letters in the final transcript (partials are
    /// always plain transcription); `parse` turns the Devanagari into English letters. Codemix over `translit`: the
    /// same audio came back "haan" in codemix and "haath" in translit. `fast`: partials every ~0.3 s. `silenceMs`: the pause that ends an utterance.
    public static func url(language: String = "hi-IN", mode: String = "codemix", silenceMs: Int = 600) -> URL {
        var c = URLComponents(string: endpoint)!
        c.queryItems = [
            URLQueryItem(name: "language_code", value: language),
            URLQueryItem(name: "model", value: "saaras:v4"),
            URLQueryItem(name: "stream_type", value: "fast"),
            URLQueryItem(name: "mode", value: mode),
            URLQueryItem(name: "encoding", value: "linear16"),
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "silence_duration_ms", value: String(silenceMs)),
        ]
        return c.url!
    }

    /// The same session through Murmur Cloud's relay (`<base>/sarvam/live`), for Murmur Cloud's free plan.
    public static func cloudURL(base: URL, language: String = "hi-IN", silenceMs: Int = 800) -> URL {
        var c = URLComponents(url: base.appendingPathComponent("sarvam/live"), resolvingAgainstBaseURL: false)!
        if c.scheme == "https" { c.scheme = "wss" } else if c.scheme == "http" { c.scheme = "ws" }
        c.queryItems = URLComponents(url: url(language: language, silenceMs: silenceMs), resolvingAgainstBaseURL: false)?.queryItems
        return c.url!
    }

    /// The header Sarvam reads the key from.
    public static let keyHeader = "Api-Subscription-Key"

    public static func audioMessage(_ pcm16k: Data) -> String {
        #"{"event":"audio_input","audio":""# + pcm16k.base64EncodedString() + #""}"#
    }

    public static let endMessage = #"{"event":"end"}"#

    /// One server frame, or nil for one Murmur doesn't use (pong, config.updated).
    public static func parse(_ text: String) -> SarvamRealtimeEvent? {
        guard let data = text.data(using: .utf8),
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let event = o["event"] as? String else { return nil }
        let idx = (o["utterance_idx"] as? Int) ?? (o["utterance_idx"] as? NSNumber)?.intValue ?? 0
        // In English letters: Sarvam writes Hindi in Devanagari, and Live matches commands, apps and names in English.
        let text = Hinglish.latin((o["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        switch event {
        case "session.begin": return .begun
        case "vad.speech_start": return .speechStart(idx)
        case "vad.speech_end": return .speechEnd(idx)
        case "transcript.partial": return .partial(idx, text)
        case "transcript.final": return .final(idx, text)
        case "session.end": return .ended
        case "error":
            return .error(code: o["code"] as? String ?? "error", message: o["message"] as? String ?? "",
                          fatal: (o["is_fatal"] as? Bool) ?? true)
        default: return nil
        }
    }

    /// Where a final transcript's speech began and ended, in seconds of the sound sent since the connection opened
    /// (Sarvam's `speech_start_s`, `speech_end_s`); nil when the frame doesn't say.
    public static func times(_ text: String) -> (start: Double, end: Double)? {
        guard text.contains("speech_end_s"), let data = text.data(using: .utf8),
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              o["event"] as? String == "transcript.final",
              let start = (o["speech_start_s"] as? NSNumber)?.doubleValue,
              let end = (o["speech_end_s"] as? NSNumber)?.doubleValue, end > start, start >= 0 else { return nil }
        return (start, end)
    }

    /// 24 kHz PCM16 (the microphone streamer's) to 16 kHz: two samples out of every three in, the second the mean of
    /// its two neighbours. Chunks of a multiple of three samples (40 ms is 960); a remainder is dropped.
    public static func resample24to16(_ pcm24: Data) -> Data {
        let n = pcm24.count / 2
        var out = Data(capacity: n / 3 * 4)
        pcm24.withUnsafeBytes { raw in
            let s = raw.bindMemory(to: Int16.self)
            var i = 0
            while i + 2 < n {
                let a = Int16(littleEndian: s[i])
                let b = Int32(Int16(littleEndian: s[i + 1])), c = Int32(Int16(littleEndian: s[i + 2]))
                let m = Int16(truncatingIfNeeded: (b + c) / 2)
                withUnsafeBytes(of: a.littleEndian) { out.append(contentsOf: $0) }
                withUnsafeBytes(of: m.littleEndian) { out.append(contentsOf: $0) }
                i += 3
            }
        }
        return out
    }

    /// Words, lowercased, punctuation gone: whether a final says what a partial already ran.
    public static func words(_ s: String) -> [String] {
        s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// The request for the brain: the final transcript alone. The partial used to go with it ("also heard as"), but in
    /// Hindi mode a partial is English speech spelled out in Devanagari ("haau meni kaments" for "how many
    /// comments"), and memory's name matching read that as a contact ("Himani"): the agent went looking for her.
    public static func request(final: String, partial: String?) -> String { final }

    /// Words that mean "stop what you're doing" when said on their own (a short utterance): English and Hindi.
    static let stopWords: Set<String> = ["stop", "wait", "cancel", "enough", "pause", "ruk", "ruko", "rukja", "rukjao",
                                         "rukiye", "rok", "roko", "rokdo", "bas", "chhodo", "chodo", "chhod", "hold"]

    /// What a sentence said while something runs does to it.
    public enum Follow: Equatable { case stop, replace, join, queue, ignore }

    /// Words that say nothing to do on their own: "hello", "haan", "ok", "hmm".
    static let fillers: Set<String> = ["hello", "hi", "hey", "haan", "han", "ha", "hmm", "hm", "ok", "okay", "yes", "yeah",
                                       "yep", "accha", "achha", "acha", "theek", "thik", "hai", "ji", "um", "umm", "uh",
                                       "huh", "oh", "ohh", "right", "so", "and", "bhai", "bhaai", "arre", "are"]

    /// A request that stops mid-sentence ("And in the second window open"): what's said next finishes it.
    static let dangling: Set<String> = ["open", "in", "on", "the", "and", "to", "for", "of", "with", "window", "a", "an",
                                        "my", "me", "search", "type", "send", "go", "at", "ko", "pe", "mein", "karo", "se"]

    /// "No, sorry, …", "actually …", "instead …", "nahi …": a correction of what's running. Also one said mid-sentence
    /// or as a complaint (18 Dec: "Open the portfolio link in Safari, not in Chrome" and "You are again and again
    /// opening the portfolio in Chrome" waited behind the wrong task, which kept going for two minutes).
    public static func isCorrection(_ text: String) -> Bool {
        let said = words(text)
        if said.prefix(2).contains(where: { ["no", "nope", "sorry", "actually", "instead", "nahi", "nahin", "galat",
                                             "wrong"].contains($0) }) { return true }
        if said.contains(where: { ["instead", "wrong", "galat"].contains($0) }) { return true }
        // "Stop opening it in Chrome and open it in Safari": a stop that goes on to ask for something else.
        if let first = said.first, hardStops.contains(first) { return true }
        let pairs = zip(said, said.dropFirst()).map { "\($0) \($1)" }
        // "Forget about install.sh, do the other task": the job in hand is dropped for what comes next.
        if pairs.first == "forget about" { return true }
        let phrases: Set<String> = ["not in", "not on", "not with", "not the", "not that", "again and", "baar baar",
                                    "not this", "nahi chahiye", "mat karo"]
        return pairs.contains { phrases.contains($0) }
    }

    /// "I see.", "got it", "nice", "thank you": said to nobody in particular, nothing to do (22 Dec: "I see." became a task
    /// of its own, was put aside for the next sentence, and came back twice).
    static let remarks: Set<String> = ["i see", "got it", "i got it", "nice", "cool", "great", "wow", "thanks", "thank you",
                                       "very good", "very nice", "interesting", "awesome", "i know", "samajh gaya", "samajh gayi", "badhiya", "sahi hai", "shukriya"]
    static func isRemark(_ text: String) -> Bool {
        let said = words(text)
        guard said.count <= 5 else { return false }
        if remarks.contains(said.joined(separator: " ")) { return true }
        let kept = said.filter { !fillers.contains($0) }
        return !kept.isEmpty && remarks.contains(kept.joined(separator: " "))
    }

    /// Something asked for: a request word, a question, or how Hindi ends one. A sentence without any (a song, talk with
    /// someone else in the room) never stops the task that's running.
    public static func asksForSomething(_ text: String) -> Bool {
        let said = words(text)
        let more: Set<String> = ["want", "need", "do", "does", "did", "is", "are", "give", "get", "use", "try", "check", "compare",
                                 "add", "change", "fix", "remind", "schedule", "translate", "summarise", "summarize", "explain",
                                 "take", "put", "let", "look", "help", "download", "save", "share", "book", "order", "point",
                                 "karna", "chahiye", "kya", "kaise", "kahan", "kitna", "kitne", "dedo", "do", "lagao", "bajao"]
        return said.contains { requestStarts.contains($0) || requestEnds.contains($0) || more.contains($0) || continuations.contains($0) }
    }

    /// "You are typing everything in the search bar", "why are you opening tabs": how the running task is going.
    static func isAboutHowItGoes(_ text: String) -> Bool {
        let said = words(text)
        let start = said.prefix(3).joined(separator: " ")
        return ["you are", "you re", "you keep", "you were", "you have", "you did", "you didn", "why are you", "why did you",
                "that s not", "that is not", "it s not", "it is not", "tum kya", "ye kya"].contains { start.hasPrefix($0) }
    }

    /// Whether `text` is about the task that's running (a rephrase, an echo, a detail added) and not a new job.
    static let plain: Set<String> = ["khol", "kholo", "open", "karo", "kar", "bata", "batao", "dekh", "mein", "abhi", "hai",
                                     "ka", "ki", "ke", "ko", "meri", "mera", "mere", "tum", "aap", "jo", "kya", "ye",
                                     "vo", "woh", "please", "now", "close", "band", "this", "that", "the", "screen"]
    static let continuations: Set<String> = ["and", "also", "aur", "then", "phir", "fir", "choose", "select", "pick",
                                              "click", "press", "tap", "enter", "type", "scroll", "continue", "next",
                                              "sign", "login", "allow", "accept", "confirm", "submit", "yes", "no"]
    public static func relates(_ text: String, to running: String) -> Bool {
        let said = words(text)
        if said.count <= 3 { return !said.isEmpty && !isStop(text) }
        if isAboutHowItGoes(text) { return true }
        // "And give me an update on my emails too", "Choose the first account": the next step or the rest of the
        // sentence of what's running (21 Dec: each of these stopped the task and queued it again).
        if let first = said.first, said.count <= 14, continuations.contains(first) { return true }
        let mine = Set(words(original(running)).filter { $0.count >= 4 && !plain.contains($0) })
        return said.contains { mine.contains($0) }
    }

    /// What to do with `text`, said `sinceLast` seconds after the request before it began (nil: nothing before).
    /// Sentences split at a pause ("And in the second window open" … "Instagram.") make one request: a short
    /// fragment, or anything within 4 s, joins the one before. A correction replaces it. Anything else waits its turn,
    /// so a request is never lost to the next one (17 Dec: "open YouTube in the first window" was cancelled by the
    /// next sentence and never ran).
    public static func follow(_ text: String, sinceLast: Double?, last: String = "") -> Follow {
        if isStop(text) { return .stop }
        let said = words(text)
        // "Hello.", "haan.", "ok": nothing to do (17 Dec: they were joined to "open my portfolio" and restarted it).
        if said.allSatisfy({ fillers.contains($0) }) || isRemark(text) { return .ignore }
        guard let since = sinceLast else { return .queue }
        if isCorrection(text) { return .replace }
        // The rest of a sentence cut at a pause: the request before ended mid-sentence, or a short fragment came
        // straight after it ("…Instagram", "on YouTube"). A request of its own said soon after waits its turn: joining
        // it started the one running again from the top, so its steps ran twice (17 Dec: "open Chrome" twice).
        let cut = words(last).last.map { dangling.contains($0) } ?? false
        if cut { return .join }
        return since < 4 && isFragment(text) ? .join : .queue
    }

    /// Words a request of its own starts with (English) or ends with (Hindi): never a fragment of the one before.
    static let requestStarts: Set<String> = ["open", "close", "search", "type", "send", "play", "pause", "go", "click",
                                             "scroll", "find", "show", "tell", "write", "make", "create", "set", "turn",
                                             "start", "call", "message", "reply", "delete", "remove", "copy", "paste",
                                             "select", "switch", "launch", "read", "what", "whats", "how", "why", "who",
                                             "where", "when", "can", "could", "please", "now", "also", "then", "next",
                                             "arrange", "tile", "split", "move", "minimize", "maximize", "mute", "lock"]
    static let requestEnds: Set<String> = ["kholo", "khol", "karo", "kar", "chalao", "chala", "dikhao", "dikha", "likho",
                                           "bhejo", "bhej", "band", "batao", "bata", "dhundo", "dhoondo", "search", "open"]

    /// "Instagram.", "on YouTube", "the second one": a few words that don't make a request on their own.
    static func isFragment(_ text: String) -> Bool {
        let said = words(text)
        guard let first = said.first, said.count <= 3 else { return false }
        return !requestStarts.contains(first) && !(said.last.map { requestEnds.contains($0) } ?? false)
    }

    /// "Wait wait", "ruk ja bhaai", "rok", "bas karo", "stop it", "stop whatever you are doing": the user wants it to
    /// stop, now. Every word is a stop word or says nothing else; a stop word with something after it is a request
    /// (18 Dec: "And pause the YouTube" was taken as "stop" three times running, so the video never paused).
    public static func isStop(_ text: String) -> Bool {
        let said = words(text)
        if ["never mind", "nevermind", "leave it", "forget about it", "rehne do"].contains(said.joined(separator: " ")) { return true }
        guard !said.isEmpty, said.count <= 12, said.contains(where: stopWords.contains) else { return false }
        return said.allSatisfy { stopWords.contains($0) || stopFillers.contains($0) }
    }

    /// "Pause", "pause it please": on its own, with a film or music playing, it's for what plays, not a stop for
    /// Murmur (26 Dec: "Pause." ended the task that was pausing Netflix, and the film played on).
    public static func isBarePause(_ text: String) -> Bool {
        words(text).filter { !stopFillers.contains($0) } == ["pause"]
    }

    /// Words that add nothing to a stop: "stop it now", "ruk ja bhaai", "cancel everything you are doing".
    static let stopFillers: Set<String> = fillers.union([
        "it", "that", "this", "now", "please", "the", "a", "task", "tasks", "everything", "all", "whatever", "what",
        "you", "are", "doing", "right", "there", "on", "minute", "second", "sec", "moment", "just", "ja", "jao", "jaa",
        "karo", "kar", "do", "de", "dijiye", "yaar", "sab", "kuch", "abhi", "ek", "min", "sabhi", "work", "working"])

    /// The request that carries on with `request` after another task was done first (18 Dec: a second request while
    /// one ran waited, or ended it; the user wants the new one done now and the first one finished after). It names
    /// the task as it was first said, however many times it was put aside.
    public static func resume(_ request: String) -> String {
        "\(resumePrefix)\(original(request))\(resumeSuffix)"
    }

    /// The request as first said, without any carry-on wording.
    public static func original(_ request: String) -> String {
        guard request.hasPrefix(resumePrefix), request.hasSuffix(resumeSuffix) else { return request }
        return String(request.dropFirst(resumePrefix.count).dropLast(resumeSuffix.count))
    }

    static let resumePrefix = "Carry on with this task, which was put aside for another one: \""
    static let resumeSuffix = "\". Look at the screen first: steps already done stay done, so don't repeat them or look for a button you already pressed. If the screen shows the result, say done. Do only what's left."

    /// Words that mean stop even at the start of a longer sentence.
    static let hardStops: Set<String> = ["stop", "cancel", "ruko", "ruk", "roko", "rok", "bas", "rukjao", "rokdo"]
}

/// The open socket, read from the microphone's thread (which can't wait for the main actor).
final class SocketLink: @unchecked Sendable {
    private let lock = NSLock()
    private var current: URLSessionWebSocketTask?
    var socket: URLSessionWebSocketTask? {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); current = newValue; lock.unlock() }
    }
}

#if canImport(AVFoundation)
/// A Live session on Sarvam: the microphone to Sarvam, quick commands on steady partials, the rest to the brain.
@MainActor
public final class SarvamLive {
    public struct Hooks {
        /// What the pill shows ("You: …").
        public var status: (String) -> Void
        public var log: (String) -> Void
        /// Murmur's quick commands only (no model): true when it ran.
        public var quick: (String) async -> Bool
        /// The brain on Sarvam, for anything else; returns when it is done.
        public var command: (String) async -> Void
        /// The session ended: nil when the user ended it, else why.
        public var ended: (String?) -> Void
        /// Stop the command that's running now (you said "stop", or said something new): it ends at once.
        public var cancel: () -> Void = {}
        /// "Okay", "theek hai": close the answers on screen; true when there were some (then nothing else happens).
        public var okay: () -> Bool = { false }
        /// Give a sentence to the task that's running (no restart); false when it can't take it.
        public var steer: (String) async -> Bool = { _ in false }
        /// The running task is waiting for the user (a sign-in, a code, a choice): what they say is its answer and it
        /// carries on. False when nothing waits.
        public var reply: (String) -> Bool = { _ in false }
        /// Where the session is (the bar at the top of the screen), with a line to show.
        public var phase: (LivePhase, String) -> Void = { _, _ in }
        /// How loud the microphone is, 0 to 1.
        public var level: (Float) -> Void = { _ in }
        /// Listen selectively (Settings): each sentence goes through `ListenGate` before anything is done with it.
        /// Off, every sentence is taken as it always was.
        public var selective: () -> Bool = { false }
        /// What's going on around a sentence that the app knows: what the Mac plays, a call, a question that waits.
        public var scene: () -> ListenScene = { ListenScene() }
        /// Whose voice a stretch of sound is (16 kHz; seconds of speech in it). Nil: voices aren't in use.
        public var voice: (([Float], Double) async -> (who: VoiceMatch, alike: Float?))?
        /// Whether a sentence was said to Murmur; nil when the model gave no answer.
        public var judge: (Heard, ListenScene) async -> Bool? = { _, _ in nil }
        /// One of the app's quick commands ("volume 30", "next track", "lock the screen"): a request, whatever words
        /// it's made of, so it never waits for a model's word.
        public var looksLikeCommand: (String) -> Bool = { _ in false }
        /// What the Mac is playing, for taking it out of the microphone. Nil: the plain microphone, always.
        public var sound: (() -> EchoGuard.Sound)?
        /// Your own Sarvam key, looked up now: Live listens with it instead of Murmur Cloud once there is one.
        public var ownKey: () -> String? = { nil }
        /// Murmur Cloud said its allowance is used up.
        public var cloudIsOut: () -> Void = {}
        /// A change to one of Murmur's own settings and nothing else ("don't speak from now on"): made at once, beside
        /// whatever runs. `over`: said while Murmur was talking, by who knows whom, so only to be quiet counts. False:
        /// it isn't one.
        public var setting: (_ text: String, _ over: Bool) -> Bool = { _, _ in false }
        /// Stop talking: someone spoke over Murmur's voice.
        public var hush: () -> Void = {}

        public init(status: @escaping (String) -> Void, log: @escaping (String) -> Void,
                    quick: @escaping (String) async -> Bool, command: @escaping (String) async -> Void,
                    ended: @escaping (String?) -> Void) {
            self.status = status
            self.log = log
            self.quick = quick
            self.command = command
            self.ended = ended
        }
    }

    public private(set) var isRunning = false
    private var hooks: Hooks?
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var mic: MicStreamer?
    private var partials: [Int: String] = [:]
    /// Utterances a quick command already ran, with the words it ran on.
    private var ran: [Int: String] = [:]
    private var steady: Task<Void, Never>?
    /// Quick commands on a steady partial transcript (faster, but partials are often wrong). Off unless turned on.
    public static var actsOnPartials: Bool { UserDefaults.standard.bool(forKey: "sarvamLiveActsOnPartials") }
    private var queue: [String] = []
    private var working = false
    /// The task the running request also carries to its end, as it was first asked.
    private var goal: String?
    /// The request running now (nil between them).
    private var current: String?
    /// The last request said, and when it was first said (fragments joined to it keep that time).
    private var lastSaid: (text: String, at: Date)?

    /// What the microphone sent, to cut each sentence's sound out of for its voiceprint.
    private let tape = HeardTape()
    private var echo: EchoGuard?
    /// The microphone, looked at once a second: one that stops delivering sound is started again (`MicWatch`).
    private let pulse = MicPulse()
    private var micWatch = MicWatch()
    private var lookPace = LookPace()
    /// No sound is arriving and the bar says so; the session and the task go on meanwhile.
    private var micAway = false
    private var micTimer: Timer?
    /// When the speech service last sent anything, and whether it has since the last look.
    private var lastAnswer = Date()
    private var answered = false
    /// Where each utterance began and ended by when Sarvam said so (seconds of sound sent), when it gives no times.
    private var began: [Int: Double] = [:]
    private var finished: [Int: Double] = [:]
    /// The sentence before this one, still being decided: sentences are acted on in the order they were said.
    private var deciding: Task<Void, Never>?
    /// Counts the stops: a sentence said before a stop isn't acted on after it.
    private var stops = 0
    private var budget = ListenBudget()
    /// What Murmur says aloud itself, where this microphone hears it.
    private var ownVoice = OwnVoice()

    public init() {}

    /// Murmur starts to say `text`: `aloud`, through speakers the microphone hears, or into headphones.
    public func voiceBegan(_ text: String, aloud: Bool = true) {
        if isRunning { ownVoice.began(text, at: tape.seconds, aloud: aloud) }
    }
    public func voiceEnded() { ownVoice.ended(at: tape.seconds) }

    /// Start listening with `key` (Murmur's Sarvam key). `language`: Sarvam's language code.
    /// Through Murmur Cloud rather than to Sarvam with a key (its errors read differently).
    private var viaCloud = false
    private var language = "hi-IN"
    /// The request the socket was opened with, to open it again after a dropped connection.
    private var request: URLRequest?
    /// When the connection dropped and was opened again (several in a minute: it's really down).
    private var reconnects: [Date] = []
    /// The bar says "Reconnecting…": until the connection answers again, Live isn't listening and must not look it.
    private var showsReconnecting = false
    private let link = SocketLink()

    /// `key`: your Sarvam key; `cloud`: Murmur Cloud's address and your sign-in, used instead when given.
    public func start(key: String, cloud: (base: URL, token: String)? = nil, language: String = "hi-IN", hooks: Hooks) {
        stop(nil)
        guard MicStreamer.permission == .authorized else {
            hooks.ended("Live mode needs the microphone: allow Murmur in System Settings > Privacy & Security.")
            return
        }
        self.hooks = hooks
        self.language = language
        if let cloud {
            var req = URLRequest(url: SarvamRealtime.cloudURL(base: cloud.base, language: language, silenceMs: Self.silenceMs))
            req.setValue("Bearer \(cloud.token)", forHTTPHeaderField: "Authorization")
            request = req
        } else {
            request = Self.request(key: key, language: language)
        }
        viaCloud = cloud != nil
        reconnects = []
        showsReconnecting = false
        isRunning = true
        partials = [:]
        ran = [:]
        queue = []
        open()
        let mic = MicStreamer()
        let level = hooks.level
        let pulse = self.pulse
        mic.onLevel = { value in
            pulse.note(level: value)
            Task { @MainActor in level(Float(value)) }
        }
        let link = self.link
        let tape = self.tape
        mic.onChunk = { chunk in
            guard let socket = link.socket else { return }
            let pcm = SarvamRealtime.resample24to16(chunk)
            tape.append(pcm)
            socket.send(.string(SarvamRealtime.audioMessage(pcm))) { _ in }
        }
        began = [:]
        finished = [:]
        deciding = nil
        budget = ListenBudget()
        ownVoice = OwnVoice()
        do {
            try mic.start()
            self.mic = mic
            if let sound = hooks.sound {
                let echo = EchoGuard(mic: mic, sound: sound, log: hooks.log)
                echo.restartsMic = false  // lookAtMic does
                echo.start()
                self.echo = echo
            }
            micWatch = MicWatch()
            micAway = false
            lookPace = LookPace()
            _ = pulse.take()
            lastAnswer = Date()
            answered = false
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.lookAtMic() }
            }
            RunLoop.main.add(timer, forMode: .common)
            micTimer = timer
            hooks.log("live: Sarvam listening (\(language), saaras:v4)")
            hooks.status("Live: Sarvam is listening · Esc twice stops")
            hooks.phase(.listening, "")
        } catch {
            hooks.log("live: can't start the microphone: \(error)")
            stop("Live mode can't start the microphone.")
        }
    }

    /// 800 ms of silence ends what you said: a shorter pause mid-sentence split one request into two.
    private static let silenceMs = 800

    private static func request(key: String, language: String) -> URLRequest {
        var req = URLRequest(url: SarvamRealtime.url(language: language, silenceMs: silenceMs))
        req.setValue(key, forHTTPHeaderField: SarvamRealtime.keyHeader)
        return req
    }

    /// Listening through Murmur Cloud with a Sarvam key of your own saved since: from now on it goes to Sarvam with
    /// your key. The session, and a task that's running, go on. False when there's nothing to change.
    @discardableResult
    public func preferOwnKey() -> Bool {
        guard isRunning, viaCloud, let key = hooks?.ownKey(), !key.isEmpty else { return false }
        hooks?.log("live: listening with your own Sarvam key now, not through Murmur Cloud")
        viaCloud = false
        request = Self.request(key: key, language: language)
        reconnects = []
        showReconnecting("Switching to your Sarvam key…")
        reopen(after: 0.1)
        return true
    }

    /// End the session; `message` is what to tell the user (nil: they ended it).
    public func stop(_ message: String?) {
        guard isRunning else { return }
        isRunning = false
        stops += 1  // a sentence still being decided isn't acted on in the next session
        steady?.cancel()
        steady = nil
        deciding?.cancel()
        deciding = nil
        echo?.stop()
        echo = nil
        micTimer?.invalidate()
        micTimer = nil
        mic?.stop()
        mic = nil
        socket?.send(.string(SarvamRealtime.endMessage)) { _ in }
        socket?.cancel(with: .normalClosure, reason: nil)
        session?.finishTasksAndInvalidate()
        socket = nil
        link.socket = nil
        session = nil
        request = nil
        queue = []
        let hooks = self.hooks
        self.hooks = nil
        if working { hooks?.cancel() }  // the stop button and Esc twice end the command that's running too
        hooks?.log("live: Sarvam ended\(message.map { ": \($0)" } ?? "")")
        hooks?.ended(message)
    }

    /// Opens the socket with the request Live started with.
    private func open() {
        guard isRunning, let request else { return }
        let session = URLSession(configuration: .ephemeral)
        let socket = session.webSocketTask(with: request)
        self.session = session
        self.socket = socket
        // Sarvam counts a sentence's times from the first sound of this connection: so does the tape.
        ownVoice.clockRestarted(after: tape.seconds)
        tape.restart()
        began = [:]
        finished = [:]
        link.socket = socket
        socket.resume()
        receive(socket)
    }

    /// The connection dropped: close what's left of it and open a new one after `delay` seconds.
    private func reopen(after delay: Double) {
        socket?.cancel(with: .goingAway, reason: nil)
        session?.finishTasksAndInvalidate()
        socket = nil
        link.socket = nil
        session = nil
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, self.isRunning, self.socket == nil else { return }
            self.open()
            self.hooks?.log("live: Sarvam reconnected")
            // Listening again once it has held for two seconds (a refusal comes within one), or at its first word.
            let opened = self.socket
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if self.isRunning, self.socket === opened { self.listeningAgain() }
        }
    }

    /// Once a second: a microphone that has stopped delivering sound is started again (27 Dec: back on the plain
    /// microphone after the Mac's sound stopped, nothing arrived, and Live sat deaf), for as long as it takes: until 28
    /// Dec one failed start ended Live, and the task it was in the middle of. The bar says so meanwhile. Only two
    /// minutes without any sound end it, and not while a task runs.
    private func lookAtMic() {
        guard isRunning, let mic, lookPace.due() else { return }
        let heardBack = answered
        answered = false
        let quietFor = Date().timeIntervalSince(lastAnswer)
        let seen = pulse.take()
        if seen.buffers == 0 {
            // Silence in its place: Sarvam closes a session that sends nothing, and times sentences by what it was sent.
            let silence = Data(count: 32_000)
            if let socket = link.socket {
                tape.append(silence)
                socket.send(.string(SarvamRealtime.audioMessage(silence))) { _ in }
            }
        } else if micAway {
            micAway = false
            hooks?.log("live: the microphone is back")
            if !showsReconnecting {
                hooks?.status("Live: Sarvam is listening · Esc twice stops")
                if !working { hooks?.phase(.listening, "") }
            }
        }
        switch micWatch.look(seen, plain: !mic.cancelsEcho, answered: heardBack, quietFor: quietFor) {
        case .fine:
            break
        case .restart(let why):
            if micWatch.keepPlain { echo?.leavePlain() }
            let processed = mic.cancelsEcho && !micWatch.keepPlain
            let back = mic.restart(echoCancelling: processed) || (processed && mic.restart(echoCancelling: false))
            hooks?.log("live: the microphone (\(mic.inputName)) had stopped (\(why)); "
                + (back ? "started again\(mic.cancelsEcho ? "" : ", plain")"
                        : "it didn't start again (\(mic.echoProblem ?? "no reason given")), trying on"))
            if seen.buffers == 0, !back || micWatch.keepPlain, !micAway {
                micAway = true
                hooks?.status("Getting the microphone back… (not listening yet)")
                if !working { hooks?.phase(.starting, "Getting the microphone back…") }
            }
        case .lost:
            // What's running finishes first; the microphone is tried again meanwhile.
            guard !working else {
                _ = mic.restart(echoCancelling: false)
                return
            }
            hooks?.log("live: no sound from the microphone (\(mic.inputName)) for \(micWatch.deaf) s; ending Live")
            stop("Live mode couldn't get the microphone back. Check that it's connected, then start Live again.")
        case .reconnect:
            guard socket != nil else { return }  // already being opened again
            hooks?.log("live: sound is arriving but Sarvam has answered nothing for \(Int(quietFor)) s; connecting again")
            lastAnswer = Date()
            reopen(after: 0.1)
        }
    }

    /// The bar and the pill while the connection is being opened again.
    private func showReconnecting(_ line: String) {
        showsReconnecting = true
        hooks?.status(line)
        if !working { hooks?.phase(.starting, "Reconnecting…") }
    }

    private func listeningAgain() {
        guard showsReconnecting else { return }
        showsReconnecting = false
        hooks?.status("Live: Sarvam is listening · Esc twice stops")
        if !working { hooks?.phase(.listening, "") }
    }

    private func receive(_ socket: URLSessionWebSocketTask) {
        socket.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.socket === socket, self.isRunning else { return }
                switch result {
                case .success(.string(let text)):
                    self.answered = true
                    self.lastAnswer = Date()
                    self.listeningAgain()
                    if let event = SarvamRealtime.parse(text) { self.handle(event, times: SarvamRealtime.times(text)) }
                    self.receive(socket)
                case .success:
                    self.receive(socket)
                case .failure(let error):
                    let status = (socket.response as? HTTPURLResponse)?.statusCode
                    if status == 402, self.viaCloud { self.hooks?.cloudIsOut() }
                    // Whatever Murmur Cloud's reason, a Sarvam key of your own goes on without it.
                    if self.preferOwnKey() { return }
                    let why: String
                    switch (status, socket.closeCode.rawValue) {
                    case (401?, _) where self.viaCloud: why = "Sign in to Murmur Cloud again (Settings → Murmur Cloud)."
                    case (402?, _) where self.viaCloud: why = "Your free Murmur Cloud allowance for this month is used up. "
                        + "To use Live before it renews, add your own Sarvam key: Live listens with it."
                    case (409?, _) where self.viaCloud && !self.reconnects.isEmpty && self.reconnects.count <= 3:
                        // Reconnecting, and the dropped session still holds its place: it frees within minutes.
                        // Said on screen too: Live looked as if it were listening while it heard nothing (27 Dec).
                        self.hooks?.log("live: the last session is still closing; trying again shortly")
                        self.showReconnecting("Reconnecting to Murmur Cloud… (not listening yet)")
                        self.reconnects.append(Date())
                        self.reopen(after: 20)
                        return
                    case (409?, _) where self.viaCloud:
                        why = "Live mode is already on in another Murmur window, or the last session is still closing. Try again in a minute."
                    case (429?, _) where self.viaCloud: why = "Live mode was started too many times this hour. Wait a little and try again."
                    case (503?, _) where self.viaCloud: why = "Murmur Cloud has reached today's limit for everyone. It's back tomorrow."
                    case (_, 1008) where self.viaCloud: why = "Murmur Cloud ended Live mode (allowance or 30-minute limit)."
                    case (401?, _), (403?, _), (_, 1003): why = "Sarvam didn't accept the key, or it's out of credit."
                    case (_, 1008): why = "Sarvam closed the session after a minute without audio."
                    default:
                        // A dropped connection (the network changed, the Mac woke, the relay restarted): open it again
                        // and keep listening, leaving what runs and what's queued as it is (22 Dec: "Socket is not
                        // connected" ended Live, and the task with it). Several drops in a minute: it's really down.
                        let now = Date()
                        self.reconnects = self.reconnects.filter { now.timeIntervalSince($0) < 60 } + [now]
                        if self.reconnects.count <= 3 {
                            // Who closed it and why, when it was closed rather than lost: Murmur Cloud says
                            // ("sarvam closed", "idle"), and a lost connection has no code at all.
                            let reason = socket.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                            let closed = socket.closeCode.rawValue == 0 ? "no close code" : "closed with \(socket.closeCode.rawValue)"
                                + (reason.isEmpty ? "" : " “\(reason.prefix(60))”")
                            let answered = status.map { ", HTTP \($0)" } ?? ""
                            self.hooks?.log("live: Sarvam's connection dropped (\(error.localizedDescription); \(closed)\(answered)); reconnecting")
                            self.showReconnecting("Reconnecting…")
                            self.reopen(after: 0.5 * Double(self.reconnects.count))
                            return
                        }
                        why = "Sarvam's connection keeps dropping (\(error.localizedDescription)). Check the internet "
                            + "connection, then start Live again."
                    }
                    self.stop(why)
                }
            }
        }
    }

    private func handle(_ event: SarvamRealtimeEvent, times: (start: Double, end: Double)? = nil) {
        guard let hooks else { return }
        switch event {
        case .partial(let idx, let text):
            guard !text.isEmpty else { return }
            partials[idx] = text
            // Murmur is talking and hears itself: nothing to show or do, unless someone asks it to be quiet.
            if ownVoice.speaking {
                if ownVoice.asksForQuiet(text) {
                    hooks.log("live: quiet, asked for over Murmur's own voice")
                    hooks.hush()
                }
                return
            }
            // Listening selectively, words aren't shown until they're known to be for Murmur: a film's lines and other
            // people's talk used to scroll through the bar as "You: …". The orb still shows that it hears.
            let shown = !hooks.selective()
            if shown { hooks.status("You: \(text.suffix(80))") }
            if !working { hooks.phase(.hearing, shown ? String(text.suffix(90)) : "") }
            // Only on request: a partial is Sarvam's first guess ("हाथ घ" for what the final heard as "हाँ भेज"), and
            // running on it did the wrong thing. The final comes about a second after you stop.
            guard SarvamLive.actsOnPartials else { return }
            // Steady for a moment (a pause, the end of a phrase): a quick command runs now, before the final.
            steady?.cancel()
            steady = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard let self, !Task.isCancelled, self.isRunning, !self.working, self.ran[idx] == nil,
                      self.partials[idx] == text else { return }
                if await hooks.quick(text) {
                    self.ran[idx] = text
                    hooks.log("live: ran on the partial transcript: \(text)")
                }
            }
        case .final(let idx, let text):
            steady?.cancel()
            let partial = partials[idx]
            partials[idx] = nil
            let start = times?.start ?? began[idx].map { $0 - 0.4 }
            let end = times?.end ?? finished[idx] ?? tape.seconds - 0.6
            began[idx] = nil
            finished[idx] = nil
            guard !text.isEmpty else { return }
            hooks.log("live: heard: \(text)" + (partial.map { $0 == text ? "" : " (partial: \($0))" } ?? ""))
            if let done = ran[idx] {
                ran[idx] = nil
                // The quick command was the whole of it: nothing more to do.
                if SarvamRealtime.words(done) == SarvamRealtime.words(text)
                    || SarvamRealtime.words(partial ?? "") == SarvamRealtime.words(done) {
                    return
                }
            }
            // Said while Murmur was talking: its own voice, unless it's a stop, its name, or your voice by its print.
            var over = false
            if ownVoice.leaked(text, from: start, to: end) {
                hooks.log("live: that was Murmur's own voice, from what was taken for headphones")
                if !working { hooks.phase(.listening, "") }
                return
            }
            if ownVoice.covers(from: start, to: end) {
                let quiet = ownVoice.asksForQuiet(text)
                if quiet { hooks.hush() }
                if SarvamRealtime.isStop(LiveName.without(text)), quiet || !ownVoice.isEcho(text) {
                    if working { act(on: "stop", partial: nil) } else { hooks.phase(.listening, "") }
                    return
                }
                if !ownVoice.isEcho(text), hooks.setting(text, true) {
                    hooks.log("live: quiet from now on, asked for over Murmur's own voice")
                    return
                }
                let named = LiveName.addressed(text)
                guard !ownVoice.isEcho(text), named || (hooks.selective() && hooks.voice != nil) else {
                    hooks.log("live: that was Murmur's own voice")
                    if !working { hooks.phase(.listening, "") }
                    return
                }
                over = !named
            }
            guard hooks.selective() else {
                act(on: text, partial: partial)
                return
            }
            decide(text, over: over, partial: partial, sound: start.flatMap { tape.cut(from: $0, to: end) } ?? soundForTest)
        case .error(let code, let message, let fatal):
            hooks.log("live: Sarvam error \(code): \(message)")
            if fatal {
                // Murmur Cloud's own (the allowance, the 30-minute limit) are said as they are.
                let ours = viaCloud && ["allowance_used", "too_long"].contains(code)
                if viaCloud, code == "allowance_used" { hooks.cloudIsOut() }
                if preferOwnKey() { return }
                stop(ours ? message : code == "invalid_subscription_key" ? "Sarvam didn't accept the key." : "Sarvam: \(message)")
            }
        case .ended:
            if isRunning { stop("Sarvam ended the session.") }
        case .speechStart(let idx):
            began[idx] = tape.seconds
            if !working, !ownVoice.speaking { hooks.phase(.hearing, "") }
        case .speechEnd(let idx):
            finished[idx] = tape.seconds
        case .begun:
            break
        }
    }

    /// What's going on around a sentence: what the app knows, and what this session does.
    private func scene(_ hooks: Hooks) -> ListenScene {
        var scene = hooks.scene()
        scene.working = working
        scene.echoCancelled = echo?.cancelling ?? false
        scene.noisy = budget.noisy()
        scene.task = (goal ?? current ?? lastSaid?.text).map(SarvamRealtime.original)
        scene.sinceActed = lastSaid.map { Date().timeIntervalSince($0.at) }
        return scene
    }

    /// Listening selectively: a sentence goes through `ListenGate` with its voice and what's around it, and is acted
    /// on only when it was said to Murmur. A request in a voice Murmur knows, or by name, costs no time; a doubtful
    /// one waits about a second for a small model's word. Sentences keep the order they were said in.
    /// `over`: said while Murmur was talking, so only a voice it knows counts.
    private func decide(_ text: String, over: Bool = false, partial: String?, sound: [Float]?) {
        guard let hooks else { return }
        let request = SarvamRealtime.request(final: text, partial: partial)
        let named = LiveName.addressed(text)
        // "Pause" alone while something plays pauses it (a quick command), and isn't a stop for Murmur.
        let bare = named ? LiveName.without(text) : text
        let pausesMedia = SarvamRealtime.isBarePause(bare) && hooks.scene().mediaPlaying
        // "Murmur, stop" is a stop.
        let stop = SarvamRealtime.isStop(bare) && !pausesMedia
        // "Hmm", "I see": nothing to do in it whoever said it (the words alone say so).
        if !stop, SarvamRealtime.follow(text, sinceLast: nil) == .ignore, !LiveAnswerWords.isOkay(text),
           !(working && hooks.scene().asked != nil) {
            act(on: text, partial: partial)
            return
        }
        let asks = ListenGate.asks(request) || hooks.looksLikeCommand(request)
        // The voiceprint starts now, while the sentence before is still being decided. By name, and for a stop (too
        // short to rule a voice out by), nothing waits for one, unless Murmur is playing a recording to listen to it:
        // then whose voice it is decides.
        let hearing = hooks.scene().hearingMac
        var voice: Task<(who: VoiceMatch, alike: Float?), Never>?
        if hearing || (!named && !stop), let whose = hooks.voice, let sound {
            let speech = HeardAudio.speechSeconds(sound)
            voice = Task { @MainActor in
                await ListenGate.within(0.6) { @MainActor in await whose(sound, speech) } ?? (.unsure, nil)
            }
        }
        let stopsBefore = stops
        // A stop, and what's said by name, don't wait their turn behind a sentence still being decided.
        let jumps = stop || named
        let before = jumps ? nil : deciding
        let task = Task { @MainActor [weak self] in
            let whose = await voice?.value ?? (who: VoiceMatch.unsure, alike: nil)
            await before?.value
            guard let self, self.isRunning, !Task.isCancelled, let hooks = self.hooks else { return }
            if over, !whose.who.isTrusted {
                hooks.log("live: heard over Murmur's own voice, and not in a voice it knows; left")
                if !self.working { hooks.phase(.listening, "") }
                return
            }
            if !stop, self.stops != stopsBefore {
                hooks.log("live: \"\(text)\" was said before the stop; left")
                return
            }
            // What it is, as things stand now (the sentence before has been acted on by this point).
            let scene = self.scene(hooks)
            let kind: Heard.Kind = stop ? .stop
                : self.working && scene.asked != nil ? .reply
                : LiveAnswerWords.isOkay(text) ? .okay : .request
            let since = self.lastSaid.map { Date().timeIntervalSince($0.at) }
            let follow = SarvamRealtime.follow(text, sinceLast: self.working || !self.queue.isEmpty ? since : nil,
                                               last: self.lastSaid?.text ?? "")
            let continues = kind == .request && (follow == .join || follow == .replace
                || (self.working && (self.current.map { SarvamRealtime.relates(request, to: $0) } ?? false)))
            let heard = Heard(text: text, named: named, voice: whose.who, asks: asks, continues: continues, kind: kind)
            var verdict = ListenGate.decide(heard, scene)
            if case .ask(let why) = verdict {
                var answer: Bool?
                if self.budget.mayAsk() {
                    answer = await ListenGate.within(2.5) { @MainActor in await hooks.judge(heard, scene) } ?? nil
                    guard self.isRunning, !Task.isCancelled else { return }
                    if self.stops != stopsBefore {
                        hooks.log("live: \"\(text)\" was said before the stop; left")
                        return
                    }
                }
                switch answer {
                case true?: verdict = .act("meant for Murmur; asked because: \(why)")
                case false?: verdict = .ignore("not meant for Murmur; asked because: \(why)")
                case nil:
                    verdict = ListenGate.unanswered(heard, scene)
                        ? .act("no answer in time, taken as before; asked because: \(why)")
                        : .ignore("no answer in time, and other sound around; asked because: \(why)")
                }
            }
            let about = "voice \(whose.who)" + (whose.alike.map { String(format: " %.2f", $0) } ?? "")
                + (scene.macPlaying ? scene.echoCancelled ? ", Mac playing (taken out)" : ", Mac playing" : "")
                + (scene.onCall ? ", on a call" : "")
            switch verdict {
            case .act(let why):
                hooks.log("live: acting on \"\(text)\": \(why) (\(about))")
                if stop { self.stops += 1 }
                // "Murmur." alone: you have its ear, and nothing to do yet.
                let said = named ? LiveName.without(text) : text
                guard !SarvamRealtime.words(said).isEmpty else {
                    if !self.working { hooks.phase(.listening, "Yes?") }
                    return
                }
                self.act(on: said, partial: partial, media: pausesMedia)
            case .ignore(let why):
                hooks.log("live: let \"\(text)\" pass: \(why) (\(about))")
                self.budget.ignored()
                // Nothing is shown for what's let pass: it wasn't for Murmur, and the screen stays as it was.
                if !self.working { hooks.phase(.listening, "") }
            case .ask:
                break
            }
        }
        if !jumps { deciding = task }
    }

    /// What a sentence does: stop, answer the task that waits, close the answers, join or correct the request
    /// before, or start a request of its own.
    private func act(on text: String, partial: String?, media: Bool = false) {
        guard let hooks else { return }
        // "Ruk ja", "wait", "bas": stop now, and drop anything waiting. (`media`: a "pause" for what's playing.)
        if !media, SarvamRealtime.isStop(text) {
            queue = []
            hooks.hush()
            if working { hooks.cancel() }
            hooks.log("live: stopped by voice (\(text))")
            hooks.phase(.listening, "Stopped")
            return
        }
        // One of Murmur's own settings: it doesn't stop, or wait for, the task that runs.
        if hooks.setting(text, false) {
            hooks.log("live: \"\(text)\" is about Murmur's own settings")
            if !working { hooks.phase(.listening, "") }
            return
        }
        // The task is waiting for the user: this is their answer ("done", "the second account"), and it goes on.
        if working, hooks.reply(text) {
            hooks.log("live: \"\(text)\" answers the task that was waiting")
            lastSaid = (text, Date())
            hooks.phase(.working, "")
            return
        }
        // "Okay", "got it", "theek hai" while answers are up: they close, and that's all.
        if LiveAnswerWords.isOkay(text), hooks.okay() {
            hooks.log("live: answers closed (\(text))")
            if !working { hooks.phase(.listening, "") }
            return
        }
        let request = SarvamRealtime.request(final: text, partial: partial)
        let since = lastSaid.map { Date().timeIntervalSince($0.at) }
        let follow = SarvamRealtime.follow(text, sinceLast: working || !queue.isEmpty ? since : nil,
                                           last: lastSaid?.text ?? "")
        switch follow {
        case .ignore:
            hooks.log("live: nothing to do in \"\(text)\"")
            if !working { hooks.phase(.listening, "") }
            return
        case .join:
            // The rest of the sentence before: one request, started again with all of it.
            let joined = (lastSaid?.text ?? "") + " " + request
            hooks.log("live: joined to the request before: \(joined)")
            if !queue.isEmpty {
                queue[queue.count - 1] = joined
            } else {
                queue = [joined]
                if working { hooks.cancel() }
            }
            lastSaid = (joined, lastSaid?.at ?? Date())
        case .replace:
            hooks.log("live: a correction; the running request stops")
            queue = [request]
            if working { hooks.cancel() }
            lastSaid = (request, Date())
        case .queue, .stop, .ignore:
            if working, let running = current, SarvamRealtime.relates(request, to: running) {
                // About what's running already: it gets the words and goes on (no stop, no new session).
                hooks.log("live: \"\(request)\" goes to the running task")
                lastSaid = (request, Date())
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if await hooks.steer(request) { return }
                    // It couldn't take them: the old way, this first and then the one it interrupted.
                    if self.working, self.current != nil {
                        self.queue = [request, SarvamRealtime.resume(self.goal ?? running)] + self.queue
                        hooks.cancel()
                    } else {
                        self.queue.append(request)
                    }
                    self.drain()
                }
                return
            }
            if working, !SarvamRealtime.asksForSomething(request) {
                // Not a request by the look of it: the task goes on, and this waits its turn.
                hooks.log("live: \"\(request)\" isn't a request; the task goes on first")
                queue.append(request)
                queue = queue.suffix(3).map { $0 }
                lastSaid = (request, Date())
                return
            }
            if working, let running = goal ?? current {
                // The new request first, then the one it interrupted carries on (18 Dec: "pause the YouTube" while
                // the LinkedIn stats were being read).
                hooks.log("live: \"\(request)\" first, then back to \"\(SarvamRealtime.original(running))\"")
                let resume = SarvamRealtime.resume(running)
                // One way back to each task, and no more than two waiting: a chain of interruptions replayed
                // tasks that were long done.
                queue = ([request, resume] + queue.filter {
                    SarvamRealtime.original($0) != SarvamRealtime.original(running)
                }).prefix(3).map { $0 }
                hooks.cancel()
            } else {
                queue.append(request)
            }
            lastSaid = (request, Date())
        }
        hooks.phase(.thinking, text)
        drain()
    }

    /// Tests: a session with no microphone and no socket. `hear` gives it what Sarvam would have sent.
    func startForTest(hooks: Hooks) {
        stop(nil)
        self.hooks = hooks
        isRunning = true
        partials = [:]
        ran = [:]
        queue = []
        began = [:]
        finished = [:]
        deciding = nil
        stops = 0
        budget = ListenBudget()
        ownVoice = OwnVoice()
        tape.restart()
    }

    func hear(_ event: SarvamRealtimeEvent) { handle(event) }

    /// Tests: the sound every sentence is taken to have been said in (there's no tape without a microphone).
    var soundForTest: [Float]?
    /// Tests: this many seconds of silence went by.
    func passForTest(_ seconds: Double) { tape.append(Data(count: Int(seconds * Double(HeardAudio.rate)) * 2)) }

    /// The task put aside for the request running now, as it was asked; nil when there's none.
    public var putAside: String? {
        queue.first { $0.hasPrefix(SarvamRealtime.resumePrefix) }.map(SarvamRealtime.original)
    }

    /// The request running now carries the task put aside for it to its end too: it isn't taken up again after (22 Dec:
    /// the same answer came twice).
    public func putAsideIsCovered() {
        guard let aside = putAside else { return }
        queue.removeAll { $0.hasPrefix(SarvamRealtime.resumePrefix) && SarvamRealtime.original($0) == aside }
        // Interrupted again, it's the task that comes back, not the remark about it.
        goal = aside
        hooks?.log("live: this one finishes \"\(aside.prefix(80))\" too")
    }

    /// Something said as the task was finishing, which it didn't take in: the next thing done.
    public func doNext(_ request: String) {
        guard isRunning else { return }
        hooks?.log("live: \"\(request)\" came as the task ended; doing it now")
        queue.insert(request, at: 0)
    }

    /// One command at a time, in the order they were said.
    private func drain() {
        guard !working, isRunning, !queue.isEmpty, let hooks else { return }
        let next = queue.removeFirst()
        working = true
        current = next
        goal = nil
        Task { @MainActor [weak self] in
            await hooks.command(next)  // quick commands first there too, then the brain
            guard let self else { return }
            self.working = false
            self.current = nil
            self.goal = nil
            if self.isRunning {
                hooks.status("Live: Sarvam is listening · Esc twice stops")
                hooks.phase(.listening, "")
            }
            self.drain()
        }
    }
}
#endif
