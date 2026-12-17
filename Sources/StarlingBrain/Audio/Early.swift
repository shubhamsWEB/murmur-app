// Port of starling/audio/early.py (Starling @ e369e3e, MIT; scripts/licenses/screen-agent-LICENSE.txt).
//
// Early transcription: start speech-to-text in the pause at the end of a request, before the recording ends.
//
// People stop talking a few hundred milliseconds before they let go of the talk keys (push to talk) and the VAD waits
// `hangoverMs` of silence before it closes an utterance (continuous voice). Both waits used to come before any
// transcription started. Here, once the speaker has been quiet for `pauseMs`, what was said so far is transcribed at
// once. When the recording then ends with nothing but quiet audio after that point, that transcript is the answer, so
// the release or hangover no longer adds a whole transcription to the wait. If the speaker talks again, the early
// transcript is thrown away and the recording is transcribed in full as before.
//
// Talking again is judged more strictly than speech is found: once the pause has started a run, any sound more than
// `afterMarginDb` above the noise floor, or above the level the full recording counts as sound
// (`STAudioUtterance.silenceDbfs`), drops it. A quiet last word ("... and close it", said lower than the rest, over a
// fan) is below the voice threshold but is still part of the request, so only quiet as low as the room keeps the
// early transcript. The pause itself is timed on that same quiet.
//
// Only the decision of when to start is new: the same STT object transcribes the same audio (minus trailing quiet),
// so the result goes through the same cleaning, stop-word and safety handling as any other transcript.
//
// `stt_early` in the config: "auto" (default) only for speech-to-text that stays on this computer (an on-device model
// or the loopback Whisper server), where a discarded early run costs nothing but CPU; "on" for any vendor (a cloud
// service may then be called twice for one request); "off" never.
//
// asyncio becomes Swift concurrency: the early run is a `Task`, and `take()` awaits it.

import Foundation

public enum STAudioEarly {
    public static let modes = ["auto", "on", "off"]
    public static let windowMs = 30

    /// `check_mode(value)`: the stt_early setting, normalized; `STPyValueError` (the Python's ValueError text) when it
    /// is not one of `modes`. nil and "" read as "auto".
    public static func checkMode(_ value: String?) throws -> String {
        let raw = (value ?? "").isEmpty ? "auto" : value!
        let mode = STPy.lower(STPy.strip(raw))
        if !modes.contains(where: { STPy.eq($0, mode) }) {
            throw STPyValueError("stt_early must be one of \(modes.joined(separator: ", ")) (got \(STPy.repr(raw)))")
        }
        return mode
    }

    /// `early_enabled(config)`: whether `config` asks for early transcription with its speech-to-text. Throws when
    /// `stt_early` is not a mode.
    public static func earlyEnabled(_ config: Config) throws -> Bool {
        switch try checkMode(config.sttEarly) {
        case "off": return false
        case "on": return true
        default: return STAudioSTT.voiceStaysLocal(config)
        }
    }

    /// Python's `time.perf_counter()`.
    public static func perfCounter() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1e9
    }
}

/// `EarlyStats`.
public struct EarlyStats: Equatable, Sendable {
    /// Early transcriptions begun ...
    public var started = 0
    /// ... whose transcript became the answer.
    public var used = 0
    /// ... dropped because the speaker went on.
    public var discarded = 0
    /// Last use: how long the end of the recording still waited for the early transcript.
    public var waitMs = 0.0

    public init() {}
}

/// One early transcription: the Python's `asyncio.Task` around `stt.transcribe(pcm, rate)`.
public final class EarlyRun: @unchecked Sendable {
    public enum State: Sendable { case created, calling, done }

    private let lock = NSLock()
    private var _state = State.created
    private var outcome: Result<String, Error>?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var task: Task<Void, Never>?
    private var _cancelled = false
    private var _taskKey = 0

    init(stt: any STT, pcm: [UInt8], rate: Int) {
        let t = Task { [self] in
            // Held to the end: ARC may otherwise let the run go while its own lock is still in use.
            defer { withExtendedLifetime(self) {} }
            if Task.isCancelled { // cancelled before it ran: the STT is never called (as a cancelled asyncio task)
                finish(nil)
                return
            }
            setCalling()
            do {
                finish(.success(try await stt.transcribe(pcm, rate)))
            } catch is CancellationError {
                finish(nil)
            } catch {
                finish(.failure(error))
            }
        }
        lock.lock()
        task = t
        let cancelled = _cancelled
        lock.unlock()
        if cancelled { t.cancel() }
    }

    public var state: State {
        lock.lock()
        defer { lock.unlock() }
        return _state
    }

    /// `task.done()`.
    public var isDone: Bool { state == .done }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _cancelled
    }

    private func setCalling() {
        let key = STAudioVoice.currentTaskKey()
        lock.lock()
        _state = .calling
        _taskKey = key
        lock.unlock()
    }

    /// The task calling the STT (`STAudioVoice.currentTaskKey`), once calling (internal: tests).
    var taskKey: Int { lock.withLock { _taskKey } }

    private func finish(_ r: Result<String, Error>?) {
        lock.lock()
        _state = .done
        if !_cancelled { outcome = r }
        let w = waiters
        waiters = []
        lock.unlock()
        for c in w { c.resume() }
    }

    /// `task.cancel()`: a run that has not started never calls the STT; a running one is cancelled at its next
    /// suspension; a finished one is left as it is.
    public func cancel() {
        lock.lock()
        if _state == .done {
            lock.unlock()
            return
        }
        _cancelled = true
        let t = task
        lock.unlock()
        t?.cancel()
    }

    /// `await task`: the transcript, its error, or nil when the run was cancelled.
    public func wait() async -> Result<String, Error>? {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if _state == .done {
                lock.unlock()
                c.resume()
            } else {
                waiters.append(c)
                lock.unlock()
            }
        }
        return lock.withLock { outcome }
    }
}

/// `EarlyTranscriber`: watches one recording as it arrives and transcribes it early.
///
/// `feed(chunk, audio)` after appending `chunk` to `audio` (the whole recording so far); `take()` when the recording
/// ends: the transcript, or nil when the caller should transcribe the whole recording itself. Use it from one task or
/// thread at a time, as the Python object (feed from the audio callback, then take once at the end).
public final class EarlyTranscriber: @unchecked Sendable {
    /// How a 30 ms window sounds (`_level`).
    public enum Level: Sendable { case voice, sound, quiet }

    public let stt: any STT
    public var rate: Int
    public var pauseMs: Int
    /// Above the noise floor counts as voice.
    public var marginDb: Double
    /// Absolute floor for voice.
    public var minDb: Double
    /// Quiet is at most this far above the floor ...
    public var afterMarginDb: Double
    /// ... or at most this loud.
    public var afterMinDb: Double
    public var noiseDb: Double
    public var stats = EarlyStats()
    public var heard = false
    /// Samples of quiet since the last voiced window.
    public var silent = 0
    /// Bytes of the recording the running transcription covers.
    public var snapLen: Int?
    /// Only quiet audio arrived after the snapshot.
    public var valid = false
    /// The running or finished early run (`_task`). Read under the lock: the pipeline's callers watch it from other
    /// threads while `take` and `cancel` let go of it.
    public var run: EarlyRun? { lock.withLock { _run } }
    private var _run: EarlyRun?
    private var _taking: EarlyRun?
    /// The run `take` waits for (internal: tests).
    var taking: EarlyRun? { lock.withLock { _taking } }
    /// An incomplete window carried to the next chunk.
    public var rest: [UInt8] = []
    /// The clock `stats.waitMs` reads (Python's `time.perf_counter`).
    public var perfCounter: () -> Double = STAudioEarly.perfCounter

    private let lock = NSLock()

    public init(_ stt: any STT, _ rate: Int, pauseMs: Int = 250, marginDb: Double = 12.0, minDb: Double = -45.0,
                afterMarginDb: Double = 6.0, afterMinDb: Double = STAudioUtterance.silenceDbfs + 3.0,
                noiseDb: Double = -60.0)
    {
        self.stt = stt
        self.rate = rate
        self.pauseMs = pauseMs
        self.marginDb = marginDb
        self.minDb = minDb
        self.afterMarginDb = afterMarginDb
        self.afterMinDb = afterMinDb
        self.noiseDb = noiseDb
    }

    /// `_task`: "none", "running" or "done".
    public var taskState: String {
        lock.lock()
        defer { lock.unlock() }
        guard let run = _run else { return "none" }
        return run.isDone ? "done" : "running"
    }

    /// `_window_bytes`.
    public var windowBytes: Int { max(2, rate * STAudioEarly.windowMs / 1000 * 2) }

    /// `_level(window)`.
    public func level(_ window: ArraySlice<UInt8>) -> Level {
        let db = STAudioVAD.rmsDbfs(window)
        if db > STAudioVAD.pyMax(minDb, noiseDb + marginDb) { return .voice }
        let sound = db > STAudioVAD.pyMax(afterMinDb, noiseDb + afterMarginDb)
        // Before any voice the floor follows the room freely (a fan that was already on); after it, only quiet moves
        // it, so a soft last word cannot lift the floor over itself.
        if !heard || !sound { noiseDb = 0.95 * noiseDb + 0.05 * db }
        return sound ? .sound : .quiet
    }

    /// `feed(chunk, audio)`: `audio` is the recording so far, `chunk` included (arrays are copied on write, so
    /// nothing is copied unless a run starts).
    public func feed(_ chunk: [UInt8], _ audio: [UInt8]) {
        feed(chunk, audio: { audio })
    }

    /// `feed(chunk, audio)` with `audio` a function returning the recording so far (called only when a run starts).
    public func feed(_ chunk: [UInt8], audio: () -> [UInt8]) {
        let data = rest + chunk
        let step = windowBytes
        let whole = data.count - data.count % step
        rest = Array(data[whole...])
        lock.lock()
        defer { lock.unlock() }
        var i = 0
        while i < whole {
            let lv = level(data[i..<i + step])
            i += step
            if lv == .quiet || (lv == .sound && !heard) {
                silent += step / 2
                continue
            }
            if lv == .voice { heard = true }
            silent = 0
            if snapLen != nil && valid {
                // They went on talking, maybe softly: the early transcript is incomplete.
                valid = false
                stats.discarded += 1
            }
        }
        if heard && silent * 1000 >= pauseMs * rate && !valid && (_run == nil || _run!.isDone) {
            start(audio())
        }
    }

    private func start(_ pcm: [UInt8]) {
        snapLen = pcm.count
        valid = true
        stats.started += 1
        _run = EarlyRun(stt: stt, pcm: pcm, rate: rate)
    }

    /// `take()`: the early transcript when it covers everything that was said, else nil.
    ///
    /// nil also when the early run failed: the caller then transcribes the whole recording, which reports any error
    /// the usual way.
    public func take() async -> String? {
        let (taken, valid) = lock.withLock { () -> (EarlyRun?, Bool) in
            let r = (self._run, self.valid)
            self._run = nil
            self.valid = false
            snapLen = nil
            return r
        }
        guard let run = taken else { return nil }
        lock.withLock { _taking = run }
        defer { lock.withLock { _taking = nil } }
        if !valid {
            // Superseded. A local model cannot be interrupted mid-run (it holds one lock), so the full transcription
            // simply queues behind it.
            run.cancel()
            _ = await run.wait()
            return nil
        }
        let t0 = perfCounter()
        let outcome = await withTaskCancellationHandler { await run.wait() } onCancel: { run.cancel() }
        guard case .success(let text)? = outcome, !STPy.strip(text).isEmpty else { return nil }
        let waitMs = (perfCounter() - t0) * 1000
        lock.withLock {
            stats.used += 1
            stats.waitMs = waitMs
        }
        return text
    }

    /// `cancel()`: drop any early run (the recording was discarded).
    public func cancel() {
        lock.lock()
        let run = self._run
        self._run = nil
        valid = false
        snapLen = nil
        lock.unlock()
        run?.cancel()
    }
}
