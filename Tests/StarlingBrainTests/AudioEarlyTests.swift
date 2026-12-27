// Audio/Early.swift and Audio/STT.swift held to the fixture audio_early.json (recorded from the Python's
// audio/early.py by docs/starling-port/recorders/audio_early.py), plus test_early_stt.py's unit tests.
//
// asyncio runs a task only when the code that created it awaits; Swift starts a Task at once on another thread. To
// replay the recorded interleaving exactly, the fake STT holds every call at its door until the script lets the loop
// run ("settle", or an await of take()), and a settle waits until every run is finished or waiting on its gate: the
// same points asyncio's loop would have reached.

import Foundation
import XCTest
@testable import StarlingBrain

struct ScriptSTTError: Error {}

/// The recorder's `ScriptSTT`.
final class ScriptSTT: STT, @unchecked Sendable {
    let name = "fake:script"
    let gated: Bool, text: String?, words: String?, fail: Set<Int>
    let lock = NSLock()
    var calls: [STPyJSON] = []
    var results: [Int: (String?, Bool)] = [:]
    private var gates: [Int: CheckedContinuation<Bool, Never>] = [:]
    private var arrivals: [(id: Int, call: STPyJSON, cont: CheckedContinuation<Int?, Never>)] = []
    private var nextId = 0
    /// Admitted calls not yet returned, and those of them waiting on a gate not yet released.
    private(set) var inflight = 0, blocked = 0

    init(_ cfg: STPyJSON) {
        gated = cfg["mode"]?.string == "gated"
        text = cfg["text"]?.string
        words = cfg["words"]?.string
        fail = Set((cfg["fail"]?.array ?? []).map { $0.int! })
    }

    func textFor(_ pcm: [UInt8], _ rate: Int) -> String {
        guard let words else { return text! }
        let w = STPy.split(words)
        let n = max(1, min(w.count, Int(Double(pcm.count) / 2 / Double(rate) * 3)))
        return w[0..<n].joined(separator: " ")
    }

    var ncalls: Int { lock.withLock { calls.count } }
    var hasArrivals: Bool { lock.withLock { !arrivals.isEmpty } }
    var counts: (Int, Int) { lock.withLock { (inflight, blocked) } }

    /// Released gates whose waiter wakes on the next pass of the loop (asyncio's Event.set()).
    private var woken: [Int] = []

    /// One pass of the loop: every call waiting at the door comes in (it is recorded now, as the Python records it
    /// when its task first runs), and every released gate wakes its call.
    func admitAll() {
        lock.lock()
        let a = arrivals
        arrivals = []
        var admitted: [(CheckedContinuation<Int?, Never>, Int)] = []
        for x in a {
            admitted.append((x.cont, calls.count))
            calls.append(x.call)
            inflight += 1
        }
        var wake: [CheckedContinuation<Bool, Never>] = []
        for i in woken {
            if let c = gates.removeValue(forKey: i) {
                blocked -= 1
                wake.append(c)
            }
        }
        woken = []
        lock.unlock()
        for (c, i) in admitted { c.resume(returning: i) }
        for c in wake { c.resume(returning: true) }
    }

    func release(_ i: Int, _ text: String?, _ fail: Bool) {
        lock.withLock {
            results[i] = (text, fail)
            woken.append(i)
        }
    }

    var hasWoken: Bool { lock.withLock { !woken.isEmpty } }

    func releaseAll(_ text: String?, _ fail: Bool) {
        let todo = lock.withLock { (0..<calls.count).filter { results[$0] == nil } }
        for i in todo { release(i, text, fail) }
    }

    func transcribe(_ pcm: [UInt8], _ rate: Int) async throws -> String {
        let call = STPyJSON.array([.int(pcm.count), .string(AudioSupport.fnv(pcm)), .int(rate)])
        let id = lock.withLock { () -> Int in
            nextId += 1
            return nextId
        }
        let index: Int? = await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Int?, Never>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    c.resume(returning: nil)
                    return
                }
                arrivals.append((id, call, c))
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let i = arrivals.firstIndex { $0.id == id }
            let c = i.map { arrivals.remove(at: $0).cont }
            lock.unlock()
            c?.resume(returning: nil)
        }
        guard let i = index else { throw CancellationError() }
        if !gated {
            lock.withLock { inflight -= 1 }
            if fail.contains(i) { throw ScriptSTTError() }
            return textFor(pcm, rate)
        }
        let go = await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                lock.lock()
                if results[i] != nil {
                    lock.unlock()
                    c.resume(returning: true)
                } else if Task.isCancelled {
                    lock.unlock()
                    c.resume(returning: false)
                } else {
                    gates[i] = c
                    blocked += 1
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            let c = gates.removeValue(forKey: i)
            if c != nil { blocked -= 1 }
            lock.unlock()
            c?.resume(returning: false)
        }
        let r = lock.withLock { () -> (String?, Bool)? in
            inflight -= 1
            return results[i]
        }
        guard go, let (t, f) = r else { throw CancellationError() }
        if f { throw ScriptSTTError() }
        return t ?? textFor(pcm, rate)
    }
}

/// A `take()` running as its own task (the Python's `ensure_future(e.take())`).
final class TakeBox: @unchecked Sendable {
    let lock = NSLock()
    var done = false
    var result: String?
    var task: Task<Void, Never>?

    init(_ early: EarlyTranscriber) {
        task = Task { [self] in
            let r = await early.take()
            lock.withLock {
                result = r
                done = true
            }
        }
    }

    var isDone: Bool { lock.withLock { done } }
}

final class AudioEarlyTests: XCTestCase {
    typealias S = AudioSupport

    /// One run is quiet when it is finished, or inside the STT waiting on its gate.
    static func runQuiet(_ run: EarlyRun?, _ stt: ScriptSTT) -> Bool {
        guard let run else { return true }
        switch run.state {
        case .done: return true
        case .created: return false
        case .calling:
            let (inflight, blocked) = stt.counts
            return inflight > 0 && inflight == blocked && !stt.hasArrivals && !stt.hasWoken
        }
    }

    /// The loop runs until every task waits on something (or `until` holds, for an await of take()).
    static func settle(_ e: EarlyTranscriber, _ stt: ScriptSTT, take: (TakeBox, EarlyRun?)? = nil,
                       until: (() -> Bool)? = nil) async
    {
        for i in 0..<400_000 {
            stt.admitAll()
            if let until {
                if until() { return }
            } else {
                var quiet = !stt.hasArrivals && stt.counts.0 == stt.counts.1 && runQuiet(e.run, stt)
                if quiet, let (box, taken) = take, !box.isDone {
                    // take() has taken the run (or will return at once) and waits on it.
                    quiet = e.run == nil && taken != nil && !taken!.isDone && runQuiet(taken, stt)
                }
                if quiet {
                    // Twice in a row, a little apart: nothing was about to change.
                    try? await Task.sleep(nanoseconds: 200_000)
                    stt.admitAll()
                    let (inflight, blocked) = stt.counts
                    if !stt.hasArrivals && inflight == blocked && runQuiet(e.run, stt)
                        && (take.map { $0.0.isDone || !($0.1?.isDone ?? true) } ?? true)
                    {
                        return
                    }
                }
            }
            if i % 64 == 63 { try? await Task.sleep(nanoseconds: 20_000) } else { await Task.yield() }
        }
        XCTFail("the loop never settled")
    }

    /// Starts take() as a task and waits, without running the loop, until its first synchronous part is done (it has
    /// taken the run, and cancelled it when superseded), as `await e.take()` does before asyncio runs anything else.
    static func startTake(_ e: EarlyTranscriber) async -> TakeBox {
        let taken = e.run, valid = e.valid
        let box = TakeBox(e)
        for _ in 0..<1_000_000 {
            if box.isDone || (e.run == nil && (taken == nil || valid || taken!.isCancelled || taken!.isDone)) {
                return box
            }
            await Task.yield()
        }
        XCTFail("take() never started")
        return box
    }

    static func row(_ e: EarlyTranscriber, _ stt: ScriptSTT) -> [STPyJSON] {
        [.bool(e.heard), .int(e.silent), e.snapLen.map { .int($0) } ?? .null, .bool(e.valid), .string(e.taskState),
         .int(e.rest.count), .string(S.bits(e.noiseDb)), .int(e.stats.started), .int(e.stats.used),
         .int(e.stats.discarded), .string(S.bits(e.stats.waitMs)), .int(stt.ncalls)]
    }

    static func opt(_ r: String?) -> STPyJSON { r.map { .string($0) } ?? .null }

    static func play(_ sc: STPyJSON, _ signals: STPyJSON?) async {
        let name = sc["name"]!.string!
        let stt = ScriptSTT(sc["stt"]!)
        let e = EarlyTranscriber(stt, sc["rate"]!.int!)
        for (k, x) in sc["params"]!.object! {
            switch k {
            case "pause_ms": e.pauseMs = x.int!
            case "noise_db": e.noiseDb = x.number!
            case "after_margin_db": e.afterMarginDb = x.number!
            case "after_min_db": e.afterMinDb = x.number!
            default: XCTFail("unknown param \(k)")
            }
        }
        let clock = ClockBox()
        e.perfCounter = { clock.t }
        let pcm = S.build(sc["stream"]!, signals)
        let trace = sc["trace"]!.array!
        var audio: [UInt8] = []
        var pos = 0, n = 0
        var box: (TakeBox, EarlyRun?)?
        func check(_ got: [STPyJSON]) {
            if n < trace.count, !S.sameRow(.array(got), trace[n]) {
                XCTFail("\(name): row \(n): \(S.label(.array(got))) vs \(S.label(trace[n]))")
            }
            n += 1
        }
        for op in sc["ops"]!.array! {
            let o = op.array!
            switch o[0].string! {
            case "feed":
                let total = o[1].int!, piece = o[2].int!, each = o[3].int! != 0, byFn = o[4].string == "fn"
                var i = 0
                while i < total {
                    let chunk = Array(pcm[(pos + i)..<(pos + min(total, i + piece))])
                    audio += chunk
                    if byFn { e.feed(chunk, audio: { audio }) } else { e.feed(chunk, audio) }
                    if each { await settle(e, stt) }
                    check(row(e, stt))
                    i += piece
                }
                pos += total
                continue
            case "settle": await settle(e, stt, take: box)
            case "release": stt.release(o[1].int!, o[2].string, o[3].bool!)
            case "release_all": stt.releaseAll(o[1].string, o[2].bool!)
            case "advance": clock.t += o[1].number! / 1000
            case "take":
                let b = await startTake(e)
                await settle(e, stt, until: { b.isDone })
                check(row(e, stt) + [opt(b.result)])
                continue
            case "take_start":
                let taken = e.run
                box = (await startTake(e), taken)
                await settle(e, stt, take: box)
            case "take_join":
                let b = box!.0
                await settle(e, stt, until: { b.isDone })
                box = nil
                check(row(e, stt) + [opt(b.result)])
                continue
            case "cancel": e.cancel()
            default: XCTFail("\(name): unknown op")
            }
            check(box != nil ? [.string("pending"), .int(stt.ncalls)] : row(e, stt))
        }
        XCTAssertEqual(n, trace.count, name)
        e.cancel()
        await settle(e, stt)
        let calls = stt.lock.withLock { stt.calls }
        XCTAssertEqual(STPyJSON.array(calls), sc["calls"]!, "\(name): STT calls")
    }

    final class ClockBox: @unchecked Sendable { var t = 0.0 }

    func testRecordedScriptsMatch() async throws {
        let f = try S.load("audio_early")
        let scripts = f["scripts"]!.array!
        XCTAssertGreaterThanOrEqual(scripts.count, 100)
        for sc in scripts { await Self.play(sc, f["signals"]) }
    }

    func testSettingsMatchPython() throws {
        let f = try S.load("audio_early")
        for m in f["modes"]!.array! {
            let a = m.array!
            switch Result(catching: { try STAudioEarly.checkMode(a[0].string) }) {
            case .success(let mode): XCTAssertEqual(STPyJSON.string(mode), a[1], "\(a[0])")
            case .failure(let err): XCTAssertEqual(STPyJSON.string("\(err)"), a[2], "\(a[0])")
            }
        }
        for m in f["voice_stays_local"]!.array! {
            XCTAssertEqual(STAudioSTT.voiceStaysLocal(Config(stt: m.array![0].string!)), m.array![1].bool!, "\(m)")
        }
        for m in f["early_enabled"]!.array! {
            let a = m.array!
            let cfg = Config(stt: a[0].string!)
            cfg.sttEarly = a[1].string!
            switch Result(catching: { try STAudioEarly.earlyEnabled(cfg) }) {
            case .success(let on): XCTAssertEqual(STPyJSON.bool(on), a[2], "\(m)")
            case .failure(let err): XCTAssertEqual(STPyJSON.string("\(err)"), a[3], "\(m)")
            }
        }
        let e = EarlyTranscriber(CountingSTT(), 16000)
        XCTAssertEqual(e.pauseMs, f["defaults"]!["pause_ms"]!.int!)
        XCTAssertEqual(e.afterMinDb, f["defaults"]!["after_min_db"]!.number!)
    }

    // MARK: test_early_stt.py

    static let rate = 24000

    static func voiced(_ ms: Int, _ rate: Int = rate) -> [UInt8] {
        Array([[UInt8]](repeating: [0x00, 0x10, 0x00, 0xF0], count: rate * ms / 1000 / 2).joined())
    }

    static func quiet(_ ms: Int) -> [UInt8] { [UInt8](repeating: 0, count: 2 * (rate * ms / 1000)) }

    static func tone(_ ms: Int, _ dbfs: Double, hz: Double = 200) -> [UInt8] {
        let amp = 32768 * pow(10, dbfs / 20) * 2.0.squareRoot()
        var out: [UInt8] = []
        for i in 0..<(rate * ms / 1000) { S.push(&out, Int(amp * sin(2 * Double.pi * hz * Double(i) / Double(rate)))) }
        return out
    }

    /// `CountingSTT`. `held`: its calls wait until `open()`, as an asyncio task waits for the loop while a test
    /// feeds without awaiting (Swift would run it at once, on another thread).
    final class CountingSTT: STT, @unchecked Sendable {
        let name = "fake:counting"
        let text: String, delayNs: UInt64, fail: Bool
        let lock = NSLock()
        private var _calls: [Int] = []
        private var isOpen: Bool
        private var waiting: [CheckedContinuation<Void, Never>] = []

        init(text: String = "search for jev", delayNs: UInt64 = 0, fail: Bool = false, held: Bool = false) {
            self.text = text
            self.delayNs = delayNs
            self.fail = fail
            isOpen = !held
        }

        var calls: [Int] { lock.withLock { _calls } }

        func open() {
            let w = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                isOpen = true
                defer { waiting = [] }
                return waiting
            }
            for c in w { c.resume() }
        }

        func transcribe(_ pcm: [UInt8], _ rate: Int) async throws -> String {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock()
                if isOpen {
                    lock.unlock()
                    c.resume()
                } else {
                    waiting.append(c)
                    lock.unlock()
                }
            }
            lock.withLock { _calls.append(pcm.count) }
            if delayNs > 0 { try await Task.sleep(nanoseconds: delayNs) }
            if fail { throw ScriptSTTError() }
            return text
        }
    }

    /// `feed_all`: 20 ms pieces, the way a microphone delivers them.
    @discardableResult
    static func feedAll(_ early: EarlyTranscriber, _ chunks: [[UInt8]]) -> [UInt8] {
        var audio: [UInt8] = []
        let step = rate * 2 / 50
        for c in chunks {
            var i = 0
            while i < c.count {
                let piece = Array(c[i..<min(c.count, i + step)])
                audio += piece
                early.feed(piece, audio)
                i += step
            }
        }
        return audio
    }

    func testPauseThenReleaseUsesTheEarlyTranscript() async {
        let stt = CountingSTT(held: true)
        let early = EarlyTranscriber(stt, Self.rate)
        let speech = Self.voiced(600)
        Self.feedAll(early, [speech, Self.quiet(400)])
        XCTAssertEqual(early.stats.started, 1)
        stt.open()
        let text = await early.take()
        XCTAssertEqual(text, "search for jev")
        // Transcribed once, as soon as the pause was long enough: the speech and the 250 ms of quiet that showed the
        // pause, not the rest.
        XCTAssertEqual(stt.calls.count, 1)
        XCTAssertTrue(speech.count < stt.calls[0] && stt.calls[0] < speech.count + Self.quiet(400).count)
        XCTAssertEqual(early.stats.used, 1)
    }

    func testSpeakingAgainAfterThePauseDiscardsTheEarlyTranscript() async {
        let stt = CountingSTT(held: true)
        let early = EarlyTranscriber(stt, Self.rate)
        Self.feedAll(early, [Self.voiced(600), Self.quiet(300), Self.voiced(400)])
        XCTAssertTrue(early.stats.started == 1 && early.stats.discarded == 1)
        stt.open()
        let text = await early.take()
        XCTAssertNil(text)
    }

    func testASoftLastWordOverAFanDropsTheEarlyTranscript() async {
        let stt = CountingSTT(held: true)
        let early = EarlyTranscriber(stt, Self.rate)
        let fan = { (ms: Int) in Self.tone(ms, -48, hz: 120) }
        let audio = Self.feedAll(early, [fan(1000), Self.tone(800, -30), fan(500), Self.tone(600, -40), fan(400)])
        XCTAssertEqual(audio.count, 158_400)
        XCTAssertTrue(early.stats.started >= 1 && early.stats.discarded >= 1)
        stt.open()
        let text = await early.take()
        XCTAssertNil(text) // the caller transcribes all 158,400 bytes
    }

    func testTheFanAloneAfterThePauseKeepsTheEarlyTranscript() async {
        let stt = CountingSTT(held: true)
        let early = EarlyTranscriber(stt, Self.rate)
        let fan = { (ms: Int) in Self.tone(ms, -48, hz: 120) }
        Self.feedAll(early, [fan(1000), Self.tone(800, -30), fan(900)])
        stt.open()
        let text = await early.take()
        XCTAssertEqual(text, "search for jev")
        XCTAssertEqual(stt.calls.count, 1)
    }

    func testASoftLastWordInAQuietRoomDropsTheEarlyTranscript() async {
        let stt = CountingSTT(held: true)
        let early = EarlyTranscriber(stt, Self.rate)
        Self.feedAll(early, [Self.quiet(300), Self.tone(800, -30), Self.quiet(400), Self.tone(500, -50), Self.quiet(300)])
        stt.open()
        let text = await early.take()
        XCTAssertNil(text)
    }

    func testASecondPauseStartsANewEarlyRun() async throws {
        let early = EarlyTranscriber(CountingSTT(), Self.rate)
        Self.feedAll(early, [Self.voiced(500), Self.quiet(300)])
        for _ in 0..<500 where early.taskState != "done" { try await Task.sleep(nanoseconds: 2_000_000) } // finishes
        Self.feedAll(early, [Self.voiced(400), Self.quiet(300)])
        XCTAssertEqual(early.stats.started, 2)
        let text = await early.take()
        XCTAssertEqual(text, "search for jev")
    }

    func testSilenceAloneNeverStartsATranscription() async {
        let stt = CountingSTT()
        let early = EarlyTranscriber(stt, Self.rate)
        Self.feedAll(early, [Self.quiet(2000)])
        let text = await early.take()
        XCTAssertNil(text)
        XCTAssertEqual(stt.calls, [])
    }

    func testAFailedEarlyRunFallsBackToTheFullTranscription() async {
        let stt = CountingSTT(fail: true, held: true)
        let early = EarlyTranscriber(stt, Self.rate)
        Self.feedAll(early, [Self.voiced(500), Self.quiet(300)])
        stt.open()
        let text = await early.take()
        XCTAssertNil(text)
    }

    func testAutoIsOnOnlyWhenSpeechStaysOnThisComputer() throws {
        for (stt, mode, expected) in [("openai:gpt-4o-mini-transcribe", "auto", false), ("whisper-local", "auto", true),
                                      ("whisper:small", "auto", true), ("openai:gpt-4o-mini-transcribe", "on", true),
                                      ("whisper-local", "off", false)] {
            let cfg = Config(stt: stt)
            cfg.sttEarly = mode
            XCTAssertEqual(try STAudioEarly.earlyEnabled(cfg), expected, "\(stt) \(mode)")
        }
    }

    func testAnUnknownSettingIsAnError() {
        let cfg = Config()
        cfg.sttEarly = "sometimes"
        XCTAssertThrowsError(try STAudioEarly.earlyEnabled(cfg))
    }

    func testWhisperLocalAndLocalModelsKeepVoiceLocal() {
        XCTAssertTrue(STAudioSTT.voiceStaysLocal(Config(stt: "whisper-local")))
        XCTAssertFalse(STAudioSTT.voiceStaysLocal(Config()))
        for spec in ["parakeet:v3", "canary:180m-flash", "whisper:small", "whisper:turbo"] {
            XCTAssertTrue(STAudioSTT.voiceStaysLocal(Config(stt: spec)), spec)
        }
    }

    /// test_voice_pipeline_transcribes_the_final_during_the_hangover, with voice.py's VAD + early glue written out:
    /// the early run starts in the pause before the VAD's 500 ms hangover closes the utterance, and the final
    /// transcript is that run's (one STT call).
    func testVoicePipelineTranscribesTheFinalDuringTheHangover() async throws {
        let stt = CountingSTT()
        let rate = 16000
        let vad = EnergyVAD(rate: rate)
        var early: EarlyTranscriber?
        var finals: [String] = []
        let stream = [UInt8](repeating: 0, count: 6400) + Self.voiced(700, rate) + [UInt8](repeating: 0, count: 28800)
        var i = 0
        while i < stream.count {
            let pcm = Array(stream[i..<min(stream.count, i + 640)])
            i += 640
            var fed = false
            for ev in vad.feed(pcm) {
                if ev.kind == "start" {
                    early = EarlyTranscriber(stt, rate, noiseDb: vad.noiseDb)
                    fed = true
                } else {
                    if let e = early, !fed {
                        e.feed(pcm, ev.pcm)
                        fed = true
                    }
                    if ev.kind == "end" {
                        let e = early
                        early = nil
                        var text = await e?.take()
                        if text == nil, STAudioUtterance.heardSpeech(ev.pcm, rate) {
                            text = try await stt.transcribe(ev.pcm, rate)
                        }
                        finals.append(STAudioUtterance.cleanTranscript(text))
                    }
                }
            }
            if let e = early, !fed { e.feed(pcm, audio: { vad.utterance() }) }
            try await Task.sleep(nanoseconds: 100_000)
        }
        XCTAssertEqual(finals, ["search for jev"])
        XCTAssertEqual(stt.calls.count, 1)
    }
}
