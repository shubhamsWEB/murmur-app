import XCTest
import StarlingCore
import StarlingBrain
@testable import MurmurScreenAgent

final class OwnInputTests: XCTestCase {
    let names: [Int32: String] = [700: "System Events", 701: "osascript", 702: "Karabiner-VirtualHIDDevice", 703: "Finder"]
    func own(_ i: ObservedInput) -> Bool { OwnInput.isOwn(i, ownPID: 500, processName: { self.names[$0] }) }

    func testMurmursOwnEventsAreNotATakeover() {
        XCTAssertTrue(own(ObservedInput(kind: .scroll, userData: OwnInput.murmurMark, time: 1)))       // its scrolling
        XCTAssertTrue(own(ObservedInput(kind: .mouseMove, userData: Starling.eventTag, time: 1)))      // the executor
        XCTAssertTrue(own(ObservedInput(kind: .mouseDown, time: 1, postedBy: 500)))                    // untagged, this app
        XCTAssertTrue(own(ObservedInput(kind: .keyDown, keyCode: 0, time: 1, postedBy: 700)))          // System Events
        XCTAssertTrue(own(ObservedInput(kind: .keyDown, keyCode: 0, time: 1, postedBy: 701)))          // osascript
    }

    func testThePersonStillCounts() {
        XCTAssertFalse(own(ObservedInput(kind: .mouseMove, time: 1)))                                  // hardware
        XCTAssertFalse(own(ObservedInput(kind: .keyDown, keyCode: 0, time: 1, postedBy: 702)))         // a remapper
        XCTAssertFalse(own(ObservedInput(kind: .mouseDown, time: 1, postedBy: 703)))
        XCTAssertFalse(own(ObservedInput(kind: .mouseDown, time: 1, postedBy: 999)))                   // unknown pid
    }

    func testTheTapIgnoresMurmursOwnScrollWhileBusy() {
        var arbiter = InputArbiter()
        let scroll = ObservedInput(kind: .scroll, userData: OwnInput.murmurMark, time: 1)
        XCTAssertEqual(arbiter.observe(scroll, agentBusy: !own(scroll)), .ignore)
        let person = ObservedInput(kind: .scroll, time: 2)
        XCTAssertEqual(arbiter.observe(person, agentBusy: !own(person)), .interrupt)
    }
}

final class LiveBarLogicTests: XCTestCase {
    func testStepsReadAsTheBarShowsThem() {
        XCTAssertEqual(LiveMode.describe("click 639 361"), "Clicking")
        XCTAssertEqual(LiveMode.describe("click @\"Send\" 3 4"), "Clicking “Send”")
        XCTAssertEqual(LiveMode.failed("click 963 330"), "Clicking didn't work")
        XCTAssertEqual(LiveMode.describe("type \"Chrome\""), "Typing “Chrome”")
        XCTAssertEqual(LiveMode.describe("type \"haan\\n\""), "Typing “haan ⏎”")
        XCTAssertEqual(LiveMode.describe("press cmd+space"), "Pressing cmd+space")
        XCTAssertEqual(LiveMode.describe("scroll @\"chat list\" 0 5"), "Scrolling")
        XCTAssertEqual(LiveMode.describe("open_app \"WhatsApp\""), "Opening WhatsApp")
    }

    func testAClickOnMurmursBarIsNotATakeover() {
        OwnInput.overOwnWindow = { x, y in x > 100 && x < 400 && y < 60 }
        defer { OwnInput.overOwnWindow = nil }
        XCTAssertTrue(OwnInput.isOwn(ObservedInput(kind: .mouseDown, time: 1, x: 200, y: 30), ownPID: 1, processName: { _ in nil }))
        XCTAssertFalse(OwnInput.isOwn(ObservedInput(kind: .mouseDown, time: 1, x: 600, y: 300), ownPID: 1, processName: { _ in nil }))
    }
}

final class LiveListensToTheWholeRequestTests: XCTestCase {
    func testMurmursRuleReplacesActingMidSentence() {
        XCTAssertTrue(STLiveAgent.LIVE_PROMPT.contains(STLiveAgent.EAGER), "the prompt changed: Murmur's rule no longer replaces it")
    }

    func testOpenAIWaitsForTheEndOfWhatYouSay() throws {
        _ = LiveMode.config(.openai)
        defer { STLiveOpenAI.turnDetection = nil; STLiveOpenAI.transcriptionModel = nil }
        let backend = try OpenAIRealtimeBackend(apiKey: "k")
        let text = STDecideStructured.dumps(backend.sessionUpdate("s", []))
        XCTAssertTrue(text.contains("semantic_vad"), text)
        XCTAssertTrue(text.contains("\"eagerness\""), text)
        XCTAssertTrue(text.contains("gpt-4o-transcribe") && !text.contains("mini-transcribe"), text)
    }
}
