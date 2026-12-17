import Foundation
import StarlingBrain
@testable import VoiceKit
import XCTest

final class HeardLog: @unchecked Sendable {
    let lock = NSLock(); var items: [String] = []
    func add(_ s: String) { lock.withLock { items.append(s) } }
}

/// intent_complete answered by a fixed probability.
final class FixedDecider: Decider, @unchecked Sendable {
    let p: Double
    init(_ p: Double) { self.p = p }
    var name: String { "fixed" }
    func decide(_ questions: [Question], text: String, images: [Frame], state: STPyJSON?) async throws -> [Answer] {
        questions.map { Answer($0.name, $0.kind, probability: p) }
    }
}

final class CommandVoiceTests: XCTestCase {
    func speech(_ seconds: Double, rate: Int, loud: Bool) -> [Float] {
        var x: UInt64 = 12345
        return (0..<Int(seconds * Double(rate))).map { _ in
            x = x &* 6364136223846793005 &+ 1442695040888963407
            let r = Float(Int64(bitPattern: x >> 1) % 2000 - 1000) / 1000
            return loud ? r * 0.3 : r * 0.0005
        }
    }

    /// The words so far: four for under two seconds of sound, the whole request after that.
    final class Words: STT, @unchecked Sendable {
        var name: String { "words" }
        func transcribe(_ pcm: [UInt8], _ rate: Int) async throws -> String {
            pcm.count >= 2 * 2 * rate ? "open the downloads folder in finder" : "open the downloads folder"
        }
    }

    /// A press: what it hands on arrives on `heard`.
    func press(_ decider: CommandKeyDecider) async -> (CommandVoice, AsyncStream<String>) {
        let (heard, cont) = AsyncStream<String>.makeStream()
        let voice = await MainActor.run {
            CommandVoice(stt: Words(), online: false, decider: decider,
                         heard: { h in
                             switch h { case .start(let t): cont.yield("start:" + t); case .update(let t): cont.yield("update:" + t) }
                         }, log: { _ in })
        }
        return (voice, heard)
    }

    /// Quiet, a second and a half of speech (the speaker still talking), then the rest of it and quiet.
    func audio() -> (first: [Float], rest: [Float]) {
        (speech(0.3, rate: 48_000, loud: false) + speech(1.5, rate: 48_000, loud: true),
         speech(1.0, rate: 48_000, loud: true) + speech(0.3, rate: 48_000, loud: false))
    }

    func push(_ voice: CommandVoice, _ samples: [Float]) {
        var i = 0
        while i < samples.count {
            let end = min(samples.count, i + 4_800)
            voice.listen(Array(samples[i..<end]), rate: 48_000)
            i = end
        }
    }

    /// The next thing handed on, or nil after `seconds`.
    func next(_ heard: AsyncStream<String>, within seconds: Double) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask { var it = heard.makeAsyncIterator(); return await it.next() }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    func testWithoutAModelTheCommandStartsOnTheFinalWords() async {
        let (voice, heard) = await press(CommandKeyDecider(inner: nil, keys: { _ in nil }))
        let (first, rest) = audio()
        push(voice, first + rest)
        let ended = await voice.finish()
        XCTAssertTrue(ended.started)
        let got = await next(heard, within: 5)
        XCTAssertEqual(got, "start:open the downloads folder in finder")
        XCTAssertEqual(ended.events.map(\.kind).filter { $0 != "partial" }, ["final"])
    }

    func testWithAModelItActsWhileYouSpeakAndTheFinalUpdates() async {
        let (voice, heard) = await press(CommandKeyDecider(inner: FixedDecider(0.9), keys: { _ in nil }))
        let (first, rest) = audio()
        // The partial due after a second of speech is complete enough: the command starts before the rest arrives.
        push(voice, first)
        let early = await next(heard, within: 30)
        XCTAssertEqual(early, "start:open the downloads folder")
        push(voice, rest)
        let ended = await voice.finish()
        XCTAssertTrue(ended.started)
        let final = await next(heard, within: 5)
        XCTAssertEqual(final, "update:open the downloads folder in finder")
        XCTAssertTrue(ended.events.contains { $0.kind == "intent" })
    }

    func testSilenceHandsNothingOn() async {
        let log = HeardLog()
        let voice = await MainActor.run {
            CommandVoice(stt: FakeSTT("x"), online: false, decider: CommandKeyDecider(inner: nil, keys: { _ in nil }),
                         heard: { _ in log.add("heard") }, log: { _ in })
        }
        voice.listen(speech(1.0, rate: 16_000, loud: false), rate: 16_000)
        let ended = await voice.finish()
        XCTAssertFalse(ended.started)
        XCTAssertEqual(log.items, [])
    }

    func testCancelHandsNothingOn() async {
        let log = HeardLog()
        let voice = await MainActor.run {
            CommandVoice(stt: FakeSTT("open the downloads folder"), online: false,
                         decider: CommandKeyDecider(inner: nil, keys: { _ in nil }),
                         heard: { _ in log.add("heard") }, log: { _ in })
        }
        voice.listen(speech(2.0, rate: 16_000, loud: true) + speech(0.6, rate: 16_000, loud: false), rate: 16_000)
        voice.cancel()
        _ = await voice.finish()  // the pipeline has ended: anything it would hand on was handed on by now
        XCTAssertEqual(log.items, [])
    }

    func testThePCMRoundTrips() {
        let back = CommandVoiceAudio.floats(CommandVoiceAudio.pcm16([0, 0.5, -0.5, 2]))
        XCTAssertEqual(back.count, 4)
        XCTAssertEqual(back[1], 0.5, accuracy: 1e-3)
        XCTAssertEqual(back[3], 1, accuracy: 1e-3)
    }
}
