// The new agent brain's Mac adapter, the parts that run without a screen: a final transcript that beats its run, the
// steps that count as acted, the brain made Murmur's (its name, its folder), and Murmur's keys kept out of errors.

import Foundation
import XCTest
@testable import StarlingBrain
@testable import MurmurScreenAgent

final class ScreenAgentTests: XCTestCase {
    @MainActor func testAFinalTranscriptThatBeatsItsRunIsKeptForThatRunOnly() async {
        let agent = MacScreenAgent()
        // The reviewer's case: a pending final, then an unrelated run, must not start with the old words.
        let first = agent.newRun()
        let early = await agent.update(final: "delete the old invoices folder", run: first)
        XCTAssertEqual(early, .pending)
        XCTAssertNil(agent.takeFinal(forRun: nil, request: "open safari"), "a typed run never takes it")
        XCTAssertNil(agent.takeFinal(forRun: first, request: "open safari"), "taken once, and dropped by any run")
        // Its own run takes it.
        let second = agent.newRun()
        _ = await agent.update(final: "open the downloads folder in finder", run: second)
        XCTAssertEqual(agent.takeFinal(forRun: second, request: "open the downloads"), "open the downloads folder in finder")
        // Another run's id never takes it; an old run's update is not kept.
        let third = agent.newRun()
        _ = await agent.update(final: "send the report", run: third)
        XCTAssertNil(agent.takeFinal(forRun: agent.newRun(), request: "open safari"))
        let stale = await agent.update(final: "late words", run: third)
        XCTAssertEqual(stale, .notRunning, "an older run's final is not kept once a newer run is reserved")
        // It expires, and a discarded run's final goes.
        let fourth = agent.newRun()
        _ = await agent.update(final: "open mail", run: fourth)
        XCTAssertNil(agent.takeFinal(forRun: fourth, request: "open", now: Date().addingTimeInterval(60)))
        let fifth = agent.newRun()
        _ = await agent.update(final: "open notes", run: fifth)
        agent.discard(run: fifth)
        XCTAssertNil(agent.takeFinal(forRun: fifth, request: "open"))
    }

    func testARestartAndAHandOverCannotBothHappen() {
        let first = HandOver()
        XCTAssertTrue(first.handOver())
        XCTAssertFalse(first.restart(), "handed over first: never started again")
        let second = HandOver()
        XCTAssertTrue(second.restart())
        XCTAssertFalse(second.handOver(), "restarting first: nothing is handed over")
        XCTAssertFalse(second.handed)
    }

    func testBookkeepingLinesAreNotActs() {
        XCTAssertTrue(MacScreenAgent.bookkeeping("note \"looked\""))
        XCTAssertTrue(MacScreenAgent.bookkeeping("wait 200"))
        XCTAssertFalse(MacScreenAgent.bookkeeping("click 10 10"))
        XCTAssertFalse(MacScreenAgent.bookkeeping("type \"hi\""))
    }

    func testTheBrainIsMurmursInItsNameAndFolder() throws {
        defer { STBrand.name = "Starling" }
        let cfg = ScreenAgentBrain.config(for: ScreenAgentModel(.anthropic, model: "claude-x"))
        XCTAssertEqual(STBrand.name, "Murmur")
        XCTAssertTrue(cfg.dataDir.hasSuffix("Murmur/brain"), cfg.dataDir)
        XCTAssertFalse(cfg.dataDir.contains(".starling"))
        XCTAssertTrue(try STBrainPrompt.systemPrompt(platform: "macos").hasPrefix("You are Murmur,"))
        XCTAssertEqual(STBrand.named("No screen frame yet: Starling needs Screen Recording to act."),
                       "No screen frame yet: Murmur needs Screen Recording to act.")
    }

    func testMurmursKeysAreScrubbedFromErrors() {
        defer { ScreenAgentBrain.useKeys(nil) }
        let key = "sk-murmur-test-0123456789abcdef"
        ScreenAgentBrain.useKeys { vendor in vendor == "openai" ? key : nil }
        XCTAssertEqual(STProvidersBase.keyLookup?("openai"), key)
        let shown = STRedact.redact("HTTP 401: invalid key \(key) for this project")
        XCTAssertFalse(shown.contains(key), shown)
    }
}
