import XCTest
@testable import AgentKit

final class TaskSplitTests: XCTestCase {
    func testPlanAndRounds() throws {
        let text = """
        Here: {"split": true, "jobs": [
         {"id": 1, "kind": "read", "do": "Find the iPhone 17 price in India", "after": []},
         {"id": 2, "kind": "read", "do": "Find the Pixel 10 price in India", "after": []},
         {"id": 3, "kind": "screen", "do": "Write both prices in Notes", "after": [1, 2]}]}
        """
        let plan = try XCTUnwrap(SplitPlan.parse(text, goal: "compare"))
        XCTAssertEqual(plan.jobs.count, 3)
        XCTAssertEqual(plan.waves().map { $0.map(\.id) }, [[1, 2], [3]], "the reads together, then the screen job")
    }

    func testNotWorthSplitting() {
        XCTAssertNil(SplitPlan.parse(#"{"split": false}"#, goal: "x"))
        XCTAssertNil(SplitPlan.parse(#"{"split": true, "jobs": [{"id":1,"kind":"read","do":"a"}]}"#, goal: "x"))
        XCTAssertNil(SplitPlan.parse(#"{"split": true, "jobs": [{"id":1,"kind":"read","do":"a","after":[2]},{"id":2,"kind":"read","do":"b"}]}"#, goal: "x"))
        XCTAssertNil(SplitPlan.parse(#"{"split": true, "jobs": [{"id":1,"kind":"screen","do":"a"},{"id":2,"kind":"screen","do":"b","after":[1]}]}"#, goal: "x"))
        XCTAssertNil(SplitPlan.parse(#"{"split": true, "jobs": [{"id":1,"kind":"dance","do":"a"},{"id":2,"kind":"read","do":"b"}]}"#, goal: "x"))
        XCTAssertNil(SplitPlan.parse("not json", goal: "x"))
    }

    func testSearchResultsAndPageText() {
        let html = """
        <div class="result"><h2><a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fwww.apple.com%2Fin%2Fiphone%2F&amp;rut=abc">Apple <b>iPhone</b> &amp; more</a></h2>
        <a class="result__snippet" href="x">Starts at &#8377;79,900 with <b>trade-in</b>.</a></div>
        <div class="result"><a class="result__a" href="https://example.com/p">Second</a><div class="result__snippet">Two</div></div>
        """
        let r = WebText.results(fromDuckDuckGo: html)
        XCTAssertEqual(r.count, 2)
        XCTAssertEqual(r.first?.url, "https://www.apple.com/in/iphone/")
        XCTAssertEqual(r.first?.title, "Apple iPhone & more")
        XCTAssertEqual(r.first?.snippet, "Starts at ₹79,900 with trade-in.")
        XCTAssertEqual(r.last?.snippet, "Two")
        let page = "<html><head><title>t</title></head><body><script>var a=1;</script><h1>Price</h1><p>₹79,900&nbsp;now</p><div>Battery   4000 mAh</div></body></html>"
        XCTAssertEqual(WebText.text(fromHTML: page), "Price\n₹79,900 now\nBattery 4000 mAh")
    }
}
