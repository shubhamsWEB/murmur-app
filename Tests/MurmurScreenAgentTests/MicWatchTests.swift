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

    func testAMicrophoneThatNeverComesBackEndsLiveInsteadOfLeavingItDeaf() {
        var watch = MicWatch()
        var verdicts: [MicWatch.Verdict] = []
        for _ in 0..<8 { verdicts.append(watch.look(nothing, plain: true, answered: false, quietFor: 1)) }
        XCTAssertEqual(verdicts.filter { if case .restart = $0 { return true } else { return false } }.count, 3)
        XCTAssertEqual(verdicts.last, .lost)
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
