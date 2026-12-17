// Tests for Clock.swift, the port of starling/clock.py (Starling @ e369e3e, MIT): the recorded fixture
// (docs/starling-port/recorders/clock.py) and the session clock's behaviour.

import Foundation
import XCTest
@testable import StarlingBrain

final class ClockTests: XCTestCase {
    func testMsAndTimingsFixture() throws {
        let f = try FoundationsFixtures.load("clock")
        XCTAssertEqual(STClock.clocks, FoundationsFixtures.strings(f["clocks"]))
        for c in f["ms"]!.array! {
            let out = STClock.ms(c["a"]?.number, c["b"]?.number)
            XCTAssertEqual(out, c["out"]?.number, FoundationsFixtures.label(c))
        }
        let marks = ["frame_t", "request_t", "headers_t", "line_start_t", "line_done_t", "dispatched_t",
                     "app_response_t", "feedback_t"]
        for c in f["timings"]!.array! {
            let m = c["marks"]!
            let t = ActionTiming(turn: 3, index: 1, command: "click 10 10", frameT: m[marks[0]]?.number,
                                 requestT: m[marks[1]]?.number, headersT: m[marks[2]]?.number,
                                 lineStartT: m[marks[3]]?.number, lineDoneT: m[marks[4]]?.number,
                                 dispatchedT: m[marks[5]]?.number, appResponseT: m[marks[6]]?.number,
                                 feedbackT: m[marks[7]]?.number, extra: ["verdict": "allow", "n": 2])
            let label = FoundationsFixtures.label(m)
            let clocks = c["clocks"]!.object!
            XCTAssertEqual(t.clockList().map(\.0), clocks.keys, label)
            for (name, v) in t.clockList() { XCTAssertEqual(v, clocks[name]?.number, "\(label) \(name)") }
            XCTAssertEqual(t.format(), c["format"]!.string!, label)
            XCTAssertEqual(STPyJSON.object(t.toDict()), c["to_dict"]!, label)
            XCTAssertEqual(t.toDict().keys, c["to_dict"]!.object!.keys, label)
        }
    }

    func testSessionClock() {
        final class Box: @unchecked Sendable { var now = 100.0 }
        let box = Box()
        let clock = SessionClock(monotonic: { box.now }, wall: { 1_700_000_000.0 })
        XCTAssertEqual(clock.now(), 0)
        box.now = 101.5
        XCTAssertEqual(clock.now(), 1.5)
        XCTAssertEqual(clock.fromMono(103), 3)
        XCTAssertEqual(clock.wall(2), 1_700_000_002.0)
        let real = SessionClock()
        XCTAssertGreaterThanOrEqual(real.now(), 0)
    }
}
