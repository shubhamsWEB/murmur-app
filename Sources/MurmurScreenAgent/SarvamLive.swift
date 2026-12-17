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

    /// "No, sorry, …", "actually …", "instead …", "nahi …": a correction of what's running.
    public static func isCorrection(_ text: String) -> Bool {
        let first = words(text).prefix(2)
        return first.contains { ["no", "nope", "sorry", "actually", "instead", "nahi", "nahin", "galat", "wrong"].contains($0) }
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
        if said.allSatisfy({ fillers.contains($0) }) { return .ignore }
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

    /// "Wait wait", "ruk ja bhaai", "rok", "bas karo", "stop it": the user wants it to stop, now.
    public static func isStop(_ text: String) -> Bool {
        let said = words(text)
        guard !said.isEmpty, said.count <= 5 else { return false }
        return said.contains { stopWords.contains($0) }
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
        /// Where the session is (the bar at the top of the screen), with a line to show.
        public var phase: (LivePhase, String) -> Void = { _, _ in }
        /// How loud the microphone is, 0 to 1.
        public var level: (Float) -> Void = { _ in }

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
    /// The last request said, and when it was first said (fragments joined to it keep that time).
    private var lastSaid: (text: String, at: Date)?

    public init() {}

    /// Start listening with `key` (Murmur's Sarvam key). `language`: Sarvam's language code.
    /// Through Murmur Cloud rather than to Sarvam with a key (its errors read differently).
    private var viaCloud = false

    /// `key`: your Sarvam key; `cloud`: Murmur Cloud's address and your sign-in, used instead when given.
    public func start(key: String, cloud: (base: URL, token: String)? = nil, language: String = "hi-IN", hooks: Hooks) {
        stop(nil)
        guard MicStreamer.permission == .authorized else {
            hooks.ended("Live mode needs the microphone: allow Murmur in System Settings > Privacy & Security.")
            return
        }
        self.hooks = hooks
        // 800 ms of silence ends what you said: a shorter pause mid-sentence split one request into two.
        var req: URLRequest
        if let cloud {
            req = URLRequest(url: SarvamRealtime.cloudURL(base: cloud.base, language: language, silenceMs: 800))
            req.setValue("Bearer \(cloud.token)", forHTTPHeaderField: "Authorization")
        } else {
            req = URLRequest(url: SarvamRealtime.url(language: language, silenceMs: 800))
            req.setValue(key, forHTTPHeaderField: SarvamRealtime.keyHeader)
        }
        viaCloud = cloud != nil
        let session = URLSession(configuration: .ephemeral)
        let socket = session.webSocketTask(with: req)
        self.session = session
        self.socket = socket
        isRunning = true
        partials = [:]
        ran = [:]
        queue = []
        socket.resume()
        receive(socket)
        let mic = MicStreamer()
        let level = hooks.level
        mic.onLevel = { value in Task { @MainActor in level(Float(value)) } }
        mic.onChunk = { [weak socket] chunk in
            guard let socket else { return }
            let message = SarvamRealtime.audioMessage(SarvamRealtime.resample24to16(chunk))
            socket.send(.string(message)) { _ in }
        }
        do {
            try mic.start()
            self.mic = mic
            hooks.log("live: Sarvam listening (\(language), saaras:v4)")
            hooks.status("Live: Sarvam is listening · Esc twice stops")
            hooks.phase(.listening, "")
        } catch {
            hooks.log("live: can't start the microphone: \(error)")
            stop("Live mode can't start the microphone.")
        }
    }

    /// End the session; `message` is what to tell the user (nil: they ended it).
    public func stop(_ message: String?) {
        guard isRunning else { return }
        isRunning = false
        steady?.cancel()
        steady = nil
        mic?.stop()
        mic = nil
        socket?.send(.string(SarvamRealtime.endMessage)) { _ in }
        socket?.cancel(with: .normalClosure, reason: nil)
        session?.finishTasksAndInvalidate()
        socket = nil
        session = nil
        queue = []
        let hooks = self.hooks
        self.hooks = nil
        if working { hooks?.cancel() }  // the stop button and Esc twice end the command that's running too
        hooks?.log("live: Sarvam ended\(message.map { ": \($0)" } ?? "")")
        hooks?.ended(message)
    }

    private func receive(_ socket: URLSessionWebSocketTask) {
        socket.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.socket === socket, self.isRunning else { return }
                switch result {
                case .success(.string(let text)):
                    if let event = SarvamRealtime.parse(text) { self.handle(event) }
                    self.receive(socket)
                case .success:
                    self.receive(socket)
                case .failure(let error):
                    let status = (socket.response as? HTTPURLResponse)?.statusCode
                    let why: String
                    switch (status, socket.closeCode.rawValue) {
                    case (401?, _) where self.viaCloud: why = "Sign in to Murmur Cloud again (Settings → Murmur Cloud)."
                    case (402?, _) where self.viaCloud: why = "Your free Murmur Cloud allowance for this month is used up."
                    case (429?, _) where self.viaCloud: why = "Live mode was started too many times this hour. Wait a little and try again."
                    case (503?, _) where self.viaCloud: why = "Murmur Cloud has reached today's limit for everyone. It's back tomorrow."
                    case (_, 1008) where self.viaCloud: why = "Murmur Cloud ended Live mode (allowance or 30-minute limit)."
                    case (401?, _), (403?, _), (_, 1003): why = "Sarvam didn't accept the key, or it's out of credit."
                    case (_, 1008): why = "Sarvam closed the session after a minute without audio."
                    default: why = "Sarvam's connection closed: \(error.localizedDescription)"
                    }
                    self.stop(why)
                }
            }
        }
    }

    private func handle(_ event: SarvamRealtimeEvent) {
        guard let hooks else { return }
        switch event {
        case .partial(let idx, let text):
            guard !text.isEmpty else { return }
            partials[idx] = text
            hooks.status("You: \(text.suffix(80))")
            if !working { hooks.phase(.hearing, String(text.suffix(90))) }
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
            // "Ruk ja", "wait", "bas": stop now, and drop anything waiting.
            if SarvamRealtime.isStop(text) {
                queue = []
                if working { hooks.cancel() }
                hooks.log("live: stopped by voice (\(text))")
                hooks.phase(.listening, "Stopped")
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
                if working { hooks.log("live: queued after the running request") }
                queue.append(request)
                lastSaid = (request, Date())
            }
            if !working { hooks.phase(.thinking, text) }
            drain()
        case .error(let code, let message, let fatal):
            hooks.log("live: Sarvam error \(code): \(message)")
            if fatal {
                // Murmur Cloud's own (the allowance, the 30-minute limit) are said as they are.
                let ours = viaCloud && ["allowance_used", "too_long"].contains(code)
                stop(ours ? message : code == "invalid_subscription_key" ? "Sarvam didn't accept the key." : "Sarvam: \(message)")
            }
        case .ended:
            if isRunning { stop("Sarvam ended the session.") }
        case .speechStart:
            if !working { hooks.phase(.hearing, "") }
        case .begun, .speechEnd:
            break
        }
    }

    /// One command at a time, in the order they were said.
    private func drain() {
        guard !working, isRunning, !queue.isEmpty, let hooks else { return }
        let next = queue.removeFirst()
        working = true
        Task { @MainActor [weak self] in
            await hooks.command(next)  // quick commands first there too, then the brain
            guard let self else { return }
            self.working = false
            if self.isRunning {
                hooks.status("Live: Sarvam is listening · Esc twice stops")
                hooks.phase(.listening, "")
            }
            self.drain()
        }
    }
}
#endif
