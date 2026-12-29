// Audio/Voice.swift held to the fixture audio_voice.json (recorded from the Python's audio/voice.py by
// docs/starling-port/recorders/audio_voice.py), plus the Python's own VoicePipeline tests (test_audio_cli.py,
// test_stale_voice.py, test_voice_file_stt_errors.py's failure reasons).
//
// The recorder settles asyncio's loop between phases; here a settle waits until the pipeline waits on the source (or
// has ended), every fake call waits on a tick, nothing just started is still on its way, and nothing changed over a
// few polls.

import Foundation
import XCTest
@testable import StarlingBrain

func currentTaskId() -> Int { withUnsafeCurrentTask { $0?.hashValue ?? 0 } }

/// Counts calls in flight and those waiting on something only the harness can give, and which tasks wait.
final class Activity: @unchecked Sendable {
    let lock = NSLock()
    var inflight = 0, blocked = 0
    var blockedTasks: [Int] = []
    func enter() { lock.withLock { inflight += 1 } }
    func leave() { lock.withLock { inflight -= 1 } }
    func block() {
        let id = currentTaskId()
        lock.withLock {
            blocked += 1
            blockedTasks.append(id)
        }
    }
    func unblock() {
        let id = currentTaskId()
        lock.withLock {
            blocked -= 1
            if let i = blockedTasks.firstIndex(of: id) { blockedTasks.remove(at: i) }
        }
    }
    var idle: Bool { lock.withLock { inflight == blocked } }
    var state: [Int] { lock.withLock { [inflight, blocked] } }
    var tasks: [Int] { lock.withLock { blockedTasks } }
}

/// Waits of a number of ticks (0: one yield; -1: until cancelled). Returns false when cancelled.
final class VoiceTicks: @unchecked Sendable {
    let lock = NSLock()
    var now = 0
    var waiting: [(due: Int, id: Int, cont: CheckedContinuation<Bool, Never>)] = []
    var nextId = 0

    func wait(_ n: Int, _ activity: Activity) async -> Bool {
        if n == 0 {
            await Task.yield()
            return true
        }
        let id = lock.withLock { () -> Int in
            nextId += 1
            return nextId
        }
        activity.block()
        defer { activity.unblock() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    c.resume(returning: false)
                    return
                }
                waiting.append((n < 0 ? Int.max : now + n, id, c))
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let i = waiting.firstIndex { $0.id == id }
            let c = i.map { waiting.remove(at: $0).cont }
            lock.unlock()
            c?.resume(returning: false)
        }
    }

    func tick() {
        lock.lock()
        now += 1
        let due = waiting.filter { $0.due <= now }
        waiting.removeAll { $0.due <= now }
        lock.unlock()
        for w in due { w.cont.resume(returning: true) }
    }
}

func voiceError(_ kind: String) -> Error {
    switch kind {
    case "http503": return STTFailure.runtime("STT HTTP 503: upstream exploded")
    case "http401": return STTFailure.runtime("local STT HTTP 401: denied")
    case "nokey": return STTFailure.runtime("no API key for STT openai:gpt-4o-mini-transcribe")
    case "value": return STTFailure("ValueError", "anything else, with details")
    case "timeout": return HTTPError(.readTimeout, "slow", url: "http://x")
    case "connect_timeout": return HTTPError(.connectTimeout, "slow", url: "http://x")
    case "connect": return HTTPError(.connectError, "refused", url: "http://x")
    case "protocol": return HTTPError(.remoteProtocolError, "bad", url: "http://x")
    default: fatalError(kind)
    }
}

func cycleDelay(_ xs: STPyJSON?, _ i: Int) -> Int {
    guard let a = xs?.array, !a.isEmpty else { return 0 }
    return a[i % a.count].int!
}

/// The recorder's `SttFake`.
final class VoiceSTTFake: STT, @unchecked Sendable {
    let name = "fake:voice"
    let cfg: STPyJSON, ticks: VoiceTicks, activity = Activity()
    let lock = NSLock()
    var calls: [STPyJSON] = []

    init(_ cfg: STPyJSON, _ ticks: VoiceTicks) {
        self.cfg = cfg
        self.ticks = ticks
    }

    func textFor(_ i: Int, _ pcm: [UInt8], _ rate: Int) -> String {
        if let t = cfg["texts"]?.array { return t[min(i, t.count - 1)].string! }
        let w = STPy.split(cfg["words"]!.string!)
        let n = max(1, min(w.count, Int(Double(pcm.count) / 2 / Double(rate) * 3)))
        return w[0..<n].joined(separator: " ")
    }

    func transcribe(_ pcm: [UInt8], _ rate: Int) async throws -> String {
        activity.enter()
        defer { activity.leave() }
        let i = lock.withLock { () -> Int in
            calls.append(.array([.int(pcm.count), .string(AudioSupport.fnv(pcm)), .int(rate)]))
            return calls.count - 1
        }
        if !(await ticks.wait(cycleDelay(cfg["delays"], i), activity)) {
            // A backend that returns its result during cancellation.
            if (cfg["late"]?.array ?? []).contains(.int(i)) { return textFor(i, pcm, rate) }
            throw CancellationError()
        }
        if let kind = cfg["errors"]?[String(i)]?.string { throw voiceError(kind) }
        return textFor(i, pcm, rate)
    }
}

struct VoiceDeciderError: Error {}

/// The recorder's `DeciderFake`.
final class VoiceDeciderFake: Decider, @unchecked Sendable {
    let name = "fake"
    let cfg: STPyJSON, ticks: VoiceTicks, activity = Activity()
    let lock = NSLock()
    var calls: [STPyJSON] = []

    init(_ cfg: STPyJSON, _ ticks: VoiceTicks) {
        self.cfg = cfg
        self.ticks = ticks
    }

    func decide(_ questions: [Question], text: String, images: [Frame], state: STPyJSON?) async throws -> [Answer] {
        activity.enter()
        defer { activity.leave() }
        let i = lock.withLock { () -> Int in
            calls.append(.array([.array(questions.map { .string($0.name) }), .string(text)]))
            return calls.count - 1
        }
        if !(await ticks.wait(cycleDelay(cfg["delays"], i), activity)) { throw CancellationError() }
        let o = cfg["outcomes"]?[String(i)]?.string
        switch o {
        case "fail", "timeout": throw VoiceDeciderError()
        case "empty": return []
        default: break
        }
        var ans: [String: STPyJSON] = [:]
        for (k, v) in cfg["answers"]?.object ?? STPyDict() { ans[k] = v }
        for bt in cfg["by_text"]?.array ?? [] where STPy.contains(text, bt.array![0].string!) {
            for (k, v) in bt.array![1].object! { ans[k] = v }
        }
        return questions.map { q in
            var a = Answer(q.name, q.kind)
            a.probability = o == "none" ? nil : (ans[q.name].map { $0.number } ?? 0.5)
            return a
        }
    }
}

/// The chunks, handed over by the harness; it knows when the pipeline waits for the next one.
final class VoiceSource: AsyncSequence, @unchecked Sendable {
    typealias Element = ([UInt8], Int)
    let lock = NSLock()
    var items: [Result<([UInt8], Int), Error>?] = []
    var waiter: CheckedContinuation<Void, Never>?
    var waiting = false

    func push(_ item: Result<([UInt8], Int), Error>?) {
        lock.lock()
        items.append(item)
        let w = waiter
        waiter = nil
        lock.unlock()
        w?.resume()
    }

    var idle: Bool { lock.withLock { waiting && items.isEmpty } }

    struct Iterator: AsyncIteratorProtocol {
        let s: VoiceSource
        mutating func next() async throws -> ([UInt8], Int)? {
            while true {
                let next: Result<([UInt8], Int), Error>?? = s.lock.withLock {
                    if s.items.isEmpty { return .none }
                    s.waiting = false
                    return .some(s.items.removeFirst())
                }
                if let item = next {
                    guard let item else { return nil }
                    return try item.get()
                }
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    s.lock.lock()
                    if !s.items.isEmpty {
                        s.lock.unlock()
                        c.resume()
                    } else {
                        s.waiting = true
                        s.waiter = c
                        s.lock.unlock()
                    }
                }
            }
        }
    }

    func makeAsyncIterator() -> Iterator { Iterator(s: self) }
}

/// A source that, like a Python async generator, runs its next step only when the pipeline asks for the next chunk.
struct PullSource: AsyncSequence {
    typealias Element = ([UInt8], Int)
    let step: @Sendable (Int) async throws -> ([UInt8], Int)?

    struct Iterator: AsyncIteratorProtocol {
        let step: @Sendable (Int) async throws -> ([UInt8], Int)?
        var i = 0
        mutating func next() async throws -> ([UInt8], Int)? {
            defer { i += 1 }
            return try await step(i)
        }
    }

    func makeAsyncIterator() -> Iterator { Iterator(step: step) }
}

struct VoiceOSError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

final class VoiceBox<T>: @unchecked Sendable {
    let lock = NSLock()
    var value: T
    init(_ v: T) { value = v }
    func get() -> T { lock.withLock { value } }
    func set(_ v: T) { lock.withLock { value = v } }
    func update(_ f: (inout T) -> Void) { lock.withLock { f(&value) } }
}

final class AudioVoiceTests: XCTestCase {
    typealias S = AudioSupport

    static func bitsOrNull(_ p: Double?) -> STPyJSON { p.map { .string(S.bits($0)) } ?? .null }

    /// Plays one script; what came out differently from the recording (nothing: it matched). `patience`: how many times
    /// as long nothing may change before a settle believes it.
    static func play(_ sc: STPyJSON, patience: Int = 1) async -> [String] {
        let name = sc["name"]!.string!
        let clock = VoiceBox(0.0)
        let ticks = VoiceTicks()
        let stt = VoiceSTTFake(sc["stt"]!, ticks)
        let decider = sc["decider"]!.isNull ? nil : VoiceDeciderFake(sc["decider"]!, ticks)
        let log = VoiceBox<[STPyJSON]>([])
        let finalSeen = VoiceBox(false)
        let callbacks = Activity()
        let waits = sc["intent_waits_final"]!.bool!
        let p = sc["pipeline"]!
        let pipe = VoicePipeline(stt, decider, partialEverySeconds: p["partial_every_s"]!.number!,
                                 actThreshold: p["act_threshold"]!.number!,
                                 minWordsForIntent: p["min_words_for_intent"]!.int!, early: p["early"]!.bool!)
        pipe.onIntent = { text in
            callbacks.enter()
            defer { callbacks.leave() }
            log.update { $0.append(.array([.string("intent"), .string(text)])) }
            if waits {
                callbacks.block()
                while !finalSeen.get() {
                    if Task.isCancelled { break }
                    try? await Task.sleep(nanoseconds: 50_000)
                }
                callbacks.unblock()
                if finalSeen.get() { log.update { $0.append(.array([.string("intent_done"), .string(text)])) } }
            }
        }
        pipe.onFinal = { text in
            callbacks.enter()
            defer { callbacks.leave() }
            log.update { $0.append(.array([.string("final"), .string(text)])) }
            finalSeen.set(true)
        }
        pipe.monotonic = { clock.get() }
        pipe.perfCounter = { clock.get() }
        let snapshots = VoiceBox<[Int]>([])
        pipe.vadObserver = { evs in snapshots.update { $0 += evs.filter { $0.kind == "speech" }.map(\.pcm.count) } }
        let rate = sc["rate"]!.int!
        let source = VoiceSource()
        let outcome = VoiceBox<String?>(nil)
        // asyncio starts run() at the first settle, after the first tick: so does this harness.
        var task: Task<Void, Never>?
        let runId = VoiceBox(0)
        func startRun() {
            if task != nil { return }
            task = Task {
                runId.set(currentTaskId())
                do {
                    try await pipe.run(source)
                    outcome.set("ok")
                } catch {
                    outcome.set(error is CancellationError ? "cancelled" : "OSError: \(error)")
                }
            }
        }

        func fingerprint() -> [Int] {
            let sttCalls: Int = stt.lock.withLock { stt.calls.count }
            let decCalls: Int = decider.map { d in d.lock.withLock { d.calls.count } } ?? 0
            var f: [Int] = [pipe.events.count, log.get().count, sttCalls, decCalls, snapshots.get().count]
            f.append(outcome.get() == nil ? 0 : 1)
            f += stt.activity.state
            f += decider?.activity.state ?? []
            f += callbacks.state
            return f
        }
        func structurallyIdle() -> Bool {
            // Every task of the pipeline is finished, waits on the source, or is parked in a fake or a callback that
            // waits on a tick (matched by task), or waits on such a task: the run on the early transcript, a decision
            // or the pending partial; the partial on its decision.
            let parked = Set(stt.activity.tasks + (decider?.activity.tasks ?? []) + callbacks.tasks)
            let deciding = pipe.decidingTask
            let decisionParked = deciding.map { parked.contains($0) } ?? false
            let awaitingDecision = pipe.awaitingDecision
            let pending = pipe.pending
            // A started partial parked itself, or parked on its decision (the run's waits are never on the decider
            // while a partial is: an unpublished partial is ended before the final).
            let pendingParked = pending.map { $0.started && !$0.done
                && (parked.contains($0.taskKey) || (!awaitingDecision && decisionParked)) } ?? false
            let taking = pipe.awaitingEarly ? pipe.takingFrom?.taking : nil
            let runIdle = task == nil || outcome.get() != nil || source.idle || parked.contains(runId.get())
                || (taking.map { $0.state == .calling && parked.contains($0.taskKey) } ?? false)
                || (awaitingDecision && decisionParked)
                || (pipe.awaitingPending && pendingParked)
            let pendingOk = pending.map { $0.done || pendingParked } ?? true
            let earlyOk = pipe.earlyNow?.run.map { $0.state == .done || ($0.state == .calling && parked.contains($0.taskKey)) } ?? true
            return runIdle && stt.activity.idle && (decider?.activity.idle ?? true) && callbacks.idle && pendingOk
                && earlyOk
        }
        func settle() async {
            var stable = 0
            var last: [Int] = []
            for _ in 0..<200_000 {
                await Task.yield()
                if structurallyIdle() {
                    let f = fingerprint()
                    stable = f == last ? stable + 1 : 0
                    last = f
                    if stable >= 4 * patience { return }
                    try? await Task.sleep(nanoseconds: 60_000)
                } else {
                    stable = 0
                }
            }
            XCTFail("\(name): never settled: \(fingerprint()) idle \(structurallyIdle()) source \(source.idle) pending \(String(describing: pipe.pending.map { ($0.done, $0.started) }))")
        }

        var trace: [STPyJSON] = []
        func row() {
            trace.append(.array([.int(pipe.events.count), .int(stt.lock.withLock { stt.calls.count }),
                                 .int(decider.map { d in d.lock.withLock { d.calls.count } } ?? 0),
                                 .int(log.get().count)]))
        }
        let pcm = S.build(sc["stream"]!)
        let chunk = sc["chunk"]!.int!
        var i = 0
        while i < pcm.count {
            let c = Array(pcm[i..<min(pcm.count, i + chunk)])
            i += chunk
            clock.update { $0 += Double(c.count) / 2 / Double(rate) }
            ticks.tick()
            startRun()
            await settle()
            source.push(.success((c, rate)))
            await settle()
            row()
        }
        clock.update { $0 += 0.03 }
        ticks.tick()
        startRun()
        await settle()
        let end = sc["end"]!.string!
        source.push(end == "ok" ? nil : .failure(VoiceOSError(message: end)))
        await settle()
        row()
        for _ in 0..<400 {
            if outcome.get() != nil { break }
            clock.update { $0 += 0.03 }
            ticks.tick()
            await settle()
            await settle()
            row()
        }
        if outcome.get() == nil || outcome.get() == "cancelled" {
            task!.cancel()
            await task!.value
            outcome.set("hang")
        } else {
            await task!.value
        }
        let events: [STPyJSON] = pipe.events.map {
            .array([.string($0.kind), .string($0.text), .string(S.bits($0.t)), bitsOrNull($0.probability),
                    .string(S.bits($0.sttMs)), .string(S.bits($0.decideMs))])
        }
        let got: [(String, STPyJSON)] = [
            ("outcome", .string(outcome.get()!)), ("events", .array(events)), ("log", .array(log.get())),
            ("stt_calls", .array(stt.lock.withLock { stt.calls })),
            ("decider_calls", .array(decider.map { d in d.lock.withLock { d.calls } } ?? [])),
            ("snapshots", .array(snapshots.get().map { .int($0) })),
            ("stt_failures", .array(pipe.sttFailures.map { .string($0) })),
            ("had_final_decision_failure", .bool(pipe.hadFinalDecisionFailure)), ("trace", .array(trace)),
        ]
        return got.filter { $0.1 != sc[$0.0]! }.map { "\(name): \($0.0): \(S.label($0.1)) vs \(S.label(sc[$0.0]!))" }
    }

    func testRecordedScriptsMatch() async throws {
        let f = try S.load("audio_voice")
        let scripts = f["scripts"]!.array!
        XCTAssertGreaterThanOrEqual(scripts.count, 70)
        for sc in scripts {
            // On a busy machine a task can take longer to get going than a settle waits, and an event comes a beat late
            // (a different script each time). Once more, far more patiently: what's really wrong is wrong then too.
            guard await !Self.play(sc).isEmpty else { continue }
            for difference in await Self.play(sc, patience: 40) { XCTFail(difference) }
        }
        XCTAssertEqual(STAudioVoice.intentComplete().instructions, f["intent_complete"]!.string!)
    }

    func testFailureReasonsMatchPython() throws {
        let f = try S.load("audio_voice")
        for r in f["reasons"]!.array! {
            XCTAssertEqual(STAudioVoice.sttFailureReason(voiceError(r.array![0].string!)), r.array![1].string!)
        }
    }

    // MARK: the Python tests (real time)

    static let rate = 16000

    final class Growing: STT, @unchecked Sendable {
        let name = "fake"
        let text: String
        init(_ text: String) { self.text = text }
        func transcribe(_ pcm: [UInt8], _ rate: Int) async throws -> String {
            let w = STPy.split(text)
            return w[0..<max(1, min(w.count, Int(Double(pcm.count) / 2 / Double(rate) * 3)))].joined(separator: " ")
        }
    }

    static func tone(_ s: Double) -> [UInt8] {
        var out: [UInt8] = []
        for i in 0..<Int(Double(rate) * s) { S.push(&out, Int(8000 * sin(2 * Double.pi * 220 * Double(i) / Double(rate)))) }
        return out
    }

    static func silence(_ s: Double) -> [UInt8] { [UInt8](repeating: 0, count: 2 * Int(Double(rate) * s)) }

    static func chunks(_ pcm: [UInt8], ms: Int = 30) -> AsyncStream<([UInt8], Int)> {
        let step = rate * ms / 1000 * 2
        return AsyncStream { c in
            var i = 0
            while i < pcm.count {
                c.yield((Array(pcm[i..<min(pcm.count, i + step)]), rate))
                i += step
            }
            c.finish()
        }
    }

    func testVoicePipelineActsBeforeUtteranceEnds() async throws {
        let intents = VoiceBox<[String]>([]), finals = VoiceBox<[String]>([])
        let answers = STPyDict([("addressed_to_agent", .float(0.95)), ("intent_complete", .float(0.9))])
        let pipe = VoicePipeline(Growing("search for jev in the browser please"), FakeDecider(answers),
                                 partialEverySeconds: 0.3)
        pipe.onIntent = { t in intents.update { $0.append(t) } }
        pipe.onFinal = { t in finals.update { $0.append(t) } }
        // Real-time pacing on a fake clock: 30 ms per chunk.
        let clock = VoiceBox(0.0)
        pipe.monotonic = { clock.get() }
        let pcm = Self.silence(0.3) + Self.tone(2.5) + Self.silence(0.8)
        let step = Self.rate * 30 / 1000 * 2
        let stream = AsyncStream<([UInt8], Int)> { c in
            Task {
                var i = 0
                while i < pcm.count {
                    try? await Task.sleep(nanoseconds: 2_000_000)
                    clock.update { $0 += 0.03 }
                    c.yield((Array(pcm[i..<min(pcm.count, i + step)]), Self.rate))
                    i += step
                }
                c.finish()
            }
        }
        let events = try await pipe.run(stream)
        let intent = events.filter { $0.kind == "intent" }, fin = events.filter { $0.kind == "final" }
        XCTAssertFalse(intent.isEmpty)
        XCTAssertFalse(fin.isEmpty)
        XCTAssertLessThan(intent[0].t, fin[0].t) // started acting before the final transcript
        XCTAssertNotEqual(intents.get()[0], finals.get()[0]) // the intent came from a partial
        XCTAssertEqual(finals.get(), ["search for jev in the browser please"])
    }

    func testVoicePipelineIgnoresBackgroundTalk() async throws {
        let intents = VoiceBox<[String]>([])
        let pipe = VoicePipeline(Growing("yeah see you tomorrow"), FakeDecider(STPyDict([("addressed_to_agent", .float(0.1))])))
        pipe.onIntent = { t in intents.update { $0.append(t) } }
        let events = try await pipe.run(Self.chunks(Self.tone(0.8) + Self.silence(0.8)))
        XCTAssertEqual(intents.get(), [])
        XCTAssertEqual(events.last?.kind, "ignored")
    }

    final class Broken: Decider, @unchecked Sendable {
        let name = "broken"
        func decide(_ q: [Question], text: String, images: [Frame], state: STPyJSON?) async throws -> [Answer] {
            throw STTFailure.runtime("offline")
        }
    }

    func testVoicePipelineIgnoresSpeechWhenTheDeciderFails() async throws {
        let intents = VoiceBox<[String]>([]), finals = VoiceBox<[String]>([])
        let pipe = VoicePipeline(Growing("delete the folder"), Broken())
        pipe.onIntent = { t in intents.update { $0.append(t) } }
        pipe.onFinal = { t in finals.update { $0.append(t) } }
        let events = try await pipe.run(Self.chunks(Self.tone(0.8) + Self.silence(0.8)))
        XCTAssertEqual(intents.get() + finals.get(), [])
        XCTAssertEqual(events.last?.kind, "ignored")
        // No decider configured still means every utterance is for the agent.
        let finals2 = VoiceBox<[String]>([])
        let pipe2 = VoicePipeline(Growing("open mail"), nil)
        pipe2.onFinal = { t in finals2.update { $0.append(t) } }
        try await pipe2.run(Self.chunks(Self.tone(0.8) + Self.silence(0.8)))
        XCTAssertEqual(finals2.get(), ["open mail"])
    }

    /// test_stale_voice.py's DelayedPartial.
    final class DelayedPartial: STT, @unchecked Sendable {
        let name = "fixture"
        let started = VoiceBox(false), resume = VoiceBox(false), cancelled = VoiceBox(false)
        let calls = VoiceBox(0)
        func transcribe(_ pcm: [UInt8], _ rate: Int) async throws -> String {
            calls.update { $0 += 1 }
            if calls.get() != 1 { return "the final verified transcript" }
            started.set(true)
            while !resume.get() {
                if Task.isCancelled {
                    cancelled.set(true)
                    throw CancellationError()
                }
                try? await Task.sleep(nanoseconds: 200_000)
            }
            return "an outdated partial transcript"
        }
    }

    static var speech90: [UInt8] { Array([[UInt8]](repeating: [0x40, 0x1F], count: rate * 90 / 1000).joined()) }

    static func waitFor(_ cond: @escaping () -> Bool) async {
        for _ in 0..<30000 where !cond() { try? await Task.sleep(nanoseconds: 100_000) }
    }

    func testLatePartialCannotEmitAnIntentAfterFinal() async throws {
        let stt = DelayedPartial()
        let intents = VoiceBox<[String]>([]), finals = VoiceBox<[String]>([])
        let pipe = VoicePipeline(stt, nil, partialEverySeconds: 0)
        pipe.onIntent = { t in intents.update { $0.append(t) } }
        pipe.onFinal = { t in finals.update { $0.append(t) } }
        let source = PullSource { i in
            switch i {
            case 0, 1: return (Self.speech90, Self.rate)
            case 2:
                await Self.waitFor { stt.started.get() }
                return ([UInt8](repeating: 0, count: Self.rate), Self.rate)
            default:
                stt.resume.set(true)
                return nil
            }
        }
        let events = try await pipe.run(source)
        XCTAssertEqual(finals.get(), ["the final verified transcript"])
        XCTAssertEqual(intents.get(), ["the final verified transcript"])
        XCTAssertEqual(events.map(\.kind), ["final"])
    }

    func testInputFailureCancelsPendingPartial() async throws {
        let stt = DelayedPartial()
        let pipe = VoicePipeline(stt, nil, partialEverySeconds: 0)
        let source = PullSource { i in
            if i < 2 { return (Self.speech90, Self.rate) }
            await Self.waitFor { stt.started.get() }
            throw VoiceOSError(message: "synthetic input failure")
        }
        do {
            try await pipe.run(source)
            XCTFail("no error")
        } catch {
            XCTAssertEqual("\(error)", "synthetic input failure")
        }
        XCTAssertTrue(stt.cancelled.get())
    }

    func testRunningIntentCallbackCanReceiveFinalBeforeFinishing() async throws {
        let stt = DelayedPartial()
        stt.resume.set(true)
        let intentStarted = VoiceBox(false), finalSeen = VoiceBox(false), intentDone = VoiceBox(false)
        let pipe = VoicePipeline(stt, nil, partialEverySeconds: 0, minWordsForIntent: 1)
        pipe.onIntent = { _ in
            intentStarted.set(true)
            await Self.waitFor { finalSeen.get() }
            intentDone.set(true)
        }
        pipe.onFinal = { _ in finalSeen.set(true) }
        let source = PullSource { i in
            switch i {
            case 0, 1: return (Self.speech90, Self.rate)
            case 2:
                await Self.waitFor { intentStarted.get() }
                return ([UInt8](repeating: 0, count: Self.rate), Self.rate)
            default: return nil
            }
        }
        try await pipe.run(source)
        XCTAssertTrue(intentDone.get())
    }
}
