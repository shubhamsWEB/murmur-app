import XCTest
@testable import AgentKit

/// The mistakes of the 22 Dec afternoon test, each as it was said.
final class HeardRightTests: XCTestCase {
    func testAdviceIsForTheWebNotMemory() {
        for said in ["Which laptop should I buy under 80? No, not laptop, mobile phone buy under 80k.", "What phone should we get?",
                     "What is the best SUV for me to buy?", "Is my old phone worth getting repaired or better to buy a new one?"] {
            XCTAssertNil(MemoryRoute.classify(said, hour: 13), said)
        }
        for said in ["Which laptop did I buy last year?", "What did we release in Murmur?", "When is my flight to Raipur?"] {
            XCTAssertEqual(MemoryRoute.classify(said, hour: 13), .question, said)
        }
    }

    func testOnlyTheUsersOwnWords() {
        let again = "Carry on with this task, which was put aside for another one: \"Now I want to understand trial reels.\". Look at "
            + "the screen first: steps already done stay done."
        XCTAssertEqual(PageDigest.ownWords(again), "Now I want to understand trial reels.")
        let brief = "You are partway through a task for the user. Task: \"Call Papa\". They now say: \"Okay.\". Take it as a reply."
        XCTAssertEqual(PageDigest.ownWords(brief), "Okay.")
        XCTAssertNil(PageDigest.ownWords("Compare the Virtus and the Slavia"))
    }

    func testMarksAreFoundTheWayModelsWriteThem() {
        let points = ScreenHighlight.parse("Tata Aeris = cheapest, Rs. 6.29 Lakh ⏎ Maruti Dzire = best-seller\\nHonda City = benchmark")
        XCTAssertEqual(points.map(\.words), ["Tata Aeris", "Maruti Dzire", "Honda City"])
        XCTAssertEqual(points.first?.note, "cheapest, Rs. 6.29 Lakh")
        XCTAssertEqual(ScreenHighlight.shorter("Hyundai Creta Rs. 12.64 Lakh").first, "Hyundai Creta")
        XCTAssertEqual(ScreenHighlight.shorter("4,870 vs 4,288 mAh"), ["4,870", "4,288 mAh"])
        XCTAssertTrue(ScreenHighlight.shorter("Mahindra Scorpio N").isEmpty, "a name is never cut short")
        XCTAssertTrue(ScreenHighlight.shorter("Approximately 24 hours after you share a trial reel").contains("Approximately 24 hours after you share"))
        XCTAssertFalse(ScreenHighlight.shorter("Approximately 24 hours after you share a trial reel").contains("Approximately 24 hours"))
    }
}
