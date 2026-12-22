import XCTest
@testable import MurmurScreenAgent

/// Answers with a table in them, and where the words beside a mark go.
final class AnswerTableTests: XCTestCase {
    let answer = """
    The Creta is the safer pick.

    | | Creta | Seltos |
    |---|:---:|---|
    | Price | ₹11 lakh | **₹10.9 lakh** |
    | Seats | 5 | 5 |

    Prices are ex-showroom.
    """

    func testATableIsTakenOutOfTheWords() throws {
        let parts = try XCTUnwrap(AnswerTable.split(answer))
        XCTAssertEqual(LiveAnswerText.plain(parts.before), "The Creta is the safer pick.")
        XCTAssertEqual(LiveAnswerText.plain(parts.after), "Prices are ex-showroom.")
        XCTAssertEqual(parts.table.header.map(\.text), ["", "Creta", "Seltos"])
        XCTAssertEqual(parts.table.rows.map { $0.map(\.text) }, [["Price", "₹11 lakh", "₹10.9 lakh"], ["Seats", "5", "5"]])
        XCTAssertTrue(parts.table.rows[0][2].strong)
        XCTAssertFalse(parts.table.same(0))
        XCTAssertTrue(parts.table.same(1))
        XCTAssertTrue(parts.table.fits)
    }

    func testNoMarkdownMarksAreEverShown() {
        XCTAssertEqual(LiveAnswerText.plain(answer), "The Creta is the safer pick.\n• Price: Creta ₹11 lakh · Seltos ₹10.9 lakh\n"
            + "• Seats: Creta 5 · Seltos 5\nPrices are ex-showroom.")
        let two = answer + "\n\n## More\n| SUV | Mileage |\n|--|--|\n| Punch | 20 |"
        XCTAssertFalse(LiveAnswerText.plain(two).contains("|"))
        XCTAssertFalse(LiveAnswerText.plain(two).contains("#"))
        XCTAssertNil(AnswerTable.split("Use a | b to pipe.\nThat's all."))
        XCTAssertEqual(LiveAnswerText.plain("Use a | b to pipe."), "Use a | b to pipe.")
    }

    func testWordsBesideMarksAreWholeAndApart() {
        let screen = CGRect(x: 0, y: 25, width: 1512, height: 900)
        var marks: [CGRect] = []
        for i in 0..<8 { marks.append(CGRect(x: i % 2 == 0 ? 60 : 1380, y: 80 + CGFloat(i) * 45, width: 110, height: 20)) }
        let sizes = Array(repeating: CGSize(width: 170, height: 26), count: 8)
        let notes = MarkPlacement.notes(marks, sizes: sizes, screen: screen)
        for (i, note) in notes.enumerated() {
            XCTAssertTrue(screen.contains(note))
            XCTAssertFalse(marks.contains { $0.intersects(note) })
            XCTAssertFalse(notes.enumerated().contains { $0.offset != i && $0.element.intersects(note) })
        }
    }
}
