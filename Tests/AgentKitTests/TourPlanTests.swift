import XCTest
@testable import AgentKit

final class TourPlanTests: XCTestCase {
    private let stops = ["hello", "needs", "talk", "ask", "liveMode", "find", "models", "murmurCloud", "cloud", "speech", "bye"]

    /// The order a whole tour takes, with speech arriving before the stop named (nil: never).
    private func walk(_ speech: TourPlan.Speech, _ commands: TourPlan.Commands, cloudInUse: Bool = false, readyAt: String? = nil) -> [String] {
        var order = TourPlan.setOff(stops, speech: speech, commands: commands, cloudInUse: cloudInUse)
        var now = speech
        var index = 0
        while index + 1 < order.count {
            if order[index] == readyAt { now = .ready }
            order = TourPlan.onward(order, from: index, speech: now)
            index += 1
        }
        return order
    }

    func testEverythingHere() {
        XCTAssertEqual(walk(.ready, .ready), stops.filter { $0 != "needs" })
        XCTAssertEqual(walk(.ready, .unknown), stops.filter { $0 != "needs" })
    }

    func testAFreshMacShowsWhatsMissingThenMurmurCloudAndKeepsTheVoiceStopsForTheEnd() {
        for speech in [TourPlan.Speech.choose, .coming(0.2), .coming(nil), .permission, .failed] {
            XCTAssertEqual(walk(speech, .missing),
                           ["hello", "needs", "murmurCloud", "liveMode", "find", "models", "cloud", "speech", "talk", "ask", "bye"])
        }
    }

    func testSignedInToMurmurCloudOnTheWayTheVoiceStopsComeAtOnce() {
        XCTAssertEqual(walk(.choose, .missing, readyAt: "murmurCloud"),
                       ["hello", "needs", "murmurCloud", "talk", "ask", "liveMode", "find", "models", "cloud", "speech", "bye"])
    }

    func testOnlyTheCommandModelMissing() {
        XCTAssertEqual(walk(.ready, .missing).prefix(5), ["hello", "needs", "murmurCloud", "talk", "ask"])
        XCTAssertEqual(walk(.coming(0.5), .ready, cloudInUse: true).prefix(3), ["hello", "needs", "liveMode"])
    }

    func testNoStopIsEverLostOrDoubled() {
        for speech in [TourPlan.Speech.ready, .choose, .coming(0.9)] {
            for commands in [TourPlan.Commands.ready, .missing, .coming(0.1), .failed, .unknown] {
                for ready in [nil] + stops.map(Optional.some) {
                    let order = walk(speech, commands, readyAt: ready)
                    XCTAssertEqual(Set(order).count, order.count)
                    XCTAssertEqual(Set(order).union(["needs"]), Set(stops))
                    XCTAssertEqual(order.first, "hello")
                    XCTAssertEqual(order.last, "bye")
                }
            }
        }
    }

    func testTheScriptNeverPromisesWhatIsntNext() {
        XCTAssertTrue(TourPlan.needsScript(speech: .choose, commands: .missing, cloudNext: true).hasSuffix("That's next."))
        XCTAssertFalse(TourPlan.needsScript(speech: .coming(nil), commands: .ready, cloudNext: false).contains("Murmur Cloud"))
    }
}
