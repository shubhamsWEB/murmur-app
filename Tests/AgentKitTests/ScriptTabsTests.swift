import XCTest
@testable import AgentKit

final class ScriptTabsTests: XCTestCase {
    /// 27 Dec: "Close the other new tabs which you opened." ran this, and the user's own tabs went with the task's.
    func testAScriptThatClosesBrowserTabsIsNotRunUnlessEveryTabWasAskedFor() {
        let script = """
        tell application "Google Chrome"
            set keepURL to "linkedin.com/feed/update"
            set tabList to every tab of front window
            repeat with t in tabList
                if URL of t does not contain keepURL then close t
            end repeat
        end tell
        """
        XCTAssertTrue(ScriptWindows.closesTabs(script))
        XCTAssertTrue(ScriptWindows.closesTabs("tell application \"Safari\" to close current tab of front window"))
        XCTAssertTrue(ScriptWindows.closesTabs("tell application \"Arc\"\ndelete (tabs of front window whose URL contains \"x\")\nend tell"))
        // Not tabs, not a browser, or not closing: as before.
        XCTAssertFalse(ScriptWindows.closesTabs("tell application \"Google Chrome\" to get URL of active tab of front window"))
        XCTAssertFalse(ScriptWindows.closesTabs("tell application \"Finder\" to close every window"))
        XCTAssertFalse(ScriptWindows.closesTabs("tell application \"Terminal\" to close (first tab of front window)"))
        XCTAssertFalse(ScriptWindows.closesTabs("tell application \"Notes\" to make new note"))
        // What the user said decides whether every tab may go.
        XCTAssertFalse(ScriptWindows.asksForAllTabs("Close the other new tabs which you opened."))
        XCTAssertFalse(ScriptWindows.asksForAllTabs("close this tab"))
        XCTAssertFalse(ScriptWindows.asksForAllTabs("Close all the tabs you opened"))
        XCTAssertFalse(ScriptWindows.asksForAllTabs("close all the new tabs which you opened"))
        XCTAssertFalse(ScriptWindows.asksForAllTabs("jo tabs tune khole sab tabs band karo"))
        XCTAssertTrue(ScriptWindows.asksForAllTabs("close all tabs"))
        XCTAssertTrue(ScriptWindows.asksForAllTabs("Close all the other tabs"))
        XCTAssertTrue(ScriptWindows.asksForAllTabs("sab tab band karo"))
        XCTAssertTrue(ScriptWindows.asksForAllTabs("close every YouTube tab"))
        XCTAssertTrue(ScriptWindows.tabRefusal.contains("browser_close_tab"))
    }
}
