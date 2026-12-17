// Brain/StreamGuard.swift against the Python: every feed of brain_stream_guard.json
// (docs/starling-port/recorders/brain_stream_guard.py) and the guard tests of tests/test_stream_repeats.py.

import StarlingBrain
import XCTest

final class BrainStreamGuardTests: XCTestCase {
    func testEveryRecordedFeedMatchesThePython() throws {
        let fx = try FoundationsFixtures.load("brain_stream_guard")
        XCTAssertEqual(fx["max_pending"]?.int, STBrainStreamGuard.MAX_PENDING)
        let cases = fx["cases"]?.array ?? []
        XCTAssertGreaterThan(cases.count, 4000)
        var bad = 0
        for (i, c) in cases.enumerated() {
            let g = StreamGuard()
            var out: [String] = []
            for ch in c["chunks"]?.array ?? [] {
                if let s = ch.string {
                    out.append(g.feed(.text(s)))
                } else {
                    let a = ch.array!
                    out.append(g.feed(a[0].string!, offset: a[1].int!, attempt: a[2].int!))
                }
            }
            let s = c["state"]!.array!
            let ok = out == (c["out"]?.array ?? []).map { $0.string! } && g.text == s[0].string!
                && g.attempt == s[1].int! && g.repeats == s[2].int! && g.reordered == s[3].int!
                && g.restarts == s[4].int! && g.missing == s[5].int! && g.diverged == s[6].string
            if !ok {
                bad += 1
                if bad < 5 { XCTFail("case \(i): \(out) vs \(c["out"]!) state \(s)") }
            }
        }
        XCTAssertEqual(bad, 0)
    }

    static let plan = "click 100 200\ntype \"cats\"\nclick 300 400\npress return\ndone \"searched\"\n"

    func through(_ chunks: [StreamChunk]) -> (String, StreamGuard) {
        let g = StreamGuard()
        return (chunks.map { g.feed($0) }.joined(), g)
    }

    func testUnreliableDeliveryComesOutOnceAndInOrder() {
        for seed in 0..<40 {
            let chunks = STProvidersFake.unreliable(Self.plan, chunk: 4, seed: seed).map { StreamChunk.delta($0) }
            XCTAssertNotEqual(chunks.map(\.text).joined(), Self.plan)
            let (text, g) = through(chunks)
            XCTAssertEqual(text, Self.plan)
            XCTAssertTrue(g.missing == 0 && g.diverged == nil && g.repeats + g.reordered > 0)
        }
    }

    func testAReplyStartedOverRunsOnlyWhatIsNew() {
        for seed in 0..<20 {
            let (text, g) = through(STProvidersFake.unreliable(Self.plan, chunk: 4, seed: seed, restartAfter: 6)
                .map { .delta($0) })
            XCTAssertEqual(text, Self.plan)
            XCTAssertTrue(g.restarts == 1 && g.diverged == nil)
        }
    }

    func testRestartsGapsAndRepeats() {
        var (text, g) = through([.delta(Delta("click 100 200\n", 0)), .delta(Delta("type ", 14)),
                                 .delta(Delta("click 999 999\n", 0, 1))])
        XCTAssertEqual(text, "click 100 200\ntype ")
        XCTAssertTrue(g.diverged?.contains("different lines") ?? false)
        (text, g) = through([.delta(Delta("click 1 1\n", 0)), .delta(Delta("click 2 2\n", 0))])
        XCTAssertTrue(text == "click 1 1\n" && g.diverged != nil)
        (text, g) = through([.delta(Delta("click 1 1\n", 0)), .delta(Delta("click 3 3\n", 20))])
        XCTAssertTrue(text == "click 1 1\n" && g.missing == 1)
        (text, g) = through([.delta(Delta("click 1 1\n", 0, 1)), .delta(Delta("click 1 1\n", 0, 0))])
        XCTAssertTrue(text == "click 1 1\n" && g.repeats == 1)
        (text, _) = through([.text("scroll 1 1 0 300\n"), .text("scroll 1 1 0 300\n")])
        XCTAssertEqual(text, "scroll 1 1 0 300\nscroll 1 1 0 300\n")
        let p = StreamGuard()
        for i in 0..<300 { _ = p.feed(.delta(Delta("x", 10 + i))) }
        XCTAssertEqual(p.diverged, "too many chunks out of order")
    }
}
