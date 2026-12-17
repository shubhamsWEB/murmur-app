// Audio/Sources.swift held to the fixture audio_sources.json (recorded from the Python's audio/sources.py by
// docs/starling-port/recorders/audio_sources.py), plus test_audio_cli.py's WAV, resample, home-path and VAD tests.

import Foundation
import XCTest
@testable import StarlingBrain

final class AudioSourcesTests: XCTestCase {
    typealias S = AudioSupport
    typealias A = STAudioSources

    static func outcome(_ f: () throws -> ([UInt8], Int)) -> STPyJSON {
        do {
            let (pcm, rate) = try f()
            return .object(STPyDict([("len", .int(pcm.count)), ("hash", .string(S.fnv(pcm))), ("rate", .int(rate))]))
        } catch let e as WavError {
            return .object(STPyDict([("error", .array([.string(e.typeName), .string(e.message)]))]))
        } catch {
            return .string("\(error)")
        }
    }

    func testReadWavMatchesPython() throws {
        let f = try S.load("audio_sources")
        let reads = f["reads"]!.array!
        XCTAssertGreaterThan(reads.count, 300)
        for r in reads {
            let blob = S.b64(r.array![0].string!)
            let got = Self.outcome { try A.readWav(bytes: blob) }
            XCTAssertEqual(got, r.array![1], S.label(r.array![1]))
        }
        XCTAssertEqual(f["chunk_ms"]!.int!, A.chunkMs)
    }

    func testWriteWavMatchesPython() throws {
        let f = try S.load("audio_sources")
        for w in f["writes"]!.array! {
            let a = w.array!
            let got: STPyJSON
            do {
                let b = try A.wavBytes(S.b64(a[0].string!), a[1].int!)
                got = .object(STPyDict([("len", .int(b.count)), ("hash", .string(S.fnv(b)))]))
            } catch let e as WavError {
                got = .object(STPyDict([("error", .array([.string(e.typeName), .string(e.message)]))]))
            }
            XCTAssertEqual(got, a[2], "\(a[1])")
        }
    }

    func testResampleMatchesPython() throws {
        let f = try S.load("audio_sources")
        let cases = f["resample"]!.array!
        XCTAssertGreaterThan(cases.count, 400)
        for c in cases {
            let a = c.array!
            let out = A.resample(S.b64(a[0].string!), a[1].int!, a[2].int!)
            XCTAssertEqual(out.count, a[3].int!, "\(a[1]) -> \(a[2])")
            XCTAssertEqual(S.fnv(out), a[4].string!, "\(a[1]) -> \(a[2])")
        }
    }

    static func tone(_ s: Double) -> [UInt8] {
        var out: [UInt8] = []
        for i in 0..<Int(16000 * s) { S.push(&out, Int(8000 * sin(2 * Double.pi * 220 * Double(i) / 16000))) }
        return out
    }

    func testWavRoundtripAndResample() throws {
        let dir = try FoundationsFixtures.tempDir()
        let path = dir.appendingPathComponent("a.wav").path
        try A.writeWav(path, Self.tone(0.2), 16000)
        let (pcm, rate) = try A.readWav(path)
        XCTAssertEqual(rate, 16000)
        XCTAssertEqual(pcm.count, Self.tone(0.2).count)
        XCTAssertLessThanOrEqual(abs(Double(A.resample(pcm, 16000, 24000).count) / 2 - 0.2 * 24000), 2)
    }

    func testVadWavHangoverUsesActualSamples() async throws {
        let dir = try FoundationsFixtures.tempDir()
        let rate = 22050, chunk = 22050 * 30 / 1000
        let path = dir.appendingPathComponent("speech.wav").path
        var pcm: [UInt8] = []
        for _ in 0..<(4 * chunk) { pcm += [0x00, 0x20] }
        try A.writeWav(path, pcm + [UInt8](repeating: 0, count: 2 * 17 * chunk), rate)
        let vad = EnergyVAD(rate: rate)
        var events: [String] = [], times: [Double] = []
        for try await (c, _) in A.wavChunks(path, realtime: false) {
            for e in vad.feed(c) where e.kind != "speech" {
                events.append(e.kind)
                times.append(e.t)
            }
        }
        XCTAssertEqual(events, ["start", "end"])
        XCTAssertEqual(times, [4 * Double(chunk) / Double(rate), 21 * Double(chunk) / Double(rate)])
    }

    func testVoiceFileHomePathsAndMissingFile() async throws {
        let dir = try FoundationsFixtures.tempDir()
        let home = dir.appendingPathComponent("Test 名")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let env = ["HOME": home.path]
        let t = Self.tone(0.01)
        try A.writeWav(home.appendingPathComponent("voice sample.wav").path, t, 16000)
        try A.writeWav(home.appendingPathComponent("request.wav").path, t, 16000)
        for arg in ["~/voice sample.wav", "~/request.wav"] {
            var got: [([UInt8], Int)] = []
            for try await c in A.wavChunks(arg, realtime: false, environment: env) { got.append(c) }
            XCTAssertEqual(got.count, 1)
            XCTAssertEqual(got[0].0, t)
        }
        try FileManager.default.removeItem(at: home.appendingPathComponent("request.wav"))
        do {
            for try await _ in A.wavChunks("~/request.wav", realtime: false, environment: env) {}
            XCTFail("no error")
        } catch let e as WavError {
            XCTAssertEqual(e.filename, "~/request.wav")
            XCTAssertEqual(e.message, "[Errno 2] No such file or directory: '~/request.wav'")
        }
    }

    final class FakeMic: Microphone, @unchecked Sendable {
        var sink: (@Sendable ([UInt8]) -> Void)?
        struct Handle: MicrophoneStream { func stop() {} }
        func start(rate: Int, blocksize: Int, sink: @escaping @Sendable ([UInt8]) -> Void) throws -> any MicrophoneStream {
            XCTAssertEqual(blocksize, 480)
            self.sink = sink
            return Handle()
        }
    }

    func testMicChunksYieldWhatTheMicrophoneDelivers() async throws {
        let mic = FakeMic()
        let s = try A.micChunks(mic)
        mic.sink!([1, 2, 3, 4])
        var it = s.makeAsyncIterator()
        let first = await it.next()
        XCTAssertEqual(first?.0, [1, 2, 3, 4])
        XCTAssertEqual(first?.1, 16000)
    }
}
