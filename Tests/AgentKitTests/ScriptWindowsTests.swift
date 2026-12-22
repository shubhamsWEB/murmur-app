import XCTest
@testable import AgentKit

/// Murmur closes the windows it opened, never the user's own unless they asked.
final class ScriptWindowsTests: XCTestCase {
    private let users = [ScriptWindows.Window(id: 726063786, name: "CSS Design Awards"), .init(id: 726063952, name: "Mail")]
    private func tell(_ body: String) -> String { "tell application \"Google Chrome\"\n\(body)\nend tell" }

    func testTheUsersWindowIsKept() {
        XCTAssertEqual(ScriptWindows.atRisk(tell("close window id 726063786\nreturn count of windows"), users: users).map(\.id), [726063786])
        let loop = "repeat with w in (windows whose id is 726064332 or id is 726063952 or id is 726064326)\nclose w\nend repeat"
        XCTAssertEqual(ScriptWindows.atRisk(tell(loop), users: users).map(\.id), [726063952])
        let byTitle = "repeat with w in windows\nif title of w contains \"Google Search\" then\nclose w\nend if\nend repeat"
        XCTAssertEqual(ScriptWindows.atRisk(tell(byTitle), users: users).count, 2)
        XCTAssertEqual(ScriptWindows.atRisk(tell("close every window"), users: users).count, 2)
    }

    func testItsOwnWindowsCanBeClosed() {
        XCTAssertTrue(ScriptWindows.atRisk(tell("close window id 726064330\nclose window id 726064326"), users: users).isEmpty)
        XCTAssertTrue(ScriptWindows.atRisk(tell("close every window"), users: []).isEmpty)
        XCTAssertTrue(ScriptWindows.atRisk(tell("set URL of active tab of window 1 to \"https://a.b\""), users: users).isEmpty)
        XCTAssertTrue(ScriptWindows.atRisk("close access file 726063786", users: users).isEmpty)
    }

    func testAskingToClose() {
        XCTAssertTrue(ScriptWindows.asksToClose("Close all these 4 windows."))
        XCTAssertTrue(ScriptWindows.asksToClose("quit Safari"))
        XCTAssertFalse(ScriptWindows.asksToClose("Can you open 4 windows and show all the recommended SUVs?"))
        XCTAssertFalse(ScriptWindows.asksToClose("find SUVs that cost close to 20 lakh"))
        XCTAssertFalse(ScriptWindows.asksToClose("open the closest showroom"))
    }

    func testReadingTheList() {
        XCTAssertEqual(ScriptWindows.parse("Result: 726063786 | CSS | Awards\n726063952 | Mail\n"),
                       [.init(id: 726063786, name: "CSS | Awards"), .init(id: 726063952, name: "Mail")])
        XCTAssertTrue(ScriptWindows.parse("Script error: no").isEmpty)
        XCTAssertEqual(ScriptWindows.apps(in: tell("activate") + "\ntell app \"Safari\" to activate\ntell application \"System Events\" to beep"),
                       ["Google Chrome", "Safari"])
    }
}

/// What "all of it" checks and misheard names go by.
final class RequestReadingTests: XCTestCase {
    func testOpeningWindowsIsNotReadingAList() {
        XCTAssertTrue(PageDigest.onlyOpens("can you open 4 windows and show all the recommended suvs"))
        XCTAssertTrue(PageDigest.onlyOpens("arrange all my windows side by side"))
        XCTAssertFalse(PageDigest.onlyOpens("open my inbox and reply to all of them"))
        XCTAssertFalse(PageDigest.onlyOpens("open the invoices and tell me how many are pending"))
        XCTAssertFalse(PageDigest.onlyOpens("delete every draft"))
    }

    func testTheNewSentenceOfAFollowUp() {
        let brief = "You are partway through a task for the user. Task: \"Compare the top SUVs in India to buy.\". The last run "
            + "ended with: \"Here's how…\". They now say: \"Can you open 4 windows?\". Take it as a reply or the next step of "
            + "this task if it fits, or as a new request if it plainly doesn't."
        XCTAssertEqual(PageDigest.saidNow(brief), "Can you open 4 windows?")
        XCTAssertEqual(PageDigest.saidNow("Compare the top SUVs"), "Compare the top SUVs")
        XCTAssertEqual(PageDigest.saidNow(brief.replacingOccurrences(of: "Can you open 4 windows?", with: "Continue.")),
                       brief.replacingOccurrences(of: "Can you open 4 windows?", with: "Continue."))
    }

    func testOrdinaryNamesAreNotMisheard() {
        let names = [Grounding.Name("India’s Got Latent", what: "show"), .init("Sound effects", what: "project"),
                     .init("PARA AI community", what: "group"), .init("Vivek (Shaadi. com)", what: "person"),
                     .init("Harshal", what: "person"), .init("Tanay", what: "person")]
        func fixed(_ text: String) -> [String] {
            Grounding.ground(text, names: names, isWord: { ["compare", "the", "top", "in", "missed", "call", "from", "which",
                "one", "is", "best", "good", "ask", "reply", "to", "and"].contains($0) }).fixes.map(\.meant)
        }
        XCTAssertEqual(fixed("Compare the top one in India"), [])
        XCTAssertEqual(fixed("missed call from Sunday"), [])
        XCTAssertEqual(fixed("call Priya"), [])
        XCTAssertEqual(fixed("Good one. Which is best"), [])
        XCTAssertEqual(fixed("reply to Herschel"), ["Harshal"])
        XCTAssertEqual(fixed("ask Tanai"), ["Tanay"])
    }
}
