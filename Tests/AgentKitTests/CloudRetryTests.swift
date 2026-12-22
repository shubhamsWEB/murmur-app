import XCTest
@testable import AgentKit

/// A cloud model that doesn't answer is asked again; one that refuses isn't.
final class CloudRetryTests: XCTestCase {
    private let cloud = ChatCompletions.cloudName

    func testOnlyTroubleThatPassesIsTriedAgain() {
        XCTAssertTrue(CloudRetry.worthIt(RouterError.unreachable(cloud)))
        XCTAssertTrue(CloudRetry.worthIt(RouterError.http(cloud, 502, "")))
        XCTAssertTrue(CloudRetry.worthIt(RouterError.http(cloud, 503, MurmurCloud.Problem.unreachable.message)))
        XCTAssertTrue(CloudRetry.worthIt(RouterError.http("OpenAI", 503, "overloaded")))
        XCTAssertFalse(CloudRetry.worthIt(RouterError.http(cloud, 503, MurmurCloud.Problem.busy.message)))
        XCTAssertFalse(CloudRetry.worthIt(RouterError.http(cloud, 402, "")))
        XCTAssertFalse(CloudRetry.worthIt(RouterError.http(cloud, 401, "")))
        XCTAssertFalse(CloudRetry.worthIt(RouterError.http("OpenAI", 400, "bad request")))
        XCTAssertFalse(CloudRetry.worthIt(RouterError.noKey("OpenAI")))
    }

    func testAQuickFailureIsTriedTwiceMoreAndASlowOneOnce() {
        XCTAssertEqual(CloudRetry.tries(after: 0.4, cloud: true),
                       [.init(pause: 1, otherModel: false), .init(pause: 3, otherModel: true)])
        XCTAssertEqual(CloudRetry.tries(after: 60, cloud: true), [.init(pause: 0, otherModel: true)])
        XCTAssertFalse(CloudRetry.tries(after: 0.4, cloud: false).contains { $0.otherModel })
    }

    func testTheOtherModelIsAnotherOneThatIsOffered() {
        XCTAssertEqual(CloudRetry.otherModel(than: "glm5.3-flash", offered: []), "deepseekv4.1-flash-1214")
        XCTAssertEqual(CloudRetry.otherModel(than: "gemma4", offered: []), "glm5.3-flash")
        XCTAssertEqual(CloudRetry.otherModel(than: "glm5.3-flash", offered: ["glm5.3-flash", "gemma4"]), "gemma4")
        XCTAssertNil(CloudRetry.otherModel(than: "gemma4", offered: ["gemma4"]))
    }
}
