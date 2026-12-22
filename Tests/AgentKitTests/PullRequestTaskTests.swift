import XCTest
@testable import AgentKit

/// 22 Dec: "open the latest PR and show me the changes in install.sh" in Live opened the pull request in five tabs, typed
/// the file's name into the address bar, and "forget about install.sh" erased part of memory.
final class PullRequestTaskTests: XCTestCase {
    func testForgetDropsAJobNotMemory() {
        for said in ["Forget about install.sh file, do the other task.", "Forget about that file", "Forget the last task",
                     "forget install.sh", "Forget it and open Slack", "Forget about the other page"] {
            XCTAssertNil(MemoryRoute.forgottenName(said), said)
            XCTAssertNotEqual(MemoryRoute.classify(said), .forget, said)
        }
        XCTAssertEqual(MemoryRoute.forgottenName("Forget Project Orion"), "project orion")
        XCTAssertEqual(MemoryRoute.classify("Forget about Arjun."), .forget)
        XCTAssertEqual(MemoryRoute.classify("Delete Project Phoenix from your memory"), .forget)
    }

    func testChangesInAFileAreNotAFileSearch() {
        XCTAssertNil(QuickCommands.parse("Show me the file and exact changes, point out the exact changes."))
        XCTAssertNotNil(QuickCommands.parse("show me photos of the beach"))
    }

    func testTheFieldOnThePage() {
        let github = ["Search or jump to…", "Filter files…", "Leave a comment"]
        XCTAssertEqual(FieldMatch.best(for: "Filter files...", among: github), 1)
        XCTAssertEqual(FieldMatch.best(for: "the comment box", among: github), 2)
        XCTAssertEqual(FieldMatch.best(for: "", among: github), 0)
        XCTAssertNil(FieldMatch.best(for: "Filter files...", among: ["Search or jump to…"]))
        XCTAssertEqual(FieldMatch.best(for: "Search", among: ["Search or jump to a repository", "Search"]), 1)
        XCTAssertEqual(FieldMatch.best(for: "message", among: [""]), 0)
        XCTAssertNil(FieldMatch.best(for: "message", among: []))
    }

    func testAFileInAPullRequest() {
        let anchor = "https://github.com/o/r/pull/16/files#diff-160648642629e51e724adbeb682d8d0a9528d33ea8b43da545de9efff204b34a"
        for query in ["file=public/install.sh", "file-filter=public%2Finstall.sh", "path=/public/install.sh"] {
            XCTAssertEqual(PageLink.exact(URL(string: "https://github.com/o/r/pull/16/files?\(query)")!).absoluteString, anchor)
        }
        for same in ["https://github.com/o/r/pull/16/files?diff=split&w=0", "https://github.com/o/r/pull/16", "https://a.com/x?file=b.txt",
                     "https://github.com/o/r/pull/16/files?file-filter%5B%5D=.sh"] {
            XCTAssertEqual(PageLink.exact(URL(string: same)!).absoluteString, same)
        }
    }

    func testItsOwnTabOnlyWhenAsked() {
        for said in ["open it in a new tab", "open both", "compare the two pull requests"] { XCTAssertTrue(PageLink.wantsOwnTab(said), said) }
        for said in ["Show me the file and exact changes", "open the latest PR"] { XCTAssertFalse(PageLink.wantsOwnTab(said), said) }
    }

    func testACommandThatWorkedIsNotAFailure() {
        XCTAssertFalse(TaskHealth.isFailure("Exit status 0.\nOutput:\n+  stop \"$1 not found; nothing changed\""))
        XCTAssertTrue(TaskHealth.isFailure("Exit status 1.\nOutput: not found"))
    }
}
