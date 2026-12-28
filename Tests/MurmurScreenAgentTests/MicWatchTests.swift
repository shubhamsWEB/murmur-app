import XCTest
@testable import MurmurScreenAgent

final class MicWatchTests: XCTestCase {
    private let sound = MicPulse.Seen(buffers: 40, onlySilence: false, loud: false)
    private let nothing = MicPulse.Seen()

    /// 27 Dec, twice: back on the plain microphone, no sound arrived again, and Live sat there until it was stopped.
    func testAMicrophoneThatStopsDeliveringIsStartedAgainWithinSeconds() {
        var watch = MicWatch()
        for _ in 0..<30 { XCTAssertEqual(watch.look(sound, plain: false, answered: true, quietFor: 0), .fine) }
        XCTAssertEqual(watch.look(nothing, plain: true, answered: false, quietFor: 1), .fine, "one empty look: a fresh start is under way")
        XCTAssertEqual(watch.look(nothing, plain: true, answered: false, quietFor: 2), .restart("no sound arrived for 2 s"))
        // It comes back: all is well again, and the next stall, an hour on, gets its own fresh start.
        for _ in 0..<90 { XCTAssertEqual(watch.look(sound, plain: true, answered: false, quietFor: 3), .fine) }
        _ = watch.look(nothing, plain: true, answered: false, quietFor: 1)
        XCTAssertEqual(watch.look(nothing, plain: true, answered: false, quietFor: 2), .restart("no sound arrived for 2 s"))
    }

    /// 28 Dec: "Live mode lost the microphone. Start it again." in the middle of a task, after a few seconds of trouble.
    func testAMicrophoneAwayForAMinuteIsWaitedForAndOnlyTwoMinutesEndLive() {
        var watch = MicWatch()
        var verdicts: [MicWatch.Verdict] = []
        for _ in 0..<60 { verdicts.append(watch.look(nothing, plain: true, answered: false, quietFor: 1)) }
        XCTAssertFalse(verdicts.contains(.lost))
        let restarts = verdicts.filter { if case .restart = $0 { return true } else { return false } }.count
        XCTAssertTrue((8...16).contains(restarts), "tried again and again, but not every second: \(restarts)")
        XCTAssertEqual(watch.look(sound, plain: true, answered: false, quietFor: 1), .fine, "back")
        verdicts = (0..<(MicWatch.giveUpAfter + 5)).map { _ in watch.look(nothing, plain: true, answered: false, quietFor: 1) }
        XCTAssertGreaterThanOrEqual(verdicts.firstIndex(of: .lost) ?? 0, MicWatch.giveUpAfter - 1)
        XCTAssertTrue(verdicts.contains(.lost))
    }

    /// 28 Dec: the looks that queued up behind an open "Go ahead?" ran in one go when it was answered.
    func testLooksHeldUpByAnOpenQuestionCountAsOne() {
        var watch = MicWatch(), pace = LookPace()
        var verdicts: [MicWatch.Verdict] = [], looks = 0
        for second in 0..<5 where pace.due(Double(second)) {
            verdicts.append(watch.look(sound, plain: true, answered: true, quietFor: 0))
        }
        // Thirty seconds of question, then thirty looks within a few milliseconds: all the sound is in the first.
        for held in 0..<30 where pace.due(35 + Double(held) * 0.001) {
            looks += 1
            verdicts.append(watch.look(held == 0 ? sound : nothing, plain: true, answered: false, quietFor: 30))
        }
        if pace.due(36) { verdicts.append(watch.look(sound, plain: true, answered: true, quietFor: 0)) }
        XCTAssertEqual(looks, 1)
        XCTAssertEqual(verdicts, Array(repeating: .fine, count: 7))
        // Without the pace, those looks alone restart a microphone that was never gone.
        var unpaced = MicWatch()
        let all = (0..<30).map { unpaced.look($0 == 0 ? sound : nothing, plain: true, answered: false, quietFor: 30) }
        XCTAssertTrue(all.contains { if case .restart = $0 { return true } else { return false } })
    }

    func testAMicrophoneThatStopsAndStartsKeepsLiveGoingAndIsLeftPlain() {
        var watch = MicWatch()
        for round in 0..<40 {
            for _ in 0..<5 { XCTAssertEqual(watch.look(sound, plain: true, answered: true, quietFor: 0), .fine) }
            for _ in 0..<5 { XCTAssertNotEqual(watch.look(nothing, plain: true, answered: false, quietFor: 1), .lost) }
            if round >= 1 { XCTAssertTrue(watch.keepPlain) }
        }
        for _ in 0..<60 { _ = watch.look(sound, plain: true, answered: true, quietFor: 0) }
        XCTAssertFalse(watch.keepPlain, "a good minute forgets it")
    }

    func testDigitalSilenceFromThePlainMicrophoneGetsOneFreshStartAndVoiceProcessingsSilenceNone() {
        let silence = MicPulse.Seen(buffers: 40, onlySilence: true, loud: false)
        var processed = MicWatch()
        for _ in 0..<60 { XCTAssertEqual(processed.look(silence, plain: false, answered: false, quietFor: 1), .fine) }
        var plain = MicWatch()
        var verdicts: [MicWatch.Verdict] = []
        for _ in 0..<40 { verdicts.append(plain.look(silence, plain: true, answered: false, quietFor: 1)) }
        XCTAssertEqual(verdicts.filter { $0 != .fine }, [.restart("nothing but silence for 4 s")], "a muted microphone isn't restarted forever")
        // A quiet room is not silence.
        var room = MicWatch()
        for _ in 0..<60 { XCTAssertEqual(room.look(sound, plain: true, answered: false, quietFor: 100), .fine) }
    }

    func testSpeechLoudSoundWithNoAnswerConnectsAgainAtMostTwice() {
        let speech = MicPulse.Seen(buffers: 40, onlySilence: false, loud: true)
        var watch = MicWatch()
        var verdicts: [MicWatch.Verdict] = []
        for second in 0..<120 { verdicts.append(watch.look(speech, plain: true, answered: false, quietFor: Double(second))) }
        XCTAssertEqual(verdicts.filter { $0 == .reconnect }.count, 2)
        XCTAssertEqual(verdicts.firstIndex(of: .reconnect), 12, "after 12 s unanswered")
        // Being answered is being heard: someone talking for a minute never reconnects.
        var heard = MicWatch()
        for second in 0..<60 {
            XCTAssertEqual(heard.look(speech, plain: true, answered: second % 3 == 0, quietFor: Double(second % 3)), .fine)
        }
    }

    func testThePulseCountsWhatArrivedSinceTheLastLook() {
        let pulse = MicPulse()
        XCTAssertEqual(pulse.take(), MicPulse.Seen())
        pulse.note(level: 0)
        pulse.note(level: 0)
        XCTAssertEqual(pulse.take(), MicPulse.Seen(buffers: 2, onlySilence: true, loud: false))
        pulse.note(level: 0.1)
        pulse.note(level: 0.6)
        XCTAssertEqual(pulse.take(), MicPulse.Seen(buffers: 2, onlySilence: false, loud: true))
        XCTAssertEqual(pulse.take().buffers, 0)
    }
}
