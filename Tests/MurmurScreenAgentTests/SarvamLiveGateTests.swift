#if canImport(AVFoundation)
import XCTest
@testable import MurmurScreenAgent

/// A Live session listening selectively, end to end without a microphone: what Sarvam heard goes in, and what the
/// session does with it comes out (the commands it runs, the model it asks, what it lets pass).
@MainActor
final class SarvamLiveGateTests: XCTestCase {
    final class Seen {
        var commands: [String] = []
        var judged: [String] = []
        var cancels = 0
        var replies: [String] = []
        var log: [String] = []
    }

    private func session(selective: Bool = true, scene: @escaping () -> ListenScene = { ListenScene() },
                         voice: VoiceMatch? = nil, judge: @escaping (Heard) async -> Bool? = { _ in nil },
                         commandTakes: Double = 0, waiting: @escaping () -> Bool = { false },
                         quickCommands: Set<String> = []) -> (SarvamLive, Seen) {
        let seen = Seen()
        var hooks = SarvamLive.Hooks(
            status: { _ in }, log: { seen.log.append($0) }, quick: { _ in false },
            command: { text in
                seen.commands.append(text)
                if commandTakes > 0 { try? await Task.sleep(nanoseconds: UInt64(commandTakes * 1_000_000_000)) }
            },
            ended: { _ in })
        hooks.selective = { selective }
        hooks.looksLikeCommand = { quickCommands.contains($0) }
        hooks.scene = scene
        hooks.cancel = { seen.cancels += 1 }
        hooks.reply = { text in
            guard waiting() else { return false }
            seen.replies.append(text)
            return true
        }
        if let voice { hooks.voice = { _, _ in (voice, 0.5) } }
        hooks.judge = { heard, _ in
            seen.judged.append(heard.text)
            return await judge(heard)
        }
        let live = SarvamLive()
        live.startForTest(hooks: hooks)
        return (live, seen)
    }

    private func settle(_ seconds: Double = 0.15) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    func testOffEverythingIsTakenAsBefore() async {
        let (live, seen) = session(selective: false)
        live.hear(.final(0, "We both have a car."))
        await settle()
        XCTAssertEqual(seen.commands, ["We both have a car."])
        XCTAssertTrue(seen.judged.isEmpty)
        live.stop(nil)
    }

    func testAPlainCommandRunsWithNoModelAsked() async {
        let (live, seen) = session()
        live.hear(.final(0, "open my mail"))
        await settle()
        XCTAssertEqual(seen.commands, ["open my mail"])
        XCTAssertTrue(seen.judged.isEmpty)
        live.stop(nil)
    }

    func testTalkThatAsksForNothingIsJudged() async {
        let (live, seen) = session(judge: { _ in false })
        live.hear(.final(0, "We both have a car."))
        await settle()
        XCTAssertEqual(seen.judged, ["We both have a car."])
        XCTAssertTrue(seen.commands.isEmpty)
        let (meant, did) = session(judge: { _ in true })
        meant.hear(.final(0, "the one with the blue cover"))
        await settle()
        XCTAssertEqual(did.commands, ["the one with the blue cover"])
        live.stop(nil)
        meant.stop(nil)
    }

    func testAFilmsLinesAreLetPassAndTheNameCounts() async {
        let film: () -> ListenScene = {
            var scene = ListenScene()
            scene.macPlaying = true
            return scene
        }
        let (live, seen) = session(scene: film, judge: { _ in false })
        live.hear(.final(0, "open the door"))
        await settle()
        XCTAssertTrue(seen.commands.isEmpty)
        XCTAssertEqual(seen.judged, ["open the door"])
        live.hear(.final(1, "Murmur, pause the video"))
        await settle()
        XCTAssertEqual(seen.commands, ["pause the video"])
        XCTAssertEqual(seen.judged.count, 1)
        live.stop(nil)
    }

    func testAnotherVoiceIsLetPassWithNoModelAsked() async {
        let known: () -> ListenScene = {
            var scene = ListenScene()
            scene.ownerKnown = true
            return scene
        }
        let (live, seen) = session(scene: known, voice: .other)
        live.soundForTest = [Float](repeating: 0.1, count: 32_000)
        live.hear(.final(0, "open my mail"))
        await settle()
        XCTAssertTrue(seen.commands.isEmpty, "\(seen.commands)")
        XCTAssertTrue(seen.judged.isEmpty)
        // By name it still counts, whoever says it.
        live.hear(.final(2, "Murmur, open my mail"))
        await settle()
        XCTAssertEqual(seen.commands, ["open my mail"])
        live.stop(nil)
    }

    func testTheOwnersVoiceGoesStraightThroughAFilm() async {
        let film: () -> ListenScene = {
            var scene = ListenScene()
            scene.macPlaying = true
            scene.echoCancelled = true
            scene.ownerKnown = true
            return scene
        }
        let (live, seen) = session(scene: film, voice: .owner, judge: { _ in false })
        live.soundForTest = [Float](repeating: 0.1, count: 32_000)
        live.hear(.final(0, "open my mail"))
        await settle()
        XCTAssertEqual(seen.commands, ["open my mail"])
        XCTAssertTrue(seen.judged.isEmpty)
        live.stop(nil)
    }

    func testSentencesKeepTheirOrderAroundASlowJudge() async {
        let (live, seen) = session(judge: { _ in
            try? await Task.sleep(nanoseconds: 300_000_000)
            return true
        })
        live.hear(.final(0, "the one with the blue cover"))  // judged, slowly
        live.hear(.final(1, "open my mail"))                 // clear at once, but said second
        await settle(0.8)
        XCTAssertEqual(seen.commands.first, "the one with the blue cover")
        XCTAssertTrue(seen.commands.contains { $0.contains("open my mail") }, "\(seen.commands) \(seen.log)")
        live.stop(nil)
    }

    func testAStopByNameIsAStopAndDoesntWait() async {
        let (live, seen) = session(judge: { _ in
            try? await Task.sleep(nanoseconds: 400_000_000)
            return true
        })
        live.hear(.final(0, "the one with the blue cover"))
        live.hear(.final(1, "Murmur, stop"))
        await settle(0.1)
        XCTAssertTrue(seen.log.contains { $0.contains("stopped by voice") }, "\(seen.log)")
        await settle(0.7)
        XCTAssertTrue(seen.commands.isEmpty, "\(seen.commands)")
        live.stop(nil)
    }

    func testByNameDoesntWaitBehindASentenceBeingJudged() async {
        let (live, seen) = session(judge: { _ in
            try? await Task.sleep(nanoseconds: 500_000_000)
            return false
        })
        live.hear(.final(0, "it was a long night"))
        live.hear(.final(1, "Murmur, open my mail"))
        await settle(0.15)
        XCTAssertEqual(seen.commands, ["open my mail"])
        live.stop(nil)
    }

    func testAStopDoesntWaitAndWhatWasSaidBeforeItIsLeft() async {
        let (live, seen) = session(judge: { _ in
            try? await Task.sleep(nanoseconds: 400_000_000)
            return true
        })
        live.hear(.final(0, "the one with the blue cover"))
        live.hear(.final(1, "stop"))
        await settle(0.1)
        XCTAssertTrue(seen.log.contains { $0.contains("stopped by voice") }, "\(seen.log)")
        await settle(0.7)
        XCTAssertTrue(seen.commands.isEmpty, "\(seen.commands)")
        live.stop(nil)
    }

    func testNoAnswerOnAQuietDeskTakesItAsBefore() async {
        let (live, seen) = session(judge: { _ in nil })
        live.hear(.final(0, "the one with the blue cover"))
        await settle()
        XCTAssertEqual(seen.commands, ["the one with the blue cover"])
        let film: () -> ListenScene = {
            var scene = ListenScene()
            scene.macPlaying = true
            return scene
        }
        let (noisy, heard) = session(scene: film, judge: { _ in nil })
        noisy.hear(.final(0, "open the door"))
        await settle()
        XCTAssertTrue(heard.commands.isEmpty)
        live.stop(nil)
        noisy.stop(nil)
    }

    func testTheRestOfASentenceStillJoins() async {
        let (live, seen) = session(commandTakes: 0.6)
        live.hear(.final(0, "And in the second window open"))
        await settle(0.1)
        live.hear(.final(1, "Instagram."))
        await settle(1.5)
        XCTAssertTrue(seen.judged.isEmpty, "\(seen.judged)")
        XCTAssertTrue(seen.commands.contains { $0.contains("second window open Instagram") }, "\(seen.commands)")
        live.stop(nil)
    }

    func testAnAnswerToATaskThatWaits() async {
        var waiting = false
        let asked: () -> ListenScene = {
            var scene = ListenScene()
            scene.asked = waiting ? "Which account?" : nil
            return scene
        }
        let (live, seen) = session(scene: asked, commandTakes: 0.8, waiting: { waiting })
        live.hear(.final(0, "sign in to my bank"))
        await settle(0.1)
        waiting = true
        live.hear(.final(1, "the second one"))
        await settle(0.2)
        XCTAssertEqual(seen.replies, ["the second one"])
        XCTAssertTrue(seen.judged.isEmpty)
        live.stop(nil)
    }

    func testPauseAloneWhileSomethingPlaysIsForWhatPlays() async {
        let playing: () -> ListenScene = {
            var scene = ListenScene()
            scene.mediaPlaying = true
            return scene
        }
        let (live, seen) = session(scene: playing, commandTakes: 0.5)
        live.hear(.final(0, "Pause the Netflix."))
        await settle(0.1)
        live.hear(.final(1, "Pause."))
        await settle(0.2)
        XCTAssertFalse(seen.log.contains { $0.contains("stopped by voice") }, "\(seen.log)")
        await settle(0.6)
        XCTAssertTrue(seen.commands.contains("Pause."), "\(seen.commands)")
        // With nothing playing it's a stop, as it was.
        let (quiet, heard) = session(commandTakes: 0.5)
        quiet.hear(.final(0, "open my mail"))
        await settle(0.1)
        quiet.hear(.final(1, "Pause."))
        await settle(0.2)
        XCTAssertTrue(heard.log.contains { $0.contains("stopped by voice") }, "\(heard.log)")
        live.stop(nil)
        quiet.stop(nil)
    }

    func testAQuickCommandNeverWaitsForTheModel() async {
        let (live, seen) = session(judge: { _ in false }, quickCommands: ["volume thirty"])
        live.hear(.final(0, "volume thirty"))
        await settle()
        XCTAssertEqual(seen.commands, ["volume thirty"])
        XCTAssertTrue(seen.judged.isEmpty)
        live.stop(nil)
    }

    func testFillersNeverReachTheModel() async {
        let (live, seen) = session(judge: { _ in true })
        live.hear(.final(0, "hmm"))
        live.hear(.final(1, "I see."))
        await settle()
        XCTAssertTrue(seen.judged.isEmpty)
        XCTAssertTrue(seen.commands.isEmpty)
        live.stop(nil)
    }
}
#endif
