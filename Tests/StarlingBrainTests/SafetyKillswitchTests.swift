// Tests for Safety/Killswitch.swift, the port of starling/safety/killswitch.py (Starling @ e369e3e, MIT): the fixture
// foundations-rust recorded (docs/starling-port/recorders/safety_killswitch.py) and tests/test_safety_tasks_capture.py.

import Foundation
import XCTest
@testable import StarlingBrain

final class SafetyKillswitchTests: XCTestCase {
    // safety_killswitch.json (foundations-rust's recorder)

    func testKillswitchFixture() throws {
        let f = try FoundationsFixtures.load("safety_killswitch")
        XCTAssertEqual(KillSwitch().windowS, f["default_window_s"]!.number!)
        for c in f["cases"]!.array! {
            let ks = KillSwitch(windowS: c["window_s"]!.number!)
            for s in c["steps"]!.array! {
                if let reason = s["trigger"]?.string {
                    ks.trigger(reason)
                } else {
                    XCTAssertEqual(ks.onEscape(s["esc"]!.number!), s["out"]!.bool!, FoundationsFixtures.label(s))
                }
                XCTAssertEqual(ks.stopped, s["stopped"]!.bool!, FoundationsFixtures.label(s))
                XCTAssertEqual(ks.reason, s["reason"]?.string, FoundationsFixtures.label(s))
            }
        }
    }

    // tests/test_safety_tasks_capture.py

    func testKillswitchWindow() {
        let ks = KillSwitch()
        XCTAssertFalse(ks.onEscape(10.0))
        XCTAssertTrue(ks.onEscape(10.9))
        XCTAssertTrue(ks.stopped)
        XCTAssertEqual(ks.reason, "Esc pressed twice")
    }

    func testKillswitchOnlyTheFirstReasonAndTheWindow() {
        let ks = KillSwitch(windowS: 1.0)
        XCTAssertFalse(ks.onEscape(1.0))
        XCTAssertFalse(ks.onEscape(2.5))  // too slow: starts again
        XCTAssertFalse(ks.onEscape(0.0))  // earlier than the last: not a pair
        XCTAssertTrue(ks.onEscape(1.0))
        ks.trigger("later")
        XCTAssertEqual(ks.reason, "Esc pressed twice")
        let other = KillSwitch()
        other.trigger("stop")
        other.trigger("again")
        XCTAssertEqual(other.reason, "stop")
        XCTAssertTrue(other.stopped)
    }
}
