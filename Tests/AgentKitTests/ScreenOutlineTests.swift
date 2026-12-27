import XCTest
@testable import AgentKit

/// 27 Dec: "reply to Priya's comment" pressed the Reply under the user's own comment, because the model was shown one
/// "Reply" for the whole page and not whose it was.
final class ScreenOutlineTests: XCTestCase {
    private final class Node {
        let info: ScreenOutline.Info
        let children: [Node]
        init(_ role: String, _ name: String? = nil, value: String? = nil, state: String? = nil, at y: CGFloat? = nil, _ children: [Node] = []) {
            info = .init(role: role, name: name, value: value, state: state,
                         frame: y.map { CGRect(x: 10, y: $0, width: 200, height: 20) })
            self.children = children
        }
    }
    private func text(_ words: String, at y: CGFloat? = nil) -> Node { Node("AXStaticText", value: words, at: y) }
    private func button(_ name: String, state: String? = nil, at y: CGFloat? = nil) -> Node { Node("AXButton", name, state: state, at: y) }
    private func link(_ name: String, at y: CGFloat? = nil) -> Node { Node("AXLink", name, at: y) }
    private func group(_ children: [Node]) -> Node { Node("AXGroup", nil, children) }

    private func comment(_ who: String, _ words: String, box: Bool = false, _ replies: [Node] = []) -> Node {
        group([group([link(who), text("• 1st")]), group([text(words)]), group([button("Like"), button("Reply")])]
            + (box ? [group([Node("AXTextArea", "Text editor for creating comment"), button("Reply")])] : []) + replies)
    }
    private func page(open: Bool = false) -> Node {
        Node("AXWindow", "Activity", [Node("AXToolbar", nil, [button("Reload")]), Node("AXWebArea", "Activity", [group([
            group([link("Shubham Agrawal"), text("4d")]), text("It's 11:40 at night. You have one more message to send."),
            group([button("Like"), button("Comment")]), Node("AXTextArea", "Text editor for creating comment"),
            comment("Shubham Agrawal", "Murmur is free to download"), comment("Arjun Das", "Well done"),
            comment("Priya Menon", "Lovely work! I have a few questions", box: open,
                    [comment("Shubham Agrawal", "Thank you! Free on Friday?")]),
            comment("Kabir Iyer", "Does it work offline?"),
        ])])])
    }
    private func read(_ root: Node, view: CGRect? = nil, budget: Int = 14_000, onlyInView: Bool = false) -> ScreenOutline.Outline<Node> {
        ScreenOutline.read(root, view: view, budget: budget, onlyInView: onlyInView, info: { $0.info }, children: { $0.children })
    }
    private func one(_ pick: ScreenOutline.Pick<Node>) -> ScreenOutline.Control<Node>? {
        if case .one(let control) = pick { return control } else { return nil }
    }

    func testEveryReplyIsListedWithTheCommentItIsUnder() {
        let replies = read(page()).controls.filter { $0.label == "Reply" }
        XCTAssertEqual(replies.map { $0.of ?? "" }.map { $0.components(separatedBy: " · ").first! },
                       ["Shubham Agrawal", "Arjun Das", "Priya Menon", "Shubham Agrawal", "Kabir Iyer"])
        XCTAssertEqual(replies[2].of, "Priya Menon · Lovely work! I have a few questions")
        XCTAssertEqual(replies[3].of, "Shubham Agrawal · Thank you! Free on Friday?", "a reply inside a comment is its own")
    }

    func testTheListIsInReadingOrderWithTheButtonsAmongTheWords() {
        let lines = read(page()).text.components(separatedBy: "\n")
        let priya = lines.firstIndex { $0.contains("link \"Priya Menon\"") }!
        XCTAssertEqual(lines[priya + 2], "Lovely work! I have a few questions")
        XCTAssertTrue(lines[priya + 3].contains("button \"Like\" of: Priya Menon"))
        XCTAssertTrue(lines[priya + 4].contains("button \"Reply\" of: Priya Menon"))
    }

    func testAButtonIsPickedByWhoseItIsAndNeverGuessed() {
        let controls = read(page()).controls
        XCTAssertEqual(one(ScreenOutline.pick("Reply", near: "Priya", in: controls))?.of, "Priya Menon · Lovely work! I have a few questions")
        XCTAssertEqual(one(ScreenOutline.pick("Reply link under Priya Menon's comment", in: controls))?.of,
                       "Priya Menon · Lovely work! I have a few questions")
        XCTAssertTrue(one(ScreenOutline.pick("Like", near: "Arjun Das", in: controls))?.of?.hasPrefix("Arjun") == true)
        guard case .several(let all) = ScreenOutline.pick("Reply", in: controls) else { return XCTFail("a guess") }
        XCTAssertEqual(all.count, 5)
        XCTAssertTrue(ScreenOutline.choices("Reply", all).hasPrefix("Not clicked: 5 things"))
        XCTAssertNotNil(one(ScreenOutline.pick("Comment", in: controls)), "one of its name: pressed")
        // The same link twice is one place.
        XCTAssertNotNil(one(ScreenOutline.pick("Shubham Agrawal", in: controls)))
        guard case .none = ScreenOutline.pick("Delete", in: controls) else { return XCTFail() }
    }

    /// Reply pressed: a second box with the same name as the post's, and a second Reply that sends.
    func testTheReplyBoxIsToldApartFromThePostsAndItsSendButtonFromTheOneThatOpenedIt() {
        let controls = read(page(open: true)).controls
        let boxes = controls.filter(\.editable)
        XCTAssertEqual(boxes.count, 2)
        XCTAssertTrue(boxes[0].of?.hasPrefix("Shubham Agrawal · It's 11:40") == true)
        XCTAssertTrue(boxes[1].of?.hasPrefix("Priya Menon") == true, boxes[1].of ?? "nil")
        let replies = controls.filter { $0.label == "Reply" }
        XCTAssertEqual(replies[3].of, "the text area [\(boxes[1].number)] just before it")
        XCTAssertEqual(one(ScreenOutline.pick("Text editor for creating comment", near: "Priya", in: controls))?.number, boxes[1].number)
    }

    func testRowsWithoutAnyGroupingAreToldApartByTheWordsBefore() {
        let flat = Node("AXWindow", "Files", ["report.pdf", "invoice.pdf", "notes.txt"].flatMap { [text($0), button("Delete")] })
        XCTAssertEqual(read(flat).controls.map(\.of), ["report.pdf", "invoice.pdf", "notes.txt"])
    }

    func testWhatsInViewComesFirstAndWhatsNotIsSaidToBe() {
        let list = Node("AXWindow", "List", (0..<100).map { text("Line number \($0)", at: CGFloat($0) * 20) } + [button("Save", at: 2100)])
        let view = CGRect(x: 0, y: 1000, width: 400, height: 200)
        let short = read(list, view: view, budget: 400)
        XCTAssertTrue(short.text.contains("Line number 55"))
        XCTAssertFalse(short.text.contains("Line number 0\n"))
        XCTAssertLessThan(short.text.count, 480)
        XCTAssertEqual(short.controls.count, 1, "a control has its number even when there was no room to show it")
        let whole = read(list, view: view)
        XCTAssertTrue(whole.text.contains("(in view:)") && whole.text.contains("(out of view, scrolled away:)"))
        XCTAssertFalse(read(list, view: view, onlyInView: true).text.contains("Save"))
    }

    func testStateAndFieldsAreSaidAndHiddenThingsArent() {
        let form = Node("AXWindow", "Form", [
            Node("AXCheckBox", "Remember me", state: "on"), Node("AXTextField", "Email", value: "a@b.com"), Node("AXTextField", "Phone"),
            Node("AXLink", "Skip to main content", at: nil, []), link("Article"), link("Article"),
        ])
        let lines = read(form).text
        XCTAssertTrue(lines.contains("checkbox \"Remember me\" (on)"))
        XCTAssertTrue(lines.contains("text field \"Email\" (has: a@b.com)"))
        XCTAssertTrue(lines.contains("text field \"Phone\" (empty)"))
        XCTAssertEqual(lines.components(separatedBy: "\"Article\"").count - 1, 1, "a picture and its title, one link")
    }

    func testANotClickedIsAFailureNotAStepForward() {
        XCTAssertTrue(TaskHealth.isFailure("Not clicked: 5 things here fit “Reply”."))
        XCTAssertTrue(TaskHealth.isFailure("Nothing was typed: 2 fields here are called “Comment”."))
        XCTAssertFalse(TaskHealth.isFailure("Clicked button \"Reply\" of: Priya Menon."))
    }

    /// A mark goes on the thing meant or nowhere: "Priya Menon" is on a page once, "Reply" five times.
    func testAMarkIsPutOnTheOneThingThatSaysItOrNone() {
        let places = read(page()).places
        XCTAssertEqual(ScreenOutline.place("Lovely work!", in: places).found?.place.text, "Lovely work! I have a few questions")
        let many = ScreenOutline.place("Reply", in: places)
        XCTAssertNil(many.found)
        XCTAssertEqual(many.many, 5)
        let number = read(page()).controls.first { $0.label == "Reply" && $0.of?.hasPrefix("Priya") == true }!.number
        XCTAssertEqual(ScreenOutline.place("[\(number)]", in: places).found?.place.number, number)
        XCTAssertEqual(ScreenOutline.place("Reply", near: "Priya's comment", in: places).found?.place.number, number)
        XCTAssertEqual(ScreenOutline.place("not there", in: places).many, 0)
        // Part of a paragraph: only those words.
        let part = ScreenOutline.place("one more message", in: places).found!
        XCTAssertEqual(String(part.place.text[part.range]), "one more message")
    }

    func testAnAnswersHighlightIsLeftOutWhenTwoPlacesSayItAsWell() {
        let twice = ["Priya Menon", "Well done", "Priya Menon"]
        XCTAssertEqual(AnswerAnchor.rank(lines: twice, answer: "Replied to Priya Menon.", question: "reply")?.tied, true)
        XCTAssertEqual(AnswerAnchor.rank(lines: Array(twice.prefix(2)), answer: "Replied to Priya Menon.", question: "reply")?.tied, false)
    }
}
