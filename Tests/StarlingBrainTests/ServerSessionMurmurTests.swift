// Murmur's additions to the session: closing it trips the running planner's kill switch, so what its lines started
// elsewhere (a `murmur` request under way in Murmur's own agent) stops at hang-up.

import StarlingBrain
import Foundation
import XCTest

extension ServerSessionTests {
    func testClosingTheSessionTripsTheRunningPlannersKillSwitch() async throws {
        // The planner's line is never acknowledged, so the task is still running when the session closes.
        let env = SessionEnv(provider: { _, _ in FakeProvider("", script: ["click 10 10\n"]) })
        let (_, s) = try await client("dry-run", ["platform": "macos"], env: env)
        try await s.receive(text("input.text.append", ["text": "do the task"]))
        var brain: SessionBrain?
        for _ in 0..<300 {
            brain = s.planning
            if brain != nil { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let running = try XCTUnwrap(brain, "no task planning")
        XCTAssertFalse(running.killswitch.stopped)
        await s.close()
        XCTAssertTrue(running.killswitch.stopped)
    }
}
