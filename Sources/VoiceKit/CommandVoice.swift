import AgentKit
import FluidAudio
import Foundation
import StarlingBrain
import MurmurScreenAgent

// A command spoken with the new agent brain on: the brain's voice pipeline listens while the command key is held,
// transcribes as you speak, and starts the command as soon as the words so far already make a complete request
// (on_intent), before the key comes up. The final transcript then corrects it (on_final, `MacScreenAgent.update`).
//
// Here are the adapters from Murmur to the pipeline: the recording as its Microphone, Murmur's speech engines
// (Parakeet, Whisper for Hinglish, Sarvam with your key or Murmur Cloud) and OpenAI's as its STT, Murmur's Parakeet as
// its LocalSpeechEngine, and the command key as the answer to "is this addressed to the assistant?". Plain dictation
// never comes here.

enum CommandVoiceAudio {
    /// Mono samples as 16-bit little-endian PCM.
    static func pcm16(_ samples: [Float]) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(samples.count * 2)
        for s in samples {
            let v = Int16((max(-1, min(1, s)) * 32767).rounded())
            out.append(UInt8(truncatingIfNeeded: v))
            out.append(UInt8(truncatingIfNeeded: v >> 8))
        }
        return out
    }

    /// 16-bit little-endian PCM as mono samples (an odd last byte is dropped).
    static func floats(_ pcm: [UInt8]) -> [Float] {
        var out = [Float]()
        out.reserveCapacity(pcm.count / 2)
        var i = 0
        while i + 1 < pcm.count {
            out.append(Float(Int16(bitPattern: UInt16(pcm[i]) | UInt16(pcm[i + 1]) << 8)) / 32768)
            i += 2
        }
        return out
    }

    /// PCM at `rate` as 16 kHz samples, as dictation resamples.
    static func samples16k(_ pcm: [UInt8], _ rate: Int) -> [Float] {
        let raw = floats(pcm)
        if rate == 16_000 || raw.isEmpty { return raw }
        return (try? AudioConverter().resample(raw, from: Double(rate))) ?? []
    }
}

// MARK: Speech to text

/// Murmur's dictation engine as the brain's STT: the model chosen for dictation (Parakeet, Whisper for Hinglish, or
/// Sarvam: your key, or Murmur Cloud's free plan), leveled as dictation levels it.
final class DictationSTT: StarlingBrain.STT, @unchecked Sendable {
    let transcriber: SpeechTranscriber
    let vocabulary: [String]

    init(_ transcriber: SpeechTranscriber, vocabulary: [String]) {
        self.transcriber = transcriber
        self.vocabulary = vocabulary
    }

    var name: String { "murmur:\(transcriber.model.short)" }
    var keyMissing: Bool { transcriber.model == .sarvam && !SarvamTranscriber.hasAccess(cloud: true) }
    /// Each transcription is an upload (Sarvam, Murmur Cloud).
    var online: Bool { !transcriber.model.isLocal }

    func transcribe(_ pcm: [UInt8], _ rate: Int) async throws -> String {
        let samples = CommandVoiceAudio.samples16k(pcm, rate)
        guard samples.count >= 1_600 else { return "" }  // under a tenth of a second
        return try await transcriber.transcribe(AudioLevel.normalize(samples, maxGainDB: 30).samples,
                                                vocabulary: vocabulary)
    }
}

/// OpenAI's speech to text (your OpenAI key), as meeting notes use it.
final class OpenAISTT: StarlingBrain.STT, @unchecked Sendable {
    var name: String { "openai:\(OpenAITranscriber.model)" }
    var keyMissing: Bool { !OpenAITranscriber.hasKey }

    func transcribe(_ pcm: [UInt8], _ rate: Int) async throws -> String {
        let samples = CommandVoiceAudio.samples16k(pcm, rate)
        guard samples.count >= 1_600 else { return "" }
        return try await OpenAITranscriber.transcribe(samples)
    }
}

// MARK: Local models

/// Murmur's Parakeet for the brain's local speech models: "parakeet:v3" is Murmur's multilingual model, "parakeet:v2"
/// its English one, where Murmur keeps them (the brain's `folder` is not used). The brain still checks its own model
/// files before it loads one (`STAudioLocalSpeech.problem`), so this answers only once those are there; spoken
/// commands use `DictationSTT` instead. The brain's local models are synchronous, Murmur's are not: each call waits on
/// a semaphore, on the brain's detached task.
final class MurmurSpeechEngine: StarlingBrain.LocalSpeechEngine, @unchecked Sendable {
    func load(_ spec: String, folder: URL) throws -> StarlingBrain.LoadedModel {
        switch spec {
        case "parakeet:v3": return MurmurLoadedModel(spec, SpeechTranscriber(model: .multilingual))
        case "parakeet:v2": return MurmurLoadedModel(spec, SpeechTranscriber(model: .english))
        default: throw STAudioLocalSpeech.error("\(spec) is not one of Murmur's speech models")
        }
    }
}

final class MurmurLoadedModel: StarlingBrain.LoadedModel, @unchecked Sendable {
    let spec: String
    let transcriber: SpeechTranscriber

    init(_ spec: String, _ transcriber: SpeechTranscriber) {
        self.spec = spec
        self.transcriber = transcriber
    }

    func transcribe(_ pcm: [UInt8], _ rate: Int, language: String?) throws -> String {
        final class Outcome: @unchecked Sendable { var value: Result<String, Error> = .success("") }
        let outcome = Outcome()
        let done = DispatchSemaphore(value: 0)
        let samples = CommandVoiceAudio.samples16k(pcm, rate)
        let transcriber = transcriber
        Task.detached {
            do { outcome.value = .success(try await transcriber.transcribe(samples)) } catch { outcome.value = .failure(error) }
            done.signal()
        }
        done.wait()
        return try outcome.value.get()
    }
}

// MARK: Deciding

/// The pipeline's questions with the command key held: it is addressed to the assistant (the key says so), and whether
/// the words so far already make a complete request goes to the commands' model (`inner`). Without one it is never
/// complete early, so the command starts on the final transcript. Keys are set before each call, as the screen agent
/// sets them.
final class CommandKeyDecider: StarlingBrain.Decider, @unchecked Sendable {
    let inner: (any StarlingBrain.Decider)?
    let keys: @Sendable (String) -> String?

    init(inner: (any StarlingBrain.Decider)?, keys: @escaping @Sendable (String) -> String?) {
        self.inner = inner
        self.keys = keys
    }

    var name: String { "command-key" }

    func decide(_ questions: [StarlingBrain.Question], text: String, images: [StarlingBrain.Frame],
                state: STPyJSON?) async throws -> [StarlingBrain.Answer]
    {
        var answers: [StarlingBrain.Answer] = []
        var rest: [StarlingBrain.Question] = []
        for q in questions {
            if q.name == "addressed_to_agent" {
                answers.append(StarlingBrain.Answer(q.name, q.kind, probability: 1.0, backend: name))
            } else {
                rest.append(q)
            }
        }
        if rest.isEmpty { return answers }
        if let inner {
            ScreenAgentBrain.useKeys(keys)
            answers += try await inner.decide(rest, text: text, images: images, state: state)
        } else {
            answers += rest.map { StarlingBrain.Answer($0.name, $0.kind, probability: 0.0, backend: name) }
        }
        return answers
    }

    /// The commands' model (structured answers over the provider the task will use; never Murmur Cloud), or nil.
    static func forCommands(_ model: ScreenAgentModel?, keys: @escaping @Sendable (String) -> String?) -> CommandKeyDecider {
        let inner = model.flatMap { try? STDecide.getDecider("structured:\($0.spec)", ScreenAgentBrain.config(for: $0)) }
        return CommandKeyDecider(inner: inner, keys: keys)
    }
}

// MARK: The microphone

/// The dictation's recording as the pipeline's microphone: `push` gets the recording's samples as they come
/// (`MicRecorder.listen`), the pipeline gets PCM16 blocks of the size it asked for at the recording's own rate (it is
/// started with that rate). What came before `start` is kept for it. `finish` sends the rest and ends the stream, as
/// the key coming up does.
final class LiveMic: StarlingBrain.Microphone, StarlingBrain.MicrophoneStream, @unchecked Sendable {
    private let lock = NSLock()
    private var sink: (@Sendable ([UInt8]) -> Void)?
    private var block = 0
    private var pending: [UInt8] = []
    private var closed = false
    /// Called once, after the last block (the stream's end).
    var onEnd: (@Sendable () -> Void)?

    func start(rate: Int, blocksize: Int, sink: @escaping @Sendable ([UInt8]) -> Void) throws -> any StarlingBrain.MicrophoneStream {
        let blocks: [[UInt8]] = try lock.withLock {
            if closed { throw STAudioLocalSpeech.error("the recording has ended") }
            block = max(1, blocksize) * 2
            self.sink = sink
            return take(all: false)
        }
        blocks.forEach(sink)
        return self
    }

    func push(_ mono: [Float]) {
        let (blocks, sink): ([[UInt8]], (@Sendable ([UInt8]) -> Void)?) = lock.withLock {
            if closed { return ([], nil) }
            pending += CommandVoiceAudio.pcm16(mono)
            return (take(all: false), self.sink)
        }
        if let sink { blocks.forEach(sink) }
    }

    func finish() {
        let (blocks, sink, end): ([[UInt8]], (@Sendable ([UInt8]) -> Void)?, (@Sendable () -> Void)?) = lock.withLock {
            if closed { return ([], nil, nil) }
            let blocks = take(all: true)
            closed = true
            let s = self.sink
            self.sink = nil
            return (blocks, s, onEnd)
        }
        if let sink { blocks.forEach(sink) }
        end?()
    }

    func stop() { finish() }

    /// The whole blocks pending (and the rest, with `all`); under the lock.
    private func take(all: Bool) -> [[UInt8]] {
        guard block > 0, sink != nil else { return [] }
        var out: [[UInt8]] = []
        while pending.count >= block || (all && !pending.isEmpty) {
            let n = min(block, pending.count)
            out.append(Array(pending[..<n]))
            pending.removeFirst(n)
        }
        return out
    }
}

// MARK: One spoken command

/// Seconds of sound fed to the pipeline.
final class AudioClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds = 0.0
    var now: Double { lock.withLock { seconds } }
    func advance(_ s: Double) { lock.withLock { seconds += s } }
}

/// The pipeline for one press of the command key. `listen` gets the recording; `finish` when the key comes up.
final class CommandVoice: @unchecked Sendable {
    /// The request so far: `start` once (the first complete request, early or final), then `update` with the whole
    /// request as it grows (a later utterance in the same press, or the final transcript).
    enum Heard {
        case start(String)
        case update(String)
    }

    struct Ended {
        /// A request was handed on (the command was started).
        var started: Bool
        var events: [VoiceEvent]
        var sttFailures: [String]
    }

    private static let blockMs = 100
    private let mic = LiveMic()
    private let pipeline: VoicePipeline
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var finals: [String] = []
    private var started = false
    private var handed: String?
    private var cancelled = false

    /// `heard` runs on the main actor and must not wait for the command: the pipeline waits for it.
    init(stt: any StarlingBrain.STT, online: Bool, decider: any StarlingBrain.Decider, heard: @escaping @MainActor (Heard) -> Void,
         log: @escaping @Sendable (String) -> Void)
    {
        pipeline = VoicePipeline(stt, decider, partialEverySeconds: online ? 2.0 : 1.0, early: true)
        // The pipeline's clock is the sound it has been given (a block per VAD feed): "a partial every second" is a
        // second of speech, however busy the Mac is.
        let clock = AudioClock()
        pipeline.monotonic = { clock.now }
        pipeline.vadObserver = { _ in clock.advance(Double(Self.blockMs) / 1000) }
        let hand: @Sendable (String, Bool) async -> Void = { [weak self] text, isFinal in
            guard let self else { return }
            let next: Heard? = self.lock.withLock {
                if self.cancelled { return nil }
                let request = (self.finals + [text]).joined(separator: " ")
                if isFinal { self.finals.append(text) }
                // The final of an utterance nothing acted on comes as its intent and then its final: once is enough.
                if request == self.handed { return nil }
                self.handed = request
                let first = !self.started
                self.started = true
                return first ? .start(request) : .update(request)
            }
            if let next { await MainActor.run { heard(next) } }
        }
        pipeline.onIntent = { text in
            log("voice: acting on \"\(text.prefix(80))\" while you speak")
            await hand(text, false)
        }
        pipeline.onFinal = { text in
            log("voice: final transcript \"\(text.prefix(80))\"")
            await hand(text, true)
        }
    }

    /// The recording's samples (mono, at `rate`), from the microphone's thread; the first starts the pipeline.
    func listen(_ mono: [Float], rate: Double) {
        lock.withLock {
            guard task == nil, !cancelled else { return }
            let (stream, cont) = AsyncStream<([UInt8], Int)>.makeStream()
            let r = Int(rate)
            mic.onEnd = { cont.finish() }
            _ = try? mic.start(rate: r, blocksize: r * Self.blockMs / 1000) { block in cont.yield((block, r)) }
            let pipeline = pipeline
            task = Task { _ = try? await pipeline.run(stream) }
        }
        mic.push(mono)
    }

    /// The key came up: the last words are transcribed (most of them already were, in the pause before it) and handed
    /// on.
    func finish() async -> Ended {
        mic.finish()
        let run = lock.withLock { task }
        await run?.value
        return lock.withLock { Ended(started: started, events: pipeline.events, sttFailures: pipeline.sttFailures) }
    }

    /// The whole request, once the key is up and the last words are in; nil when it was cancelled.
    func whole() async -> String? {
        let run = lock.withLock { task }
        await run?.value
        return lock.withLock { cancelled ? nil : handed }
    }

    /// Cancelled (Esc, a shortcut, too short): nothing more is handed on.
    func cancel() {
        let run: Task<Void, Never>? = lock.withLock {
            cancelled = true
            return task
        }
        mic.finish()
        run?.cancel()
    }

    /// What it listens with, for the log.
    private(set) var about = ""

    /// The pipeline for a press of the command key: dictation's engine (`transcriber`, with the press's vocabulary)
    /// or, with `defaults write com.copico.Murmur commandSpeech openai` and an OpenAI key, OpenAI's; the commands'
    /// model for "is the request complete yet?"; keys from Murmur's keychain.
    static func make(transcriber: SpeechTranscriber, vocabulary: [String], routerModel: String,
                     heard: @escaping @MainActor (Heard) -> Void, log: @escaping @Sendable (String) -> Void) -> CommandVoice
    {
        let stt: any StarlingBrain.STT
        let online: Bool
        if UserDefaults.standard.string(forKey: "commandSpeech") == "openai", OpenAITranscriber.hasKey {
            stt = OpenAISTT()
            online = true
        } else {
            let own = DictationSTT(transcriber, vocabulary: vocabulary)
            stt = own
            online = own.online
        }
        let decider = CommandKeyDecider.forCommands(brainModel(routerModel: routerModel)) { vendor in
            ["anthropic", "openai", "sarvam"].contains(vendor) ? Keychain.get(vendor) : nil
        }
        let voice = CommandVoice(stt: stt, online: online, decider: decider, heard: heard, log: log)
        voice.about = "\(stt.name), \(online ? "partials every 2 s, online" : "partials every second")"
            + (decider.inner == nil ? ", acts on the final words only" : "")
        return voice
    }

    /// The commands' model as `runOnNewAgentBrain` chooses it (Murmur Cloud: the model on this Mac); nil for Murmur
    /// Agent, which the brain can't call.
    static func brainModel(routerModel: String) -> ScreenAgentModel? {
        let model: ScreenAgentModel
        switch RouterChoice.currentForPrivateWork {
        case .anthropic where RouterChoice.anthropic.hasKey: model = ScreenAgentModel(.anthropic, model: AnthropicRouter.model)
        case .openai where RouterChoice.openai.hasKey: model = ScreenAgentModel(.openai, model: OpenAIRouter.model)
        case .sarvam where RouterChoice.sarvam.hasKey:
            model = ScreenAgentModel(.sarvam, model: ChatCompletions.sarvam.model,
                                     sarvamBase: DictationController.chatBase(ChatCompletions.sarvam.endpoint))
        default: model = ScreenAgentModel(.local, model: routerModel)
        }
        if model.kind == .local, BuiltInAgent.installed, BuiltInAgent.serves(model.model) || !OllamaProbe.isInstalled {
            return nil
        }
        return model
    }
}
