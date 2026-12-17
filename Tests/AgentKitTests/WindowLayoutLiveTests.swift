import AppKit
import ApplicationServices
import Foundation
import Testing
@testable import AgentKit

/// The real thing, on this Mac: windows opened and tiled on screen, then read back from where they actually are.
/// Off unless MURMUR_LIVE_WINDOWS=1 (it opens and moves windows). It runs as Terminal, so Terminal needs Accessibility;
/// scripts/check-windows.sh checks the same inside Murmur instead, with Murmur's own permissions (-debugWindows).
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["MURMUR_LIVE_WINDOWS"] == "1"))
struct WindowLayoutLiveTests {
    func show(_ r: WindowLayout.Report) {
        print("""
              ── \(r.app): wanted \(r.wanted), had \(r.before) on this screen, made \(r.made.isEmpty ? "none" : r.made.joined(separator: ", "))
                 tiled \(r.tiled), in place \(r.placed)\(r.ok ? "  ✅" : "  ❌")
                 \(r.summary)
              """)
        for note in r.notes { print("   • \(note)") }
    }

    @Test func accessibilityIsAllowed() {
        #expect(AXIsProcessTrusted(), "Give Terminal Accessibility access: System Settings → Privacy & Security → Accessibility, then run this again.")
    }

    @Test func whatWasSaidReachesTheTool() {
        for said in ["open 4 tabs on the same screen in chrome", "open four chrome tabs in the same screen",
                     "make all arrange all 4 tabs in the same window", "open 4 google chrome windows side by side"] {
            #expect(QuickCommands.parse(said)?.tool == "arrange_windows", "\"\(said)\" didn't reach arrange_windows")
        }
    }

    @Test func fourChromeWindowsInAGrid() async throws {
        let report = await WindowLayout.arrangeReport("4 Google Chrome")
        show(report)
        #expect(report.ok, "Chrome: \(report.summary)")
        try await Task.sleep(nanoseconds: 800_000_000)
    }

    @Test func twoFinderWindowsSideBySide() async {
        let report = await WindowLayout.arrangeReport("2 Finder")
        show(report)
        #expect(report.ok, "Finder: \(report.summary)")
    }
}
