import Foundation
import Testing
@testable import AgentKit

/// Windows side by side on one screen (17 Dec: "open four Chrome tabs in the same screen" put four tabs in one window).
struct WindowLayoutTests {
    /// "4 chrome", "nil " (no count, the app in front).
    func parsed(_ said: String) -> String {
        let p = WindowLayout.parse(said)
        return "\(p.count.map(String.init) ?? "nil") \(p.app)"
    }

    @Test func howManyAndWhichApp() {
        #expect(parsed("open four Chrome tabs in the same screen") == "4 chrome")
        #expect(parsed("4 Google Chrome") == "4 google chrome")
        #expect(parsed("chrome ke do windows kholo") == "2 chrome")
        #expect(parsed("4 chrome windows khol do") == "4 chrome")
        #expect(parsed("arrange chrome windows on one screen") == "nil chrome")
        #expect(parsed("") == "nil ")
    }

    @Test func theGrid() {
        #expect(WindowLayout.grid(2).columns == 2 && WindowLayout.grid(2).rows == 1)
        #expect(WindowLayout.grid(3).columns == 3 && WindowLayout.grid(3).rows == 1)
        #expect(WindowLayout.grid(4).columns == 2 && WindowLayout.grid(4).rows == 2)
        #expect(WindowLayout.grid(6).columns == 3 && WindowLayout.grid(6).rows == 2)
        let frames = WindowLayout.frames(count: 4, in: CGRect(x: 0, y: 25, width: 1440, height: 875))
        #expect(frames.count == 4)
        #expect(frames[1].minX > frames[0].maxX && frames[2].minY > frames[0].maxY)
        #expect(frames.allSatisfy { CGRect(x: 0, y: 25, width: 1440, height: 875).contains($0) })
    }

    @Test func theNewWindowMenuItem() {
        #expect(WindowLayout.isNewWindow("New Window"))
        #expect(WindowLayout.isNewWindow("New Finder Window"))
        #expect(!WindowLayout.isNewWindow("New Incognito Window"))
        #expect(!WindowLayout.isNewWindow("New Private Window"))
        #expect(!WindowLayout.isNewWindow("New Tab"))
        #expect(!WindowLayout.isNewWindow("Close Window"))
    }

    @Test func aSiteInOneOfTheWindows() {
        #expect(QuickCommands.parse("Now in the first windows open YouTube.")
            == QuickCommands.Action(tool: "open_in_window", arguments: ["request": "first youtube"]))
        #expect(QuickCommands.parse("open instagram in the top right window")
            == QuickCommands.Action(tool: "open_in_window", arguments: ["request": "top right instagram"]))
        #expect(QuickCommands.parse("and in the third window open my portfolio")?.tool != "open_in_window")  // the model's
        #expect(WindowLayout.siteURL("grow.com") == "https://groww.in")
        #expect(WindowLayout.position("bottom left", count: 4, columns: 2) == 3)
        #expect(WindowLayout.position("final", count: 4, columns: 2) == 4)
    }

    @Test func theQuickCommand() {
        #expect(QuickCommands.parse("open four chrome tabs in the same screen")
            == QuickCommands.Action(tool: "arrange_windows", arguments: ["windows": "four chrome"]))
        #expect(QuickCommands.parse("open 4 google chrome windows side by side")?.tool == "arrange_windows")
        #expect(QuickCommands.parse("open 4 tabs on the same screen in chrome")
            == QuickCommands.Action(tool: "arrange_windows", arguments: ["windows": "4 chrome"]))
        #expect(QuickCommands.parse("make all arrange all 4 tabs in the same window")
            == QuickCommands.Action(tool: "arrange_windows", arguments: ["windows": "4"]))
        #expect(QuickCommands.parse("Open 4 new Chrome windows in the same view.")
            == QuickCommands.Action(tool: "arrange_windows", arguments: ["windows": "4 chrome"]))
        #expect(QuickCommands.parse("char chrome windows ek hi screen pe")?.tool == "arrange_windows")
        #expect(QuickCommands.parse("Open 4 new Chrome windows.")
            == QuickCommands.Action(tool: "arrange_windows", arguments: ["windows": "4 chrome"]))
        #expect(QuickCommands.parse("open three safari windows")?.tool == "arrange_windows")
        #expect(QuickCommands.parse("open four chrome tabs")?.tool != "arrange_windows")  // tabs, as asked
    }
}
