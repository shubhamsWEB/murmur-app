import AVFoundation
import AgentKit
import MurmurObjC
import MurmurVoice

/// Murmur says its answers aloud. English in its own voice, on this Mac (`EnglishVoice`); Hindi, Hinglish and other
/// Indian languages in Sarvam's voice with your Sarvam key, else the Mac's own voice for the language.
@MainActor
public final class SpokenAnswers {
    public static let shared = SpokenAnswers()

    /// When answers are spoken.
    public enum When: String, CaseIterable, Sendable {
        case never, live, always
    }

    public static var when: When {
        get { When(rawValue: UserDefaults.standard.string(forKey: "speakAnswers") ?? "") ?? .live }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "speakAnswers") }
    }

    /// 0.8 to 1.3; 1 is the voice's own pace.
    public static var pace: Double {
        get { UserDefaults.standard.object(forKey: "speakingPace") as? Double ?? 1 }
        set { UserDefaults.standard.set(newValue, forKey: "speakingPace") }
    }

    var log: (String) -> Void = { _ in }
    /// Sound starts (with the words that are said) and ends: Live's microphone has to know.
    var began: (String) -> Void = { _ in }
    var ended: () -> Void = {}

    public private(set) var isSpeaking = false
    private var job: Job?

    /// Loads the English voice ahead of the first answer.
    public func prepare() {
        guard Self.when != .never else { return }
        Task.detached(priority: .utility) { _ = try? Self.english() }
    }

    static func together(_ written: String, _ ending: String) -> String { SpokenText.together(written, ending) }

    /// Says an answer, all of it.
    /// `staysHere`: it came from Murmur's memory, so it's never sent to Sarvam's voice.
    public func say(_ answer: String, staysHere: Bool = false) {
        stop()
        guard let line = SpokenText.line(for: answer) else { return }
        let job = Job(aloud: MacSound.throughSpeakers), pace = Self.pace, asked = Date()
        self.job = job
        let first: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in
                guard let self, self.job === job, !job.cancelled else { return }
                self.isSpeaking = true
                self.log(String(format: "voice: speaking %d characters in %@%@, %.2f s after the answer", line.text.count, line.language,
                                line.shortened ? " (the first of more)" : "", Date().timeIntervalSince(asked)))
                self.began(line.text)
            }
        }
        let over: @Sendable (String?) -> Void = { [weak self] problem in
            Task { @MainActor in
                guard let self else { return }
                if let problem { self.log("voice: \(problem)") }
                if self.job === job {
                    self.log(String(format: "voice: ended, %.1f s after the answer", Date().timeIntervalSince(asked)))
                    self.finish()
                }
            }
        }
        Task.detached(priority: .userInitiated) {
            do {
                if line.language == "en" {
                    let player = try Player(rate: EnglishVoice.rate, aloud: job.aloud, started: first)
                    job.player = player
                    try Self.english().speak(line.text, speed: Float(pace)) { samples in
                        guard !job.cancelled else { return false }
                        player.play(samples)
                        // Made much faster than it's said: a long answer isn't made whole for someone who stops it.
                        while player.ahead > 20, !job.cancelled { Thread.sleep(forTimeInterval: 0.2) }
                        return !job.cancelled
                    }
                    player.end { over(nil) }
                } else {
                    try await Self.indian(line.text, line.language, pace: pace, staysHere: staysHere, job: job, first: first, over: over)
                }
            } catch {
                job.player?.stop()
                over(job.cancelled ? nil : "couldn't speak: \(error.localizedDescription)")
            }
        }
    }

    /// Not while an app is on a call: whoever's on it would hear Murmur.
    public static var onACall: Bool { MicUsers.meeting() != nil }

    /// Quiet, at once.
    public func stop() {
        guard let job else { return }
        if isSpeaking { log("voice: stopped") }
        job.cancel()
        finish()
    }

    private func finish() {
        job = nil
        guard isSpeaking else { return }
        isSpeaking = false
        ended()
    }

    // MARK: Voices

    private nonisolated static let lock = NSLock()
    private nonisolated(unsafe) static var opened: EnglishVoice?

    nonisolated static func english() throws -> EnglishVoice {
        try lock.withLock {
            if let opened { return opened }
            guard let folder = Bundle.main.resourceURL?.appendingPathComponent("Voice") else { throw SpeakingError.file("Resources/Voice is missing") }
            let voice = try EnglishVoice(folder: folder, unpack: { try Gzip.unpack($0) })
            opened = voice
            return voice
        }
    }

    /// An Indian language: Sarvam's voice with your key, else the best voice this Mac has for it.
    private nonisolated static func indian(_ text: String, _ language: String, pace: Double, staysHere: Bool, job: Job,
                                           first: @escaping @Sendable () -> Void, over: @escaping @Sendable (String?) -> Void) async throws {
        if !staysHere, let key = Keychain.get(SarvamTranscriber.keyAccount), !key.isEmpty {
            let player = try Player(rate: SarvamVoice.rate, aloud: job.aloud, started: first)
            job.player = player
            do {
                for part in SpokenText.parts(text) where !job.cancelled {
                    try await SarvamVoice.speak(part, language: language, pace: pace, key: key) { samples in
                        guard !job.cancelled else { return false }
                        player.play(samples)
                        return true
                    }
                }
                return player.end { over(nil) }
            } catch {
                let why = error.localizedDescription
                // Cut off halfway: what was said was said. Nothing yet: the Mac's voice says it.
                if player.wasHeard || job.cancelled { return player.end { over(job.cancelled ? nil : "cut off: \(why)") } }
                player.stop()
                Task { @MainActor in shared.log("voice: \(why); using this Mac's voice") }
            }
        }
        let samples = try await InterpreterVoice.mac(text, language: language)
        guard !job.cancelled else { return }
        let player = try Player(rate: 16_000, aloud: job.aloud, started: first)
        job.player = player
        player.play(samples)
        player.end { over(nil) }
    }

    /// One answer being said.
    private final class Job: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        private var playing: Player?
        /// It's heard through speakers, not headphones.
        let aloud: Bool

        init(aloud: Bool) { self.aloud = aloud }

        var cancelled: Bool { lock.withLock { stopped } }
        var player: Player? {
            get { lock.withLock { playing } }
            set {
                let late = lock.withLock { () -> Bool in playing = newValue; return stopped }
                if late { newValue?.stop() }
            }
        }
        func cancel() {
            let player = lock.withLock { () -> Player? in stopped = true; return playing }
            player?.stop()
        }
    }

    /// Plays samples as they're made.
    private final class Player: @unchecked Sendable {
        private let engine = AVAudioEngine(), node = AVAudioPlayerNode(), format: AVAudioFormat
        private let lock = NSLock(), started: @Sendable () -> Void
        private var hasStarted = false, stopped = false, seconds = 0.0, since = Date(), finished: (() -> Void)?
        private var watch: NSObjectProtocol?
        private let aloud: Bool
        /// All of it so far, to go on with after the sound's device changed.
        private var sound: [Float] = []

        init(rate: Double, aloud: Bool, started: @escaping @Sendable () -> Void) throws {
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false) else {
                throw SpeakingError.text("no sound format")
            }
            self.format = format
            self.started = started
            self.aloud = aloud
            var failed: Error?
            // AVAudioEngine raises an Objective-C exception when there's nothing to play through.
            let exception = MurmurCatchException { [engine, node] in
                engine.attach(node)
                engine.connect(node, to: engine.mainMixerNode, format: format)
                engine.prepare()
                do { try engine.start() } catch { failed = error }
                if failed == nil { node.play() }
            }
            if let failed { throw failed }
            if let exception { throw SpeakingError.text(exception.reason ?? "the sound didn't start") }
            // The device changed (a headset going back from its microphone's mode to music's, other speakers): the
            // engine stops itself.
            watch = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
                Task { @MainActor in self?.deviceChanged() }
            }
        }

        /// Goes on from where it was, unless the headphones came off: then it isn't said to the whole room.
        @MainActor private func deviceChanged() {
            if MacSound.throughSpeakers, !aloud {
                SpokenAnswers.shared.log("voice: stopped, the headphones are off")
                return stop()
            }
            let left = lock.withLock { () -> [Float]? in
                guard !stopped else { return nil }
                guard hasStarted else { return [] }
                let heard = min(sound.count, max(0, Int(Date().timeIntervalSince(since) * format.sampleRate)))
                return Array(sound[heard...])
            }
            guard let left else { return }
            var failed = false
            let exception = MurmurCatchException { [engine, node, format] in
                node.stop()
                engine.connect(node, to: engine.mainMixerNode, format: format)
                do { try engine.start() } catch { failed = true }
                if !failed { node.play() }
            }
            SpokenAnswers.shared.log("voice: the sound's device changed: \(failed || exception != nil ? "it can't go on" : "it goes on")")
            if failed || exception != nil { return stop() }
            schedule(left)
        }

        private func schedule(_ samples: [Float]) {
            guard !samples.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            _ = MurmurCatchException { [node] in node.scheduleBuffer(buffer) }
        }

        deinit { if let watch { NotificationCenter.default.removeObserver(watch) } }

        func play(_ samples: [Float]) {
            guard !samples.isEmpty else { return }
            let begins = lock.withLock { () -> Bool? in
                if stopped { return nil }
                defer { hasStarted = true }
                if !hasStarted { since = Date() }
                seconds += Double(samples.count) / format.sampleRate
                sound += samples
                return !hasStarted
            }
            guard let begins else { return }
            schedule(samples)
            if begins { started() }
        }

        /// Seconds handed over and not heard yet.
        var ahead: Double { lock.withLock { stopped || !hasStarted ? 0 : seconds - Date().timeIntervalSince(since) } }
        var wasHeard: Bool { lock.withLock { hasStarted } }

        /// All of it has been handed over: `then` when it's been heard.
        func end(_ then: @escaping @Sendable () -> Void) {
            let left = lock.withLock { () -> Double in
                finished = then
                return stopped ? 0 : max(0, seconds - Date().timeIntervalSince(since)) + 0.15
            }
            // By the clock, not the engine's word: one that stopped by itself would never say it's done.
            DispatchQueue.global().asyncAfter(deadline: .now() + left) { self.stop() }
        }

        func stop() {
            let (first, then) = lock.withLock { () -> (Bool, (() -> Void)?) in
                defer { stopped = true; finished = nil }
                return (!stopped, finished)
            }
            if first { _ = MurmurCatchException { [engine, node] in node.stop(); engine.stop() } }
            then?()
        }
    }
}

/// Sarvam's voice (Bulbul) for answers, with your Sarvam key. The sound comes as it's made, so it's heard from the
/// first piece on. Hindi in English letters goes as it is: Bulbul v3 reads it as well as Devanagari (29 Dec 2026).
enum SarvamVoice {
    static let rate = 24_000.0

    static func speak(_ text: String, language: String, pace: Double, key: String, hear: ([Float]) -> Bool) async throws {
        var request = URLRequest(url: URL(string: "https://api.sarvam.ai/text-to-speech/stream")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue(key, forHTTPHeaderField: "api-subscription-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // The voice picked for the language in the interpreter, when it's one of Sarvam's (a Mac voice's name has dots).
        let speaker = InterpreterVoice.remembered(language).flatMap { $0.contains(".") ? nil : $0 } ?? "priya"
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "text": text, "language_code": MeetingLanguage.sarvamCode(language) ?? "hi-IN", "model": "bulbul:v3",
            "speaker": speaker, "pace": min(max(pace, 0.5), 2),
            "speech_sample_rate": Int(rate), "output_audio_codec": "linear16", "enable_preprocessing": true,
        ] as [String: Any])
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw InterpreterVoice.Problem.refused("Sarvam's voice answered \(status)") }
        var sound = SoundPieces(rate: rate)
        for try await byte in bytes {
            if let piece = sound.add(byte), !hear(piece) { return }
        }
        if let rest = sound.rest() { _ = hear(rest) }
        guard sound.any else { throw InterpreterVoice.Problem.refused("Sarvam's voice sent no sound") }
    }
}

/// 16-bit sound arriving byte by byte, as pieces to play: the first a little longer, so the next is there in time.
struct SoundPieces {
    private let first: Int, then: Int
    private var bytes: [UInt8] = [], looked = false
    private(set) var any = false

    init(rate: Double) {
        first = Int(rate * 0.25) * 2
        then = Int(rate * 0.1) * 2
    }

    mutating func add(_ byte: UInt8) -> [Float]? {
        bytes.append(byte)
        return bytes.count >= (any ? then : first) ? take() : nil
    }

    mutating func rest() -> [Float]? { bytes.count >= 2 ? take() : nil }

    private mutating func take() -> [Float]? {
        // A WAV's header, should there be one, is no sound.
        if !looked {
            looked = true
            if bytes.starts(with: Array("RIFF".utf8)), bytes.count > 44 { bytes.removeFirst(44) }
        }
        let count = bytes.count / 2
        guard count > 0 else { return nil }
        let out = (0..<count).map { Float(Int16(bitPattern: UInt16(bytes[$0 * 2]) | UInt16(bytes[$0 * 2 + 1]) << 8)) / 32_768 }
        bytes.removeFirst(count * 2)
        any = true
        return out
    }
}
