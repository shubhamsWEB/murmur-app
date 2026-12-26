import XCTest
@testable import MurmurScreenAgent

/// What Live acts on and what it lets pass: a film, other people, a call, and the user's own commands.
final class ListenGateTests: XCTestCase {
    private func heard(_ text: String, voice: VoiceMatch = .unsure, kind: Heard.Kind = .request,
                       continues: Bool = false) -> Heard {
        Heard(text: text, named: LiveName.addressed(text), voice: voice,
              asks: ListenGate.asks(text), continues: continues, kind: kind)
    }

    private func scene(_ change: (inout ListenScene) -> Void = { _ in }) -> ListenScene {
        var scene = ListenScene()
        change(&scene)
        return scene
    }

    private func acts(_ verdict: ListenVerdict) -> Bool { if case .act = verdict { return true } else { return false } }
    private func ignores(_ verdict: ListenVerdict) -> Bool { if case .ignore = verdict { return true } else { return false } }
    private func asks(_ verdict: ListenVerdict) -> Bool { if case .ask = verdict { return true } else { return false } }

    // MARK: the name

    func testTheNameHoweverItWasHeard() {
        for said in ["Murmur, open my mail", "Hey Murmur, what's on my calendar?", "marmar open YouTube", "Mur mur, play it",
                     "Okay, murmer. Close this tab.", "Open my mail, Murmur.", "Murmur.", "mermer kholo WhatsApp",
                     "Murmur, is it raining?", "open my mail murmur", "Murmur stop", "send it to Priya, Murmur"] {
            XCTAssertTrue(LiveName.addressed(said), said)
        }
    }

    func testTalkThatOnlyMentionsIt() {
        for said in ["Open Murmur", "Murmur's website is down", "I was telling him about Murmur", "mama do this",
                     "The murmur of the crowd grew louder", "quit murmur", "Open my mail", "", "switch to Murmur",
                     "search for Murmur", "what is a heart murmur", "push the changes to murmur",
                     "and then he heard a murmur", "Murmurs of the heart are common", "Murmur is a voice assistant",
                     "mur mur is what they call it"] {
            XCTAssertFalse(LiveName.addressed(said), said)
        }
    }

    func testTheNameComesOffTheRequest() {
        XCTAssertEqual(LiveName.without("Murmur, open my mail"), "open my mail")
        XCTAssertEqual(LiveName.without("Hey Murmur, what's on my calendar?"), "what's on my calendar?")
        XCTAssertEqual(LiveName.without("Mur mur, play it"), "play it")
        XCTAssertEqual(LiveName.without("Open my mail, Murmur."), "Open my mail")
        XCTAssertEqual(LiveName.without("Murmur."), "")
        XCTAssertEqual(LiveName.without("Open Murmur"), "Open Murmur")
        XCTAssertEqual(LiveName.without("open my mail"), "open my mail")
    }

    // MARK: commands are as easy as they were

    func testAPlainCommandOnAQuietDeskGoesStraightThrough() {
        // Nobody's voice is known yet, nothing is playing: exactly as before, and no model is asked.
        for said in ["open my mail", "WhatsApp kholo", "what's the on-road price of the XUV 700", "play the next video",
                     "isko band karo", "search for flights to Raipur"] {
            XCTAssertTrue(acts(ListenGate.decide(heard(said), scene())), said)
        }
    }

    func testTheOwnersVoiceIsNeverMadeToWait() {
        let film = scene { $0.macPlaying = true; $0.echoCancelled = true; $0.ownerKnown = true; $0.noisy = true }
        XCTAssertTrue(acts(ListenGate.decide(heard("open my mail", voice: .owner), film)))
        XCTAssertTrue(acts(ListenGate.decide(heard("pause the video", voice: .known("Papa")), film)))
        // The rest of a sentence, and a correction, in a known voice.
        XCTAssertTrue(acts(ListenGate.decide(heard("Instagram.", voice: .owner, continues: true), film)))
        XCTAssertTrue(acts(ListenGate.decide(heard("No, in Safari", voice: .owner, continues: true), film)))
    }

    func testByNameAlwaysCounts() {
        let loud = scene { $0.macPlaying = true; $0.onCall = true; $0.noisy = true }
        XCTAssertTrue(acts(ListenGate.decide(heard("Murmur, send it"), loud)))
        XCTAssertTrue(acts(ListenGate.decide(heard("Murmur, I think that's fine"), scene())))
    }

    func testAnswersAndOkaysOnAQuietDesk() {
        let waiting = scene { $0.working = true; $0.asked = "Which account?" }
        XCTAssertTrue(acts(ListenGate.decide(heard("the second one", kind: .reply), waiting)))
        XCTAssertTrue(acts(ListenGate.decide(heard("done", voice: .owner, kind: .reply), waiting)))
        XCTAssertTrue(acts(ListenGate.decide(heard("okay", kind: .okay), scene())))
    }

    func testStopIsObeyed() {
        XCTAssertTrue(acts(ListenGate.decide(heard("stop", kind: .stop), scene { $0.macPlaying = true; $0.working = true })))
        XCTAssertTrue(acts(ListenGate.decide(heard("ruk ja", voice: .owner, kind: .stop), scene { $0.onCall = true })))
    }

    // MARK: what isn't for Murmur

    func testAnotherVoiceIsLetPass() {
        let quiet = scene { $0.ownerKnown = true }
        XCTAssertTrue(ignores(ListenGate.decide(heard("open my mail", voice: .other), quiet)))
        XCTAssertTrue(ignores(ListenGate.decide(heard("stop", voice: .other, kind: .stop), quiet)))
        // By name it still counts: the one way that never fails, should a voiceprint ever be wrong about its owner.
        XCTAssertTrue(acts(ListenGate.decide(heard("Murmur, open my mail", voice: .other), quiet)))
        XCTAssertTrue(ignores(ListenGate.decide(heard("yes", voice: .other, kind: .reply), scene { $0.working = true; $0.asked = "Send it?" })))
    }

    func testAVoiceprintOfAFilmMixedInRulesNobodyOut() {
        // The film is loud in the microphone and isn't being taken out: "not the owner" may be the owner over the film.
        let film = scene { $0.macPlaying = true; $0.ownerKnown = true }
        XCTAssertTrue(asks(ListenGate.decide(heard("open my mail", voice: .other), film)))
        XCTAssertTrue(acts(ListenGate.decide(heard("Murmur, open my mail", voice: .other), film)))
    }

    func testTalkThatAsksForNothingIsAskedAbout() {
        // 17 Dec, with Live on: these became tasks.
        for said in ["haan, a gae ghar.", "We both have a car.", "I never said that to her", "It was a long night"] {
            XCTAssertTrue(asks(ListenGate.decide(heard(said), scene())), said)
            // In your own voice with nobody else about it's taken at its word, as it always was; with a film on, asked.
            XCTAssertTrue(acts(ListenGate.decide(heard(said, voice: .owner), scene())), said)
            XCTAssertTrue(asks(ListenGate.decide(heard(said, voice: .owner), scene { $0.macPlaying = true })), said)
        }
    }

    func testCommandsWithoutARequestWordStillGoStraightThrough() {
        // None of these has one of Live's request words; each waited for the model before this list.
        for said in ["refresh the page", "new tab", "undo", "zoom in", "email Priya that I'm running late",
                     "draft a mail to my manager", "rename this file to report", "bookmark this page", "weather today",
                     "timer for 5 minutes", "battery kitni hai", "volume badhao", "gaana badlo",
                     "Slack pe Rahul ko bolo main late hoon"] {
            XCTAssertTrue(acts(ListenGate.decide(heard(said), scene())), said)
        }
    }

    func testAFilmsRequestsAreAskedAbout() {
        // Not taken out of the microphone (no voice processing on this microphone, or it's off).
        let film = scene { $0.macPlaying = true }
        XCTAssertTrue(asks(ListenGate.decide(heard("open the door"), film)))
        XCTAssertTrue(asks(ListenGate.decide(heard("call me when you reach home"), film)))
        XCTAssertTrue(asks(ListenGate.decide(heard("No, not that", continues: true), film)))
        XCTAssertTrue(asks(ListenGate.decide(heard("yes", kind: .reply), scene { $0.macPlaying = true; $0.working = true; $0.asked = "Send it?" })))
        // Taken out, and the owner's voice known: a voice that doesn't match is still doubted.
        let known = scene { $0.macPlaying = true; $0.echoCancelled = true; $0.ownerKnown = true }
        XCTAssertTrue(asks(ListenGate.decide(heard("open the door"), known)))
        // Taken out, nobody's voice known yet: what's left in the microphone is the user, when it asks for something.
        let takenOut = scene { $0.macPlaying = true; $0.echoCancelled = true }
        XCTAssertTrue(acts(ListenGate.decide(heard("open my mail"), takenOut)))
        XCTAssertTrue(acts(ListenGate.decide(heard("Not in this screen, the other screen open right.", continues: true), takenOut)))
        // 26 Dec: a few of the film's words leaked through and went to the running task.
        XCTAssertTrue(asks(ListenGate.decide(heard("sukh le.", continues: true), takenOut)))
        XCTAssertTrue(asks(ListenGate.decide(heard("Stop say thanks. Say.", continues: true), takenOut)))
    }

    func testACallIsAskedAboutEvenInTheOwnersVoice() {
        let call = scene { $0.onCall = true }
        XCTAssertTrue(asks(ListenGate.decide(heard("can you send me the file by tonight", voice: .owner), call)))
        XCTAssertTrue(asks(ListenGate.decide(heard("open the deck"), call)))
        XCTAssertTrue(acts(ListenGate.decide(heard("Murmur, open the deck", voice: .owner), call)))
    }

    func testWhileMurmurListensToTheMac() {
        let note = scene { $0.hearingMac = true; $0.macPlaying = true; $0.working = true }
        XCTAssertTrue(ignores(ListenGate.decide(heard("call me back tonight"), note)))
        XCTAssertTrue(ignores(ListenGate.decide(heard("wait", kind: .stop), note)))
        XCTAssertTrue(acts(ListenGate.decide(heard("stop", voice: .owner, kind: .stop), note)))
        XCTAssertTrue(acts(ListenGate.decide(heard("Murmur, stop", kind: .stop), note)))
        // The recording can say the name too: only a stop is taken from a voice Murmur can't place.
        XCTAssertTrue(ignores(ListenGate.decide(heard("Murmur, send him the photos"), note)))
        XCTAssertTrue(acts(ListenGate.decide(heard("Murmur, send him the photos", voice: .owner), note)))
        // On headphones the microphone doesn't hear the recording: the usual rules.
        XCTAssertTrue(acts(ListenGate.decide(heard("stop", kind: .stop), scene { $0.hearingMac = true })))
        XCTAssertTrue(acts(ListenGate.decide(heard("Murmur, open my mail"), scene { $0.hearingMac = true })))
        // Its sound is out of the microphone: a stop left in it is the user's.
        XCTAssertTrue(acts(ListenGate.decide(heard("stop", kind: .stop), scene { $0.hearingMac = true; $0.echoCancelled = true })))
    }

    // MARK: when the model doesn't answer

    func testNoAnswerNeverLosesACommandOnAQuietDesk() {
        XCTAssertTrue(ListenGate.unanswered(heard("I think that's the one"), scene()))
        XCTAssertTrue(ListenGate.unanswered(heard("open the deck", voice: .owner), scene { $0.onCall = true }))
        XCTAssertFalse(ListenGate.unanswered(heard("open the door"), scene { $0.macPlaying = true }))
        XCTAssertFalse(ListenGate.unanswered(heard("it was a long night", voice: .owner), scene { $0.noisy = true }))
        XCTAssertTrue(ListenGate.judgeUser(heard("weather"), scene()).contains("Nothing else is playing"))
    }

    func testTheQuestionForTheModel() {
        let film = scene { $0.macPlaying = true; $0.working = true; $0.task = "open my portfolio in Safari"; $0.frontApp = "Safari" }
        let asked = ListenGate.judgeUser(heard("We both have a car."), film)
        XCTAssertTrue(asked.contains("Sentence heard: \"We both have a car.\""))
        XCTAssertTrue(asked.contains("playing sound"))
        XCTAssertTrue(asked.contains("Murmur is working on: \"open my portfolio in Safari\""))
        XCTAssertTrue(asked.contains("App in front: Safari."))
        let waiting = scene { $0.working = true; $0.asked = "Which account?"; $0.task = "sign in" }
        XCTAssertTrue(ListenGate.judgeUser(heard("the second", voice: .owner, kind: .reply), waiting).contains("waiting for the user's answer to: \"Which account?\""))
        XCTAssertEqual(ListenGate.judgeOptions, ["murmur", "other"])
    }

    func testTheBudget() {
        var budget = ListenBudget()
        let now = Date()
        for i in 0..<ListenBudget.asksAMinute { XCTAssertTrue(budget.mayAsk(now.addingTimeInterval(Double(i)))) }
        XCTAssertFalse(budget.mayAsk(now.addingTimeInterval(10)))
        XCTAssertTrue(budget.mayAsk(now.addingTimeInterval(61)))
        XCTAssertFalse(budget.noisy(now))
        for i in 0..<ListenBudget.noisyAt { budget.ignored(now.addingTimeInterval(Double(i))) }
        XCTAssertTrue(budget.noisy(now.addingTimeInterval(5)))
        XCTAssertFalse(budget.noisy(now.addingTimeInterval(120)))
    }

    // MARK: voices

    private func print(_ seed: Int, _ wobble: Float = 0) -> [Float] {
        (0..<64).map { i in
            let base = sin(Float(i * (seed + 3)) * 0.37) + cos(Float(i + seed * 11) * 0.11)
            return base + wobble * sin(Float(i * 7 + seed) * 1.3)
        }
    }

    func testAVoiceIsLearnedAndMatched() {
        var voices = KnownVoices()
        XCTAssertEqual(voices.match(print(1), seconds: 3).who, .unsure)  // nobody known yet
        for i in 0..<5 { XCTAssertTrue(voices.learn("You", isOwner: true, print: print(1, Float(i) * 0.05), seconds: 3)) }
        XCTAssertTrue(voices.ownerIsKnown)
        XCTAssertEqual(voices.match(print(1, 0.1), seconds: 3).who, .owner)
        let stranger = voices.match(print(9), seconds: 3)
        XCTAssertLessThan(stranger.alike ?? 1, KnownVoices.different)
        XCTAssertEqual(stranger.who, .other)
        // Too little said to rule anyone out.
        XCTAssertEqual(voices.match(print(9), seconds: 0.8).who, .unsure)
        voices.learn("Papa", isOwner: false, print: print(9), seconds: 6)
        XCTAssertEqual(voices.match(print(9, 0.1), seconds: 3).who, .known("Papa"))
        voices.forget("papa")
        XCTAssertEqual(voices.others.count, 0)
        XCTAssertNotNil(voices.owner)
    }

    func testAnUnsettledOwnerRulesNobodyOut() {
        var voices = KnownVoices()
        voices.learn("You", isOwner: true, print: print(1), seconds: 2)
        XCTAssertFalse(voices.ownerIsKnown)
        XCTAssertEqual(voices.match(print(9), seconds: 4).who, .unsure)
        XCTAssertEqual(voices.match(print(1), seconds: 4).who, .owner)
    }

    func testSomeoneElseAtTheKeyboardDoesntShiftTheVoice() {
        var voices = KnownVoices()
        for _ in 0..<4 { voices.learn("You", isOwner: true, print: print(1), seconds: 3) }
        let before = voices.owner?.print
        XCTAssertFalse(voices.learn("You", isOwner: true, print: print(9), seconds: 3))
        XCTAssertEqual(voices.owner?.print, before)
        XCTAssertFalse(voices.learn("You", isOwner: true, print: [], seconds: 3))
    }

    func testVoicesAreKeptOnDisk() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("voices-\(UUID().uuidString)/live-voices.json")
        var voices = KnownVoices()
        voices.learn("You", isOwner: true, print: print(1), seconds: 3)
        voices.save(url)
        XCTAssertEqual(KnownVoices.load(url), voices)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        XCTAssertEqual(KnownVoices.load(url.appendingPathExtension("missing")), KnownVoices())
    }

    // MARK: the sound of one sentence

    private func pcm(_ seconds: Double, level: Int16) -> Data {
        var data = Data()
        for i in 0..<Int(seconds * 16_000) {
            let v = i % 2 == 0 ? level : -level
            withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    func testASentenceIsCutOutOfWhatWasSent() {
        var audio = HeardAudio()
        audio.append(pcm(2, level: 0))
        audio.append(pcm(3, level: 8000))
        audio.append(pcm(1, level: 0))
        let cut = audio.cut(from: 2, to: 5)
        XCTAssertEqual(cut?.count, Int(3.3 * 16_000))
        XCTAssertEqual(HeardAudio.speechSeconds(cut ?? []), 3, accuracy: 0.1)
        XCTAssertNil(audio.cut(from: 5.9, to: 6))  // too short to tell a voice by
        XCTAssertEqual(audio.last(1)?.count, 16_000)
    }

    func testOnlyTheLastHalfMinuteIsKept() {
        var audio = HeardAudio()
        for _ in 0..<40 { audio.append(pcm(1, level: 100)) }
        XCTAssertEqual(audio.sent, 40 * 16_000)
        XCTAssertNil(audio.cut(from: 1, to: 4))  // long gone
        XCTAssertEqual(audio.cut(from: 36, to: 39)?.count, Int(3.3 * 16_000))
        XCTAssertEqual(audio.cut(from: 20, to: 39.85)?.count, 12 * 16_000)  // no more than 12 seconds of it
        audio.restart()
        XCTAssertEqual(audio.sent, 0)
    }

    func testSarvamsTimes() {
        let times = SarvamRealtime.times(#"{"event":"transcript.final","utterance_idx":2,"text":"open it","speech_start_s":4.2,"speech_end_s":6.05}"#)
        XCTAssertEqual(times?.start ?? 0, 4.2, accuracy: 0.001)
        XCTAssertEqual(times?.end ?? 0, 6.05, accuracy: 0.001)
        XCTAssertNil(SarvamRealtime.times(#"{"event":"transcript.final","utterance_idx":2,"text":"open it"}"#))
        XCTAssertNil(SarvamRealtime.times(#"{"event":"transcript.partial","utterance_idx":2,"text":"open","speech_start_s":4.2,"speech_end_s":5}"#))
    }

    func testWithin() async {
        let quick = await ListenGate.within(2) { 7 }
        XCTAssertEqual(quick, 7)
        let slow: Int? = await ListenGate.within(0.05) {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            return 7
        }
        XCTAssertNil(slow)
    }
}
