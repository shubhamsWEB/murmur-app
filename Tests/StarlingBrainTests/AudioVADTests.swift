// Audio/VAD.swift held to the fixtures audio_vad.json and audio_vad_sweeps.json (recorded from the Python's
// audio/vad.py by docs/starling-port/recorders/audio_vad.py), plus the Python's own VAD tests (test_audio_cli.py,
// test_vad_empty_frame.py, test_vad_noise_escape.py, test_voice_snapshots.py).

import Foundation
import XCTest
@testable import StarlingBrain

final class AudioVADTests: XCTestCase {
    typealias S = AudioSupport

    func testRmsDbfsMatchesPython() throws {
        let f = try S.load("audio_vad")
        let cases = f["rms"]!.array!
        XCTAssertGreaterThan(cases.count, 400)
        for c in cases {
            let got = STAudioVAD.rmsDbfs(S.build(c.array![0]))
            let want = S.unbits(c.array![1])
            XCTAssertTrue(S.sameDb(got, want), "\(c.array![0]): \(got) vs \(want)")
        }
    }

    func testIntTrueDivRoundsLikePython() throws {
        let f = try S.load("audio_vad")
        var checked = 0
        for c in f["int_true_div"]!.array! {
            // Swift's rms holds the sum in 64 bits (2**34 full-scale samples): only those cases apply.
            guard let a = UInt64(c.array![0].string!), let b = UInt64(c.array![1].string!) else { continue }
            XCTAssertEqual(S.bits(STAudioVAD.intTrueDiv(a, b)), c.array![2].string!, "\(a) / \(b)")
            checked += 1
        }
        XCTAssertGreaterThan(checked, 100)
    }

    static func vad(_ p: STPyJSON) -> EnergyVAD {
        let v = EnergyVAD()
        for (k, x) in p.object! {
            switch k {
            case "rate": v.rate = x.int!
            case "margin_db": v.marginDb = x.number!
            case "min_db": v.minDb = x.number!
            case "start_ms": v.startMs = x.int!
            case "hangover_ms": v.hangoverMs = x.int!
            case "noise_escape_ms": v.noiseEscapeMs = x.int!
            case "noise_escape_db": v.noiseEscapeDb = x.number!
            case "noise_steady_db": v.noiseSteadyDb = x.number!
            case "max_utterance_s": v.maxUtteranceS = x.number!
            case "noise_db": v.noiseDb = x.number!
            default: XCTFail("unknown param \(k)")
            }
        }
        return v
    }

    static func state(_ v: EnergyVAD) -> STPyJSON {
        .array([.string(S.bits(v.noiseDb)), .int(v.voicedSamples), .int(v.silentSamples), .int(v.steadySamples),
                .string(S.bits(v.steadyLo)), .string(S.bits(v.steadyHi)), .string(S.bits(v.peakDb)), .bool(v.active),
                .int(v.buf.count), .int(v.pre.count), .int(v.totalSamples)])
    }

    static func events(_ evs: [VADEvent]) -> STPyJSON {
        .array(evs.map { .array([.string($0.kind), .int($0.pcm.count), .string(S.fnv($0.pcm)), .string(S.bits($0.t))]) })
    }

    /// Replays one recorded case; the state must match after every feed, flush and utterance().
    @discardableResult
    static func replay(_ name: String, _ c: STPyJSON, _ signals: STPyJSON?) -> Int {
        let v = vad(c["params"]!)
        let pcm = S.build(c["stream"]!, signals)
        let trace = c["trace"]!.array!
        var pos = 0, row = 0
        func check(_ got: STPyJSON) {
            if row < trace.count, !S.sameRow(got, trace[row]) {
                XCTFail("\(name): row \(row): \(S.label(got)) vs \(S.label(trace[row]))")
            }
            row += 1
        }
        func feed(_ n: Int, _ emit: Bool) {
            let evs = v.feed(Array(pcm[pos..<pos + n]), emitSpeech: emit)
            pos += n
            check(.array([events(evs), state(v)]))
        }
        for op in c["ops"]!.array! {
            let o = op.array!
            switch o[0].string! {
            case "f": feed(o[1].int!, o[2].int! != 0)
            case "fs":
                let total = o[1].int!, piece = o[2].int!
                var i = 0
                while i < total {
                    feed(min(piece, total - i), o[3].int! != 0)
                    i += piece
                }
            case "flush": check(.array([events(v.flush()), state(v)]))
            case "utt":
                let u = v.utterance()
                check(.array([.string("utt"), .int(u.count), .string(S.fnv(u))]))
            default: XCTFail("unknown op")
            }
        }
        XCTAssertEqual(row, trace.count, name)
        return row
    }

    func testRecordedStreamsMatch() throws {
        let f = try S.load("audio_vad")
        var rows = 0
        for (name, c) in f["cases"]!.object! { rows += Self.replay(name, c, f["signals"]) }
        XCTAssertGreaterThan(rows, 1000)
    }

    func testRandomStreamsMatch() throws {
        let f = try S.load("audio_vad_sweeps")
        let cases = f["cases"]!.array!
        XCTAssertEqual(cases.count, 70)
        for (i, c) in cases.enumerated() { Self.replay("sweep \(i)", c, nil) }
    }

    // MARK: the Python tests

    static let rate = 16000

    static func tone(_ seconds: Double, amp: Double = 8000, freq: Double = 220) -> [UInt8] {
        var out: [UInt8] = []
        for i in 0..<Int(Double(rate) * seconds) {
            S.push(&out, Int(amp * sin(2 * Double.pi * freq * Double(i) / Double(rate))))
        }
        return out
    }

    static func silence(_ seconds: Double) -> [UInt8] { [UInt8](repeating: 0, count: 2 * Int(Double(rate) * seconds)) }

    static func fan(_ seconds: Double, seed: Int) -> [UInt8] {
        S.build(.array([.object(STPyDict([("lcg", .int(seed)), ("n", .int(Int(Double(rate) * seconds))), ("a", .int(1100))]))]))
    }

    static func boundaries(_ pcm: [UInt8], _ vad: EnergyVAD = EnergyVAD(rate: rate), chunkMs: Int = 40) -> [(String, Double)] {
        let step = rate * chunkMs / 1000 * 2
        var out: [(String, Double)] = []
        var i = 0
        while i < pcm.count {
            for e in vad.feed(Array(pcm[i..<min(pcm.count, i + step)])) where e.kind != "speech" {
                out.append((e.kind, (e.t * 1000).rounded() / 1000))
            }
            i += step
        }
        return out
    }

    func testVadFindsOneUtterance() {
        let vad = EnergyVAD(rate: Self.rate)
        let pcm = Self.silence(0.5) + Self.tone(1.0) + Self.silence(1.0)
        var events: [VADEvent] = []
        var i = 0
        while i < pcm.count {
            events += vad.feed(Array(pcm[i..<min(pcm.count, i + 960)]))
            i += 960
        }
        XCTAssertEqual(events.filter { $0.kind != "speech" }.map(\.kind), ["start", "end"])
        let secs = Double(events.first { $0.kind == "end" }!.pcm.count) / 2 / Double(Self.rate)
        XCTAssertTrue(0.9 < secs && secs < 2.0)
    }

    func testVadWavHangoverUsesActualSamples() {
        let rate = 22050, chunk = 22050 * 30 / 1000
        var pcm: [UInt8] = []
        for _ in 0..<(4 * chunk) { pcm += [0x00, 0x20] }
        pcm += [UInt8](repeating: 0, count: 2 * 17 * chunk)
        let vad = EnergyVAD(rate: rate)
        var events: [String] = [], times: [Double] = []
        var i = 0
        while i < pcm.count {
            for e in vad.feed(Array(pcm[i..<min(pcm.count, i + 2 * chunk)])) where e.kind != "speech" {
                events.append(e.kind)
                times.append(e.t)
            }
            i += 2 * chunk
        }
        XCTAssertEqual(events, ["start", "end"])
        XCTAssertEqual(times, [4 * Double(chunk) / Double(rate), 21 * Double(chunk) / Double(rate)])
    }

    func testVadCountsPartialMillisecondsAtThresholds() {
        let vad = EnergyVAD(rate: 44100)
        let voiced: [UInt8] = [0x00, 0x20]
        XCTAssertTrue(vad.feed(Array([[UInt8]](repeating: voiced, count: 3968).joined())).isEmpty)
        let start = vad.feed(voiced)
        XCTAssertEqual(start.map(\.kind), ["start"])
        XCTAssertEqual(start[0].t, 0.09)
        let speech = vad.feed([UInt8](repeating: 0, count: 2 * 22049))
        XCTAssertEqual(speech.map(\.kind), ["speech"])
        let last = vad.feed([0, 0])
        XCTAssertEqual(last.map(\.kind), ["speech", "end"])
        XCTAssertEqual(last.map(\.t), [0.59, 0.59])
    }

    func testVadFlushTimestampIncludesIdleSamples() {
        let vad = EnergyVAD(rate: Self.rate)
        for _ in 0..<1000 { _ = vad.feed([UInt8](repeating: 0, count: 34)) }
        _ = vad.feed(Self.tone(0.09))
        XCTAssertEqual(vad.flush()[0].t, (17000.0 + 1440.0) / Double(Self.rate))
    }

    func testEmptyFrameDoesNotResetSpeechOnsetOrRepeatPartial() {
        let vad = EnergyVAD(rate: 1000, startMs: 20)
        let pcm = Array([[UInt8]](repeating: [0x00, 0x20], count: 10).joined())
        XCTAssertTrue(vad.feed(pcm).isEmpty)
        XCTAssertTrue(vad.feed([]).isEmpty)
        let start = vad.feed(pcm)
        XCTAssertEqual(start.map(\.kind), ["start"])
        XCTAssertEqual(start[0].t, 0.02)
        XCTAssertTrue(vad.feed([]).isEmpty)
        XCTAssertEqual(vad.flush()[0].pcm, pcm + pcm)
    }

    func testDirectVadCallersStillReceiveSpeechSnapshots() {
        let speech = Array([[UInt8]](repeating: [0x00, 0x20], count: 1600).joined())
        let silence = [UInt8](repeating: 0, count: Self.rate)
        let vad = EnergyVAD(rate: Self.rate)
        XCTAssertEqual(vad.feed(speech).map(\.kind), ["start"])
        let early = vad.feed(speech)
        let rest = vad.feed(silence)
        XCTAssertEqual(early.map(\.kind) + rest.map(\.kind), ["speech", "speech", "end"])
        XCTAssertEqual(early[0].pcm, speech + speech)
        XCTAssertEqual(rest[0].pcm, speech + speech + silence)
        XCTAssertEqual(rest[1].pcm, rest[0].pcm)
    }

    func testAFanAfterSpeechEndsTheUtterance() {
        let pcm = Self.silence(0.3) + Self.tone(1.0) + Self.fan(4.0, seed: 3)
        let events = Self.boundaries(pcm)
        XCTAssertEqual(events.map(\.0), ["start", "end"])
        XCTAssertTrue((1.3 + 0.7...1.3 + 0.9).contains(events[1].1), "\(events)")
        XCTAssertEqual(Self.boundaries(pcm + Self.tone(1.0) + Self.fan(2.0, seed: 4)).map(\.0), ["start", "end", "start", "end"])
        XCTAssertEqual(Self.boundaries(pcm, EnergyVAD(rate: Self.rate, noiseEscapeMs: 0)).map(\.0), ["start"])
    }

    func testSilenceStillEndsAfterTheHangover() {
        let events = Self.boundaries(Self.silence(0.3) + Self.tone(1.0) + Self.silence(1.5))
        XCTAssertEqual(events.map(\.0), ["start", "end"])
        XCTAssertTrue((1.3 + 0.48...1.3 + 0.56).contains(events[1].1))
    }

    func testSpeechLoudSoundNeverEscapes() {
        let events = Self.boundaries(Self.silence(0.3) + Self.tone(2.0) + Self.silence(1.0))
        XCTAssertEqual(events.map(\.0), ["start", "end"])
        XCTAssertGreaterThanOrEqual(events[1].1, 2.3 + 0.48)
    }
}
