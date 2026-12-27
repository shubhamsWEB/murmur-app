import XCTest
@testable import MurmurScreenAgent

/// Live's typed answers and its orb, without a window: timing, where a box goes, "okay", what the orb shows.
final class LiveAnswerLayoutTests: XCTestCase {
    let screen = CGRect(x: 0, y: 25, width: 1440, height: 875)
    let home = CGPoint(x: 720, y: 170)
    let size = CGSize(width: 360, height: 106)

    // MARK: Timing

    func testTypesAtAbout45CharactersASecond() {
        XCTAssertEqual(LiveAnswerTiming.charactersPerSecond(80), 45)
        XCTAssertEqual(LiveAnswerTiming.typed(80, elapsed: 1), 45)
        XCTAssertEqual(LiveAnswerTiming.typed(80, elapsed: 0), 0)
        XCTAssertEqual(LiveAnswerTiming.typed(80, elapsed: 10), 80)
        XCTAssertEqual(LiveAnswerTiming.typed(80, elapsed: 0, reduceMotion: true), 80, "Reduce Motion shows it whole")
    }

    func testALongAnswerNeverTakesMoreThanSixSecondsToType() {
        XCTAssertEqual(LiveAnswerTiming.typingTime(1200), 6, accuracy: 0.001)
        XCTAssertLessThanOrEqual(LiveAnswerTiming.typingTime(270), 6.001)
    }

    func testStaysFourSecondsPlusASecondPer15Words() {
        XCTAssertEqual(LiveAnswerTiming.readingTime(words: 0), 4)
        XCTAssertEqual(LiveAnswerTiming.readingTime(words: 30), 6)
        XCTAssertEqual(LiveAnswerTiming.readingTime(words: 1000), 20, "never more than 20 s")
    }

    func testTheTimeLineIsFullWhileTypingThenRunsDown() {
        XCTAssertEqual(LiveAnswerTiming.timeLeft(elapsed: 1, typing: 2, reading: 4), 1)
        XCTAssertEqual(LiveAnswerTiming.timeLeft(elapsed: 4, typing: 2, reading: 4), 0.5, accuracy: 0.0001)
        XCTAssertEqual(LiveAnswerTiming.timeLeft(elapsed: 9, typing: 2, reading: 4), 0)
    }

    // MARK: Where a box goes

    func testBesideTheTargetOnItsRightWithTheLineLevelWithTheHeader() {
        let line = CGRect(x: 240, y: 380, width: 280, height: 22)  // a line of code
        let p = LiveAnswerPlacement.place(size: size, target: line, home: home, screen: screen, avoid: [])
        XCTAssertEqual(p.side, .right)
        XCTAssertEqual(p.box.minX, line.maxX + LiveAnswerPlacement.gap)
        XCTAssertEqual(p.dot?.y, line.midY)
        XCTAssertEqual(p.joint?.y, line.midY)
        XCTAssertEqual(p.joint?.x, p.box.minX)
        XCTAssertEqual(p.box.minY, line.midY - LiveAnswerPlacement.jointDrop)
        XCTAssertFalse(p.box.intersects(line))
    }

    func testOnTheLeftWhenTheRightIsOffScreen() {
        let button = CGRect(x: 1250, y: 400, width: 120, height: 32)
        let p = LiveAnswerPlacement.place(size: size, target: button, home: home, screen: screen, avoid: [])
        XCTAssertEqual(p.side, .left)
        XCTAssertLessThanOrEqual(p.box.maxX, button.minX - 40)
        XCTAssertEqual(p.joint?.x, p.box.maxX)
    }

    func testABoxByThePointerIsAlwaysWholeAndNeverUnderIt() {
        for p in [CGPoint(x: 1435, y: 895), CGPoint(x: 5, y: 40), CGPoint(x: 1430, y: 60), CGPoint(x: 700, y: 890)] {
            let beside = LiveAnswerPlacement.beside(p, size: size, screen: screen)
            let box = LiveAnswerPlacement.place(size: size, target: nil, home: beside, screen: screen, avoid: []).box
            XCTAssertTrue(screen.contains(box), "\(p)")
            XCTAssertFalse(box.contains(p), "\(p)")
        }
    }

    func testBelowWhenNeitherSideHasRoom() {
        let wide = CGRect(x: 100, y: 200, width: 1240, height: 40)
        let p = LiveAnswerPlacement.place(size: size, target: wide, home: home, screen: screen, avoid: [])
        XCTAssertEqual(p.side, .below)
        XCTAssertGreaterThan(p.box.minY, wide.maxY)
        XCTAssertTrue(screen.contains(p.box))
    }

    func testNeverOnAnotherBox() {
        let line = CGRect(x: 240, y: 380, width: 280, height: 22)
        let first = LiveAnswerPlacement.place(size: size, target: line, home: home, screen: screen, avoid: [])
        let below = CGRect(x: 240, y: 410, width: 200, height: 22)
        let second = LiveAnswerPlacement.place(size: size, target: below, home: home, screen: screen, avoid: [first.box])
        XCTAssertFalse(second.box.intersects(first.box))
        XCTAssertFalse(second.box.intersects(below))
    }

    func testAlwaysOnScreenAndNeverOverTheTarget() {
        for target in [CGRect(x: 5, y: 860, width: 40, height: 30), CGRect(x: 1400, y: 30, width: 30, height: 20),
                       CGRect(x: 700, y: 450, width: 10, height: 10), CGRect(x: 0, y: 25, width: 1440, height: 870)] {
            let p = LiveAnswerPlacement.place(size: size, target: target, home: home, screen: screen, avoid: [])
            XCTAssertTrue(screen.insetBy(dx: 11, dy: 11).contains(p.box), "\(target) -> \(p.box)")
            if target.width < 1000 { XCTAssertFalse(p.box.intersects(target), "\(target) -> \(p.box)") }
        }
    }

    func testAPointTargetPutsTheDotOnThePoint() {
        let p = LiveAnswerPlacement.place(size: size, target: CGRect(x: 600, y: 500, width: 0, height: 0), home: home,
                                          screen: screen, avoid: [])
        XCTAssertEqual(p.dot?.x ?? 0, 601, accuracy: 1.5)
        XCTAssertEqual(p.dot?.y ?? 0, 500, accuracy: 1.5)
    }

    func testAboutNothingOnScreenItGoesUnderTheOrbAndTheNextUnderThat() {
        let orb = CGRect(x: 670, y: 35, width: 100, height: 100)
        let first = LiveAnswerPlacement.place(size: size, target: nil, home: home, screen: screen, avoid: [orb])
        XCTAssertEqual(first.side, .home)
        XCTAssertNil(first.dot)
        XCTAssertEqual(first.box.midX, home.x)
        XCTAssertEqual(first.box.minY, home.y)
        let second = LiveAnswerPlacement.place(size: size, target: nil, home: home, screen: screen, avoid: [orb, first.box])
        XCTAssertEqual(second.box.minY, first.box.maxY + 12)
    }

    // MARK: Words

    func testOkayClosesTheAnswers() {
        for said in ["Okay.", "OK", "okay got it", "Theek hai", "accha", "Got it, thanks", "alright"] {
            XCTAssertTrue(LiveAnswerWords.isOkay(said), said)
        }
        for said in ["thank you", "open chrome", "okay open chrome", "ok so what is the price of this", ""] {
            XCTAssertFalse(LiveAnswerWords.isOkay(said), said)
        }
    }

    func testAnswersAreTypedAsPlainLines() {
        let md = "## Today\n- **Design review** at 4 pm\n- see [the doc](https://example.com)\n\n1. Open `Xcode`"
        XCTAssertEqual(LiveAnswerText.plain(md), "Today\n• Design review at 4 pm\n• see the doc\n1. Open Xcode")
        XCTAssertEqual(LiveAnswerText.plain("  Line 42 crashes: account is nil.  "), "Line 42 crashes: account is nil.")
    }

    // MARK: The orb

    func testTheMascotsMoveFollowsWhatMurmurIsDoing() {
        XCTAssertEqual(MascotClip.clip(look: .resting, done: false), .idle)
        XCTAssertEqual(MascotClip.clip(look: .starting, done: false), .idle)
        XCTAssertEqual(MascotClip.clip(look: .speaking, done: false), .idle)
        XCTAssertEqual(MascotClip.clip(look: .listening, done: false), .listening)
        XCTAssertEqual(MascotClip.clip(look: .thinking, done: false), .thinking)
        XCTAssertEqual(MascotClip.clip(look: .working, done: false), .thinking)
        XCTAssertEqual(MascotClip.clip(look: .resting, done: true), .done, "a finished task hops, whatever else")
        XCTAssertEqual(MascotClip.clip(look: .listening, done: true), .done)
        // The folders of frames are named for the moves.
        XCTAssertEqual(MascotClip.allCases.map(\.rawValue), ["Idle", "Listening", "Thinking", "Done"])
    }

    func testTheMascotsFrames() {
        // Thirty a second, going round.
        XCTAssertEqual(MascotClip.idle.frame(at: 0, of: 120), 0)
        XCTAssertEqual(MascotClip.idle.frame(at: 0.5, of: 120), 15)
        XCTAssertEqual(MascotClip.idle.frame(at: 3.99, of: 120), 119)
        XCTAssertEqual(MascotClip.idle.frame(at: 4.0, of: 120), 0)
        XCTAssertEqual(MascotClip.listening.frame(at: 7201.5, of: 60), 45, "still in step after two hours")
        // Done plays once and stays on the check mark.
        XCTAssertEqual(MascotClip.done.frame(at: 1.0, of: 54), 30)
        XCTAssertEqual(MascotClip.done.frame(at: 60, of: 54), 53)
        // Nothing odd in, nothing odd out.
        XCTAssertEqual(MascotClip.idle.frame(at: -1, of: 120), 0)
        XCTAssertEqual(MascotClip.idle.frame(at: .infinity, of: 120), 0)
        XCTAssertEqual(MascotClip.done.frame(at: .nan, of: 54), 53)
        XCTAssertEqual(MascotClip.idle.frame(at: 1, of: 0), 0)
        // Less motion: the pose.
        XCTAssertEqual(MascotClip.thinking.stillFrame(of: 90), 0)
        XCTAssertEqual(MascotClip.done.stillFrame(of: 54), 53)
        XCTAssertEqual(MascotClip.done.stillFrame(of: 0), 0)
        // One move gives way to the next without the bird going see-through.
        XCTAssertEqual(MascotClip.blend(at: 0).old, 1)
        XCTAssertEqual(MascotClip.blend(at: 0).new, 0)
        XCTAssertEqual(MascotClip.blend(at: 0.1).old, 1)
        XCTAssertEqual(MascotClip.blend(at: 0.1).new, 0.5, accuracy: 0.001)
        XCTAssertEqual(MascotClip.blend(at: 0.15).old, 0.5, accuracy: 0.001)
        XCTAssertEqual(MascotClip.blend(at: 0.2).old, 0)
        XCTAssertEqual(MascotClip.blend(at: 0.2).new, 1)
        XCTAssertEqual(MascotClip.blend(at: 500).new, 1)
    }

    func testTheOrbFollowsTheSession() {
        XCTAssertEqual(LiveOrbLook.look(for: .listening, level: 0), .resting, "waiting for you to talk")
        XCTAssertEqual(LiveOrbLook.look(for: .listening, level: 0.4), .listening, "you started talking")
        XCTAssertEqual(LiveOrbLook.look(for: .hearing, level: 0), .listening)
        XCTAssertEqual(LiveOrbLook.look(for: .thinking, level: 0), .thinking)
        XCTAssertEqual(LiveOrbLook.look(for: .working, level: 0), .working)
        XCTAssertEqual(LiveOrbLook.look(for: .speaking, level: 0), .speaking)
        XCTAssertEqual(LiveOrbLook.look(for: .starting, level: 0), .starting)
    }

    func testTheCaptionShowsYourWordsAndHidesTheStepWhileAnAnswerIsUp() {
        XCTAssertEqual(LiveOrbLook.caption(phase: .hearing, detail: "why does this crash", answersShown: false),
                       "why does this crash")
        XCTAssertEqual(LiveOrbLook.caption(phase: .thinking, detail: "why does this crash", answersShown: true),
                       "why does this crash")
        XCTAssertEqual(LiveOrbLook.caption(phase: .working, detail: "Opening Chrome", answersShown: false), "Opening Chrome")
        XCTAssertNil(LiveOrbLook.caption(phase: .working, detail: "Opening Chrome", answersShown: true))
        XCTAssertNil(LiveOrbLook.caption(phase: .listening, detail: "", answersShown: false))
    }

    // MARK: Only answers on screen

    func testSecretsAreMaskedNeverTyped() {
        let key = "sk-proj-" + "Ab3dEf9hIj2kLmN0pQrS7uVwXyZ1"
        let out = LiveAnswerFilter.clean("Your OpenAI key is \(key), keep it safe.")
        XCTAssertFalse(out.contains(key), out)
        XCTAssertFalse(LiveAnswerFilter.clean("Set Authorization: Bearer abcDEF123456ghiJKL789").contains("abcDEF123456ghiJKL789"))
        XCTAssertEqual(LiveAnswerFilter.clean("The password is hunter2!"), "The password is ••••")
        XCTAssertEqual(LiveAnswerFilter.clean("Your OTP 482913 expires soon."), "Your OTP •••• expires soon.")
        XCTAssertEqual(LiveAnswerFilter.clean("Card 4111 1111 1111 1234 was charged."), "Card •••• 1234 was charged.")
        // Ordinary words stay.
        XCTAssertEqual(LiveAnswerFilter.clean("Your password is incorrect."), "Your password is incorrect.")
        XCTAssertEqual(LiveAnswerFilter.clean("Call 9876543210 for support."), "Call 9876543210 for support.")
    }

    func testTheModelsThinkingAndLogLinesAreLeftOut() {
        XCTAssertEqual(LiveAnswerFilter.clean("<thinking>The user wants the crash. Check line 42.</thinking>Line 42 is nil."),
                       "Line 42 is nil.")
        XCTAssertEqual(LiveAnswerFilter.clean("The user wants to know the price. I need to read the page. Nifty is at the top right."),
                       "Nifty is at the top right.")
        XCTAssertEqual(LiveAnswerFilter.clean("live: heard: open chrome\nnew agent brain: error capture\nOpened Chrome."),
                       "Opened Chrome.")
        XCTAssertEqual(LiveAnswerFilter.clean("2026-12-17 19:31:02 socket closed"), "")
        XCTAssertEqual(LiveAnswerFilter.clean("{\"type\":\"error\",\"code\":401}"), "")
        XCTAssertEqual(LiveAnswerFilter.clean("Done."), "", "a bare done is a line under the orb, not a box")
        XCTAssertEqual(LiveAnswerFilter.clean("Let me check. I'll now open it."), "")
        XCTAssertEqual(LiveAnswerFilter.clean("Opened YouTube in the first window."), "Opened YouTube in the first window.")
    }
}
