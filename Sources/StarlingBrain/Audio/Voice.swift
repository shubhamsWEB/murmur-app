// Port of starling/audio/voice.py (Starling @ e369e3e, MIT; scripts/licenses/screen-agent-LICENSE.txt).
//
// Voice pipeline: audio chunks -> VAD -> partial + final STT -> `addressed_to_agent` decision -> utterance callbacks.
//
// Acting before the utterance ends: while speech is ongoing we transcribe the audio so far every `partialEveryS`. As
// soon as a partial is judged addressed to the agent with p >= `actThreshold`, `onIntent(partial)` fires and the brain
// can start. The final transcript is delivered later through `onFinal` so the brain can correct course.
//
// asyncio becomes Swift concurrency: a partial transcription is a `Task`, shared state sits behind a lock. The clocks
// (`monotonic`, `perfCounter`) are properties so tests can drive them.

import Foundation

/// `VoiceEvent`: `kind` is "partial", "intent", "final", "ignored" or "stt_error"; `t` is seconds since the pipeline
/// started.
public struct VoiceEvent: Equatable, Sendable {
    public var kind: String
    public var text: String
    public var t: Double
    public var probability: Double?
    public var sttMs: Double
    public var decideMs: Double

    public init(_ kind: String, _ text: String, _ t: Double, probability: Double? = nil, sttMs: Double = 0,
                decideMs: Double = 0)
    {
        self.kind = kind
        self.text = text
        self.t = t
        self.probability = probability
        self.sttMs = sttMs
        self.decideMs = decideMs
    }
}

/// `TranscriptionFailed`: speech was heard but could not be transcribed: not the same as silence or speech meant for
/// someone else.
public struct TranscriptionFailed: Error, STPyError, CustomStringConvertible, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var pyTypeName: String { "TranscriptionFailed" }
    public var pyMessage: String { message }
    public var description: String { message }
}

/// `VoiceDecisionFailed`: the decider could not judge a final transcript and no request was accepted.
public struct VoiceDecisionFailed: Error, STPyError, CustomStringConvertible, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var pyTypeName: String { "VoiceDecisionFailed" }
    public var pyMessage: String { message }
    public var description: String { message }
}

public enum STAudioVoice {
    /// The running task's identity (tests match it to the task a fake was called from), 0 outside a task.
    static func currentTaskKey() -> Int { withUnsafeCurrentTask { $0?.hashValue ?? 0 } }

    /// `INTENT_COMPLETE`.
    public static func intentComplete() -> Question {
        Question(
            "intent_complete", "predicate",
            "This is a partial live transcript; the speaker may still be talking. Does it "
                + "already contain a complete, actionable request (what to do and on what), so an "
                + "assistant could start acting now without waiting for the rest?")
    }

    static let httpStatus = STPyRe(STPyRe.b + #"HTTP ([0-9]{3})"# + STPyRe.b)

    /// `stt_failure_reason(exc)`: a short reason for a failed transcription: a status code or the kind of failure,
    /// never the provider's response text. httpx's exception classes are `HTTPError`'s kinds; other errors are read by
    /// their text and named by their Python name (`STPyError`) or their Swift type.
    public static func sttFailureReason(_ error: Error) -> String {
        if let h = error as? HTTPError {
            switch h.kind {
            case .connectTimeout, .readTimeout, .writeTimeout, .poolTimeout: return "timed out"
            case .connectError: return "no server answered"
            case .readError, .writeError, .remoteProtocolError, .localProtocolError, .proxyError, .unsupportedProtocol:
                return "network error"
            default: break
            }
        }
        let text = (error as? STPyError)?.pyMessage ?? String(describing: error)
        if let m = httpStatus.search(text) { return "HTTP " + (m.group(1) ?? "") }
        if STPy.contains(text, "no API key") { return "no API key" }
        if let p = error as? STPyError { return p.pyTypeName }
        return String(describing: type(of: error))
    }

    /// Python's `time.monotonic()`.
    public static func monotonic() -> Double { STClock.monotonic() }
}

/// A task the pipeline started (Python's `asyncio.Task`): `done()` and `cancel()`. Like `create_task`, its body starts
/// only once the pipeline lets it (`release()`, where the Python's run loop would next await): one cancelled before
/// then never calls the STT.
final class VoiceTask: @unchecked Sendable {
    private let lock = NSLock()
    private var _done = false
    private var _started = false
    private var released = false
    private var gate: CheckedContinuation<Void, Never>?
    private var _taskKey = 0
    var task: Task<Void, Never>?

    init(_ body: @escaping @Sendable () async -> Void) {
        task = Task { [self] in
            // Held to the end: ARC may otherwise let the task go while its own lock is still in use.
            defer { withExtendedLifetime(self) {} }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let go: Bool = lock.withLock {
                    if released { return true }
                    gate = c
                    return false
                }
                if go { c.resume() }
            }
            if !Task.isCancelled {
                let key = STAudioVoice.currentTaskKey()
                lock.withLock {
                    _started = true
                    _taskKey = key
                }
                await body()
            }
            lock.withLock { _done = true }
        }
    }

    var done: Bool { lock.withLock { _done } }
    var started: Bool { lock.withLock { _started } }
    /// The body's task (`STAudioVoice.currentTaskKey`), once started.
    var taskKey: Int { lock.withLock { _taskKey } }

    /// Lets the body start (idempotent).
    func release() {
        let c: CheckedContinuation<Void, Never>? = lock.withLock {
            released = true
            defer { gate = nil }
            return gate
        }
        c?.resume()
    }

    /// `task.cancel(); await asyncio.gather(task, return_exceptions=True)`.
    func cancelAndWait() async {
        task?.cancel()
        release()
        await task?.value
    }

    func wait() async {
        release()
        await task?.value
    }
}

/// `VoicePipeline`. Settings are properties; `events`, `sttFailures` and `hadFinalDecisionFailure` read what runs
/// recorded.
public final class VoicePipeline: @unchecked Sendable {
    public let stt: any STT
    public let decider: (any Decider)?
    public var partialEveryS: Double
    public var actThreshold: Double
    public var minWordsForIntent: Int
    /// Transcribe the final in the VAD's hangover pause (audio/early.py).
    public var early: Bool
    public var onIntent: (@Sendable (String) async -> Void)?
    public var onFinal: (@Sendable (String) async -> Void)?
    public var monotonic: @Sendable () -> Double = { STAudioVoice.monotonic() }
    public var perfCounter: @Sendable () -> Double = { STAudioEarly.perfCounter() }
    /// Sees the events of every VAD feed (tests: which speech snapshots were made).
    public var vadObserver: (([VADEvent]) -> Void)?

    private let lock = NSLock()
    private var _events: [VoiceEvent] = []
    private var _sttFailures: [String] = []
    private var _hadFinalDecisionFailure = false
    private var fired = false
    private var acceptPartials = false
    private var pendingFired = false
    private var start = 0.0
    /// The partial running now, and the early transcriber of the open utterance (internal: tests watch them from
    /// other threads while the run changes them, so every read and write takes the lock: reading a class reference
    /// while the run lets go of it is a use after free).
    private var _pending: VoiceTask?
    private var _earlyNow: EarlyTranscriber?
    private var _awaitingEarly = false
    private var _awaitingDecision = false
    private var _awaitingPending = false
    private var _takingFrom: EarlyTranscriber?
    private var _decidingTask: Int?

    private(set) var pending: VoiceTask? {
        get { lock.withLock { _pending } }
        set { swapLocked(\._pending, newValue) }
    }

    private(set) var earlyNow: EarlyTranscriber? {
        get { lock.withLock { _earlyNow } }
        set { swapLocked(\._earlyNow, newValue) }
    }

    /// The run waits for an early transcript, or for the decision on a final (internal: tests).
    private(set) var awaitingEarly: Bool {
        get { lock.withLock { _awaitingEarly } }
        set { lock.withLock { _awaitingEarly = newValue } }
    }

    private(set) var awaitingDecision: Bool {
        get { lock.withLock { _awaitingDecision } }
        set { lock.withLock { _awaitingDecision = newValue } }
    }

    /// The run waits for the pending partial to end (internal: tests).
    var awaitingPending: Bool { lock.withLock { _awaitingPending } }
    /// The early transcriber whose transcript the run waits for (internal: tests).
    var takingFrom: EarlyTranscriber? { lock.withLock { _takingFrom } }
    /// The task asking the decider now, a partial's or a final's (internal: tests).
    var decidingTask: Int? { lock.withLock { _decidingTask } }

    private func waitPending(_ p: VoiceTask, cancel: Bool) async {
        lock.withLock { _awaitingPending = true }
        if cancel { await p.cancelAndWait() } else { await p.wait() }
        lock.withLock { _awaitingPending = false }
    }

    /// Sets a reference under the lock; the old one is let go after it (its deinit never runs inside the lock).
    private func swapLocked<T>(_ key: ReferenceWritableKeyPath<VoicePipeline, T?>, _ value: T?) {
        let old: T? = lock.withLock {
            let o = self[keyPath: key]
            self[keyPath: key] = value
            return o
        }
        withExtendedLifetime(old) {}
    }

    public init(_ stt: any STT, _ decider: (any Decider)?, partialEverySeconds: Double = 1.0, actThreshold: Double = 0.7,
                minWordsForIntent: Int = 4, early: Bool = false,
                onIntent: (@Sendable (String) async -> Void)? = nil, onFinal: (@Sendable (String) async -> Void)? = nil)
    {
        self.stt = stt
        self.decider = decider
        partialEveryS = partialEverySeconds
        self.actThreshold = actThreshold
        self.minWordsForIntent = minWordsForIntent
        self.early = early
        self.onIntent = onIntent
        self.onFinal = onFinal
    }

    public var events: [VoiceEvent] { lock.withLock { _events } }
    /// Reasons of the final transcriptions that failed (`sttFailureReason`).
    public var sttFailures: [String] { lock.withLock { _sttFailures } }
    public var hadFinalDecisionFailure: Bool { lock.withLock { _hadFinalDecisionFailure } }

    private func now() -> Double { monotonic() - start }

    /// `_addressed(text, partial)`: P(addressed to agent). For partials, batch `intent_complete` in the same call and
    /// return the smaller of the two probabilities, so we only act early once the request itself is already clear.
    func addressed(_ text: String, partial: Bool = false) async -> (Double?, Double) {
        guard let decider else { return (1.0, 0.0) }
        var questions = [STDecideBase.addressedToAgent()]
        if partial { questions.append(STAudioVoice.intentComplete()) }
        let t0 = perfCounter()
        let answers: [Answer]? = await withTaskGroup(of: [Answer]?.self) { group in
            group.addTask { [self] in
                let key = STAudioVoice.currentTaskKey()
                lock.withLock { _decidingTask = key }
                defer { lock.withLock { if _decidingTask == key { _decidingTask = nil } } }
                return try? await decider.decide(questions, text: text)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        let ms = (perfCounter() - t0) * 1000
        guard let answers else { return (nil, ms) }
        var p: Double?
        // Python's min(): a later value replaces the smallest so far only when it is smaller.
        for a in answers.compactMap(\.probability) {
            if let m = p { if a < m { p = a } } else { p = a }
        }
        return (p, ms)
    }

    func emit(_ cb: (@Sendable (String) async -> Void)?, _ text: String) async {
        if let cb { await cb(text) }
    }

    /// `partial(pcm, rate)`.
    func partial(_ pcm: [UInt8], _ rate: Int) async {
        let t0 = perfCounter()
        let text: String
        do {
            text = STAudioUtterance.cleanTranscript(try await stt.transcribe(pcm, rate))
        } catch {
            return
        }
        let sttMs: Double? = lock.withLock {
            if !acceptPartials { return nil }
            let ms = (perfCounter() - t0) * 1000
            _events.append(VoiceEvent("partial", text, now(), sttMs: ms))
            if fired || STPy.split(text).count < minWordsForIntent { return nil }
            return ms
        }
        guard let sttMs else { return }
        let (p, dms) = await addressed(text, partial: true)
        if Task.isCancelled { return }
        let go: Bool = lock.withLock {
            guard acceptPartials, let p, p >= actThreshold, !fired else { return false }
            fired = true
            pendingFired = true
            _events.append(VoiceEvent("intent", text, now(), probability: p, sttMs: sttMs, decideMs: dms))
            return true
        }
        if go { await emit(onIntent, text) }
    }

    /// `_final(pcm, rate, start, early)`.
    func final(_ pcm: [UInt8], _ rate: Int, _ early: EarlyTranscriber?) async {
        let t0 = perfCounter()
        var text: String
        do {
            var t: String? = nil
            if let early {
                lock.withLock {
                    _awaitingEarly = true
                    _takingFrom = early
                }
                t = await early.take()
                lock.withLock {
                    _awaitingEarly = false
                    _takingFrom = nil
                }
            }
            if Task.isCancelled { return }
            if t == nil { t = try await stt.transcribe(pcm, rate) }
            text = STAudioUtterance.cleanTranscript(t)
        } catch is CancellationError {
            return // Python's CancelledError is not an Exception: it ends the run, it is no failure
        } catch {
            let reason = STAudioVoice.sttFailureReason(error)
            lock.withLock {
                _sttFailures.append(reason)
                _events.append(VoiceEvent("stt_error", reason, now()))
            }
            return
        }
        let sttMs = (perfCounter() - t0) * 1000
        if text.isEmpty { return }
        let wasFired = lock.withLock { fired }
        awaitingDecision = !wasFired
        let (p, dms) = wasFired ? (1.0, 0.0) : await addressed(text)
        awaitingDecision = false
        if Task.isCancelled { return }
        let kind = (p.map { $0 >= 0.5 } ?? false) ? "final" : "ignored"
        let fireIntent: Bool? = lock.withLock {
            // p is nil only when a configured decider failed or gave no answer: fail closed, so speech nobody judged
            // as addressed never starts a task.
            if p == nil { _hadFinalDecisionFailure = true }
            _events.append(VoiceEvent(kind, text, now(), probability: p, sttMs: sttMs, decideMs: dms))
            if kind != "final" { return nil }
            let fire = !fired
            if fire { fired = true }
            return fire
        }
        guard let fireIntent else { return }
        if fireIntent { await emit(onIntent, text) }
        if Task.isCancelled { return }
        await emit(onFinal, text)
    }

    private func finishUtterance(_ pcm: [UInt8], _ rate: Int) async {
        // A recognizer or decider may still return a result when cancelled.
        let pf: Bool = lock.withLock {
            acceptPartials = false
            return pendingFired
        }
        // Stop unpublished partials. An intent callback that already started may need the final transcript before it
        // can return.
        if !pf, let p = pending {
            await waitPending(p, cancel: !p.done)
            pending = nil
        }
        let current = earlyNow
        earlyNow = nil
        await final(pcm, rate, current)
        lock.withLock { fired = false }
    }

    /// `run(chunks)`: every event so far once the chunks end; rethrows the source's error (after letting go of the
    /// pending partial and the early run). Cancelling the task that runs it ends it with CancellationError, as
    /// asyncio's CancelledError ends the Python's: no further event or callback.
    @discardableResult
    public func run<S: AsyncSequence>(_ chunks: S) async throws -> [VoiceEvent] where S.Element == ([UInt8], Int) {
        lock.withLock {
            start = monotonic()
            _hadFinalDecisionFailure = false
            fired = false
        }
        var vad: EnergyVAD?
        var lastPartial = 0.0
        var rate = 0
        pending = nil
        earlyNow = nil
        do {
            for try await (pcm, r) in chunks {
                rate = r
                if vad == nil { vad = EnergyVAD(rate: rate) }
                let v = vad!
                // Copy the utterance so far only when we can submit it.
                let accept = lock.withLock { acceptPartials }
                let current = pending
                let partialDue = accept && (current == nil || current!.done) && monotonic() - lastPartial >= partialEveryS
                var fed = false
                let events = v.feed(pcm, emitSpeech: partialDue)
                vadObserver?(events)
                for ev in events {
                    switch ev.kind {
                    case "start":
                        if self.early {
                            // Starts from the floor the VAD has learned, so a fan heard before the request is not taken
                            // for voice.
                            earlyNow = EarlyTranscriber(stt, rate, noiseDb: v.noiseDb)
                        }
                        fed = true // this chunk is the VAD's pre-roll, not the pause
                        lastPartial = monotonic()
                        lock.withLock {
                            acceptPartials = true
                            fired = false
                        }
                    case "speech":
                        if let e = earlyNow, !fed {
                            e.feed(pcm, ev.pcm)
                            fed = true
                        }
                        lastPartial = monotonic()
                        lock.withLock { pendingFired = false }
                        let snapshot = ev.pcm, r = rate
                        pending = VoiceTask { [self] in await partial(snapshot, r) }
                    case "end":
                        if let e = earlyNow, !fed {
                            e.feed(pcm, ev.pcm)
                            fed = true
                        }
                        await finishUtterance(ev.pcm, rate)
                        try Task.checkCancellation()
                    default: break
                    }
                }
                if let e = earlyNow, !fed {
                    // No speech snapshot this chunk (none is copied between partials): the early run copies the
                    // utterance only when it starts.
                    e.feed(pcm, audio: { v.utterance() })
                }
                pending?.release() // the loop awaits the next chunk: a partial created by this one starts now
            }
            if let v = vad {
                let r = rate
                for ev in v.flush() {
                    await finishUtterance(ev.pcm, r)
                    try Task.checkCancellation()
                }
            }
            if let p = pending { await waitPending(p, cancel: false) }
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
        return events
    }

    /// The `finally`: no more partials, the pending one cancelled and awaited, the early run cancelled.
    private func cleanup() async {
        lock.withLock { acceptPartials = false }
        if let p = pending { await waitPending(p, cancel: true) }
        earlyNow?.cancel()
        earlyNow = nil
    }
}
