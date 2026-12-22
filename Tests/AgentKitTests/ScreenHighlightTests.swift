import XCTest
@testable import AgentKit

/// What gets marked on screen, and how a researched task ends there.
final class ScreenHighlightTests: XCTestCase {
    func testPointsAsTheModelWritesThem() {
        let points = ScreenHighlight.parse("1: 5000 mAh = lasts longer\n2: “4500 mAh”\n- 10:30 AM = the earlier one\nx")
        XCTAssertEqual(points, [.init(words: "5000 mAh", note: "lasts longer", window: 1),
                                .init(words: "4500 mAh", note: "", window: 2),
                                .init(words: "10:30 AM", note: "the earlier one", window: nil)])
        XCTAssertEqual(ScreenHighlight.parse("8 GB RAM = same; 256 GB = double").map(\.words), ["8 GB RAM", "256 GB"])
        XCTAssertEqual(ScreenHighlight.parse((1...20).map { "point \($0)" }.joined(separator: "\n")).count, ScreenHighlight.most)
    }

    func testFindingTheWords() {
        let lines = ["Battery and charging: 5000 mAh, 45 W", "5000 mAh", "Price: ₹ 1,09,999", "Weight 201 g"]
        XCTAssertEqual(ScreenHighlight.find("5000 mah", in: lines)?.line, 1, "the line that says only that")
        XCTAssertEqual(ScreenHighlight.find("5000 mAh", in: lines, usable: { $0 != 1 })?.line, 0)
        XCTAssertEqual(ScreenHighlight.find("₹1,09,999", in: lines)?.line, 2, "read with another space")
        XCTAssertNil(ScreenHighlight.find("6000 mAh", in: lines))
        let hit = ScreenHighlight.find("45 W", in: lines)
        XCTAssertEqual(hit.map { String(lines[$0.line][$0.range]) }, "45 W")
    }

    func testTheFinishOfAPlan() throws {
        let text = #"{"split": true, "finish": "Both phones on one comparison page, the battery and price marked.", "jobs": [{"id":1,"kind":"read","do":"a"},{"id":2,"kind":"read","do":"b"}]}"#
        let plan = try XCTUnwrap(SplitPlan.parse(text, goal: "compare the two phones"))
        XCTAssertEqual(plan.finish, "Both phones on one comparison page, the battery and price marked.")
        XCTAssertNil(SplitPlan.parse(text.replacingOccurrences(of: "Both phones on one comparison page, the battery and price marked.", with: " "), goal: "x")?.finish)
        XCTAssertNil(SplitPlan.parse(text.replacingOccurrences(of: "Both phones on one", with: "A short written summary, not a"), goal: "x")?.finish)
        let brief = TaskSplitter.handoff(plan, finish: plan.finish ?? "", results: [1: "See https://a.example/x?b=1, good.", 2: "Two"])
        XCTAssertTrue(TaskSplitter.isHandoff(brief))
        XCTAssertEqual(PageDigest.saidNow(brief), "compare the two phones")
        XCTAssertEqual(TaskSplitter.linksFound(in: brief), ["https://a.example/x?b=1"])
        XCTAssertTrue(TaskSplitter.linksFound(in: "open https://a.example").isEmpty, "only what was found for the task")
    }

    func testAddressesForSideBySide() {
        XCTAssertEqual(WindowLayout.addresses("https://www.gsmarena.com/A-1.php | https://b.example/P?q=Z").map(\.absoluteString),
                       ["https://www.gsmarena.com/A-1.php", "https://b.example/P?q=Z"], "their capitals kept")
        XCTAssertEqual(WindowLayout.addresses("https://a.example\nhttps://b.example, file:///etc/passwd").count, 2)
    }
}
