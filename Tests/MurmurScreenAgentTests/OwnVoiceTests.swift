import XCTest
@testable import MurmurScreenAgent

/// Live hears its own answers through the speakers: they're never taken for a command.
final class OwnVoiceTests: XCTestCase {
    func testWhatItSaidIsItsOwn() {
        var own = OwnVoice()
        XCTAssertFalse(own.covers(from: 1, to: 2))
        own.began("Your meeting with the design team is at four thirty.", at: 10)
        XCTAssertTrue(own.speaking)
        XCTAssertTrue(own.covers(from: 9, to: 11))
        XCTAssertTrue(own.isEcho("meeting with the design team is at four"))
        XCTAssertFalse(own.isEcho("open the calendar and move it"))
        own.ended(at: 14)
        XCTAssertFalse(own.speaking)
        XCTAssertTrue(own.covers(from: 14.3, to: 16), "the room still rings")
        XCTAssertFalse(own.covers(from: 14.6, to: 16), "said after it ended")
        XCTAssertFalse(own.covers(from: 7, to: 9.9), "said before it began")
    }

    func testOnHeadphonesYouAreHeardAsUsual() {
        var own = OwnVoice()
        own.began("I found three files about the budget in Downloads.", at: 5, aloud: false)
        XCTAssertFalse(own.speaking)
        XCTAssertFalse(own.covers(from: 5, to: 7))
        XCTAssertFalse(own.leaked("open the second one", from: 6, to: 7))
        XCTAssertTrue(own.leaked("three files about the budget", from: 6, to: 8), "a Bluetooth speaker after all")
        own.ended(at: 9)
        XCTAssertFalse(own.leaked("three files about the budget", from: 14, to: 16))
    }

    func testADroppedConnectionStartsTheClockAgain() {
        var own = OwnVoice()
        own.began("Here's what I found.", at: 100)
        own.clockRestarted(after: 102)
        XCTAssertTrue(own.covers(from: 0.2, to: 1))
        own.ended(at: 2)
        XCTAssertFalse(own.covers(from: 3, to: 4))
    }

    func testStopOverItsVoice() {
        var own = OwnVoice()
        own.began("I found three files about the budget.", at: 0)
        for heard in ["stop", "Murmur, stop", "ruko ruko", "बस करो", "रुको"] { XCTAssertTrue(own.asksForQuiet(heard), heard) }
        XCTAssertFalse(own.asksForQuiet("three files about the budget"))
        own.began("The bus will stop here at nine. You can wait inside, and open the app for the calendar.", at: 5)
        XCTAssertTrue(own.asksForQuiet("stop"), "its own word, but said alone")
        XCTAssertFalse(own.isEcho("open the calendar"), "its words, not its sentence")
        own.began("Stop the timer first.", at: 7)
        XCTAssertFalse(own.asksForQuiet("stop"), "how its own sentence begins")
        own.began("Should I stop the timer?", at: 9)
        XCTAssertFalse(own.asksForQuiet("should I stop the timer"), "its own word")
    }
}
