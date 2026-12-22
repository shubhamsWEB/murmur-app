import XCTest
@testable import AgentKit

/// Which words on screen an answer is about.
final class AnswerAnchorTests: XCTestCase {
    private func found(_ lines: [String], _ answer: String, _ question: String, about: String = "") -> String? {
        AnswerAnchor.best(lines: lines, answer: answer, question: question, about: about).map { String(lines[$0.line][$0.range]) }
    }

    private let carPage = ["Mahindra XUV 700", "Search: xuv 700 price", "Rs. 13.66 - 24.92 Lakh*", "EMI from ₹26,122/month",
                           "4.6 (1,102 reviews)", "Mileage 13 - 17 kmpl"]

    func testAPriceIsFoundWhereItIsWritten() {
        XCTAssertEqual(found(carPage, "The XUV 700 costs ₹13.66 lakh to ₹24.92 lakh.", "what is the price of XUV 700"),
                       "Rs. 13.66 - 24.92 Lakh")
        XCTAssertEqual(found(carPage, "The EMI starts at ₹26,122 a month.", "what's the EMI on XUV 700"), "₹26,122")
    }

    func testTheSamePriceWrittenAnotherWay() {
        XCTAssertEqual(found(["On-road price", "₹ 16,50,000"], "It's 16.5 lakh on road.", "on road price?"), "₹ 16,50,000")
    }

    func testFiguresFromTheQuestionDontCount() {
        XCTAssertNil(found(["Mahindra XUV 700", "Compare 700 cars"], "The XUV 700 is a seven-seater.", "tell me about XUV 700"))
    }

    func testAnAnswerThatIsntOnScreenHasNoPlace() {
        XCTAssertNil(found(["Inbox", "Drafts 12", "Sent"], "It will be 31.5 degrees in Bangalore.", "weather today"))
        XCTAssertNil(found(carPage, "Done.", "open the page"))
    }

    func testTheLineAboutTheQuestionWinsATie() {
        XCTAssertEqual(AnswerAnchor.best(lines: ["Discount ₹45,000", "Insurance ₹45,000"], answer: "Insurance is ₹45,000.",
                                         question: "how much is the insurance")?.line, 1)
    }

    func testNamesAndQuotedWords() {
        XCTAssertEqual(found(["Team", "Manager: Rahul Sharma"], "The manager is Rahul Sharma.", "who is the manager"), "Rahul Sharma")
        XCTAssertEqual(found(["Order 88", "Out for delivery"], "It says “Out for delivery”.", "where is my order"), "Out for delivery")
    }

    func testTheModelsOwnWordsComeFirst() {
        XCTAssertEqual(found(["Status: Delayed", "Gate 14"], "Your flight is late.", "is my flight on time", about: "Delayed"), "Delayed")
    }

    func testALongAnswerIsAboutNoOnePlace() {
        let long = Array(repeating: "word", count: 90).joined(separator: " ") + " ₹26,122"
        XCTAssertNil(found(carPage, long, "sum up this page"))
    }
}
