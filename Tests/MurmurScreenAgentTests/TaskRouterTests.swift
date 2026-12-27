import XCTest
@testable import MurmurScreenAgent

final class TaskRouterTests: XCTestCase {
    func testQuickStandardHeavy() {
        XCTAssertEqual(TaskRouter.tier(for: "open YouTube"), .quick)
        XCTAssertEqual(TaskRouter.tier(for: "mera portfolio khol"), .quick)
        // Short, but something has to be found first: not the quick model's (27 Dec, a stranger's profile, "Done").
        XCTAssertEqual(TaskRouter.tier(for: "Open my recent LinkedIn post."), .standard)
        XCTAssertEqual(TaskRouter.tier(for: "play the latest video"), .standard)
        XCTAssertEqual(TaskRouter.tier(for: "open the first unread mail"), .standard)
        XCTAssertEqual(TaskRouter.tier(for: "scroll to top"), .quick)
        XCTAssertEqual(TaskRouter.tier(for: "close this tab"), .quick)
        XCTAssertEqual(TaskRouter.tier(for: "summarise this LinkedIn post for me"), .standard)
        XCTAssertEqual(TaskRouter.tier(for: "book a flight to Delhi and then a hotel near the airport"), .heavy)
        XCTAssertEqual(TaskRouter.tier(for: "research the three best laptops compare prices"), .heavy)
    }

    func testEscalation() {
        XCTAssertTrue(TaskRouter.worthEscalating("stuck"))
        XCTAssertTrue(TaskRouter.worthEscalating("max_turns"))
        XCTAssertFalse(TaskRouter.worthEscalating("error"))
        XCTAssertFalse(TaskRouter.worthEscalating(nil))
    }

    func testSentenceAboutTheRunningTask() {
        XCTAssertTrue(SarvamRealtime.relates("Portfolio website.", to: "mera portfolio khol abhi."))
        XCTAssertTrue(SarvamRealtime.relates("mera portfolio website Chrome mein khol.", to: "mera portfolio khol abhi."))
        XCTAssertFalse(SarvamRealtime.relates("ab YouTube pe music play karo please", to: "mera portfolio khol abhi."))
    }
}

final class FollowUpTests: XCTestCase {
    func testContinuationsAreAboutTheRunningTask() {
        XCTAssertTrue(SarvamRealtime.relates("And give me update on my emails as well on the second.",
                                             to: "Play Lo-Fi songs on YouTube on first."))
        XCTAssertTrue(SarvamRealtime.relates("Choose the first account.", to: "Give me the full update on my split wise."))
    }
}

final class PuzzleTierTests: XCTestCase {
    func testSolvingAPuzzleIsHeavy() {
        XCTAssertEqual(TaskRouter.tier(for: "Solve this Sudoku."), .heavy)
        XCTAssertEqual(TaskRouter.tier(for: "solve the puzzle on screen"), .heavy)
    }
}

final class CloudRouteTests: XCTestCase {
    func testPicksBySizeAndStepsUp() {
        let all = ["glm5.3-flash", "gemma4", "deepseekv4.1-flash-1214", "glm5.3", "sarvam-105b"]
        XCTAssertEqual(CloudRoute.pick(.quick, available: all), "gemma4")
        XCTAssertEqual(CloudRoute.pick(.standard, available: all), "glm5.3-flash")
        XCTAssertEqual(CloudRoute.pick(.heavy, available: all), "glm5.3")
        XCTAssertEqual(CloudRoute.next(after: "gemma4", available: all), "glm5.3-flash")
        XCTAssertEqual(CloudRoute.next(after: "deepseekv4.1-flash-1214", available: all), "glm5.3")
        XCTAssertNil(CloudRoute.next(after: "glm5.3", available: all))
        XCTAssertEqual(CloudRoute.pick(.heavy, available: ["glm5.3-flash"]), "glm5.3-flash")
    }

    func testFrontierModelsJoinOnlyWhenServed() {
        let more = ["gemma4", "glm5.3-flash", "glm5.3", "kimi-k3.1-pro"]
        XCTAssertEqual(CloudRoute.pick(.heavy, available: more), "kimi-k3.1-pro")
        XCTAssertEqual(CloudRoute.next(after: "glm5.3", available: more), "kimi-k3.1-pro")
        // Before the list is read, only what is served for sure.
        XCTAssertEqual(CloudRoute.pick(.heavy, available: []), "glm5.3")
    }
}
