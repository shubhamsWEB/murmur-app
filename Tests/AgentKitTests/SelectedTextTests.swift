import XCTest
@testable import AgentKit

/// 22 Dec: "make it polite" on selected text went to the agent without the text. It went round in circles, and rewrote a
/// script it found.
final class SelectedTextTests: XCTestCase {
    func testOneStepOnTheSelection() {
        for said in ["Make it polite.", "make it casual", "Make this more formal", "Can you make it polite?", "Please make this casual",
                     "Rewrite this", "shorten it", "Translate this to Hindi", "Fix the grammar in this"] {
            XCTAssertEqual(CommandAgent.selectionTask(said)?.shows, false, said)
        }
        for said in ["Summarise this", "explain this"] { XCTAssertEqual(CommandAgent.selectionTask(said)?.shows, true, said) }
        XCTAssertNil(CommandAgent.selectionTask("Make this polite and send it to Arjun"))
        XCTAssertTrue(CommandAgent.refersToSelection("Make this polite and send it to Arjun"))
    }

    func testNothingSelected() {
        for said in ["Make it polite.", "Make it a little more casual", "make this sound friendlier", "Rephrase it", "Shorten this"] {
            XCTAssertTrue(CommandAgent.needsSelection(said), said)
        }
        for said in ["Summarise this", "Translate this page", "Make a new note", "Fix this", "Open Slack"] {
            XCTAssertFalse(CommandAgent.needsSelection(said), said)
        }
    }

    func testTheMacIsNotTheText() {
        for said in ["Make it full screen", "Make it fullscreen", "Make it louder", "Turn it down", "Turn it off",
                     "Make this window bigger", "Change it to dark mode"] {
            XCTAssertNil(CommandAgent.selectionTask(said), said)
        }
    }
}
