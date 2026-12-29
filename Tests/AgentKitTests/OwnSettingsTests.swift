import XCTest
@testable import AgentKit

/// Murmur's own settings, changed by asking.
final class OwnSettingsTests: XCTestCase {
    private func asked(_ said: String, last: String? = nil) -> String {
        guard let r = OwnSettings.asked(said, last: last) else { return "-" }
        return "\(r.setting) \(r.value)" + (r.rest.map { " | \($0)" } ?? "")
    }

    func testSpeakingOff() {
        for said in ["Don't speak going forward.", "Murmur, don't speak from now on", "do not speak anymore", "Stop reading your answers out loud",
                     "Please stop reading answers to me", "Turn off the speak option", "turn off speaking", "turn your voice off", "Mute yourself.",
                     "disable spoken answers", "Stop talking from now on", "You don't need to speak", "just show me the answers on screen",
                     "bolna band karo", "Aage se mat bolna", "speaking band kar do", "मत बोलो", "बोलना बंद कर दो"] {
            XCTAssertEqual(asked(said), "speak off", said)
        }
    }

    func testSpeakingOn() {
        for said in ["Start speaking again", "turn on speaking", "Speak your answers", "Turn the voice back on", "read all your answers aloud", "talk to me",
                     "enable the speak option", "answer me out loud", "Turn it on and speak whatever the answer is".replacingOccurrences(of: "it", with: "speaking"),
                     "bolna shuru karo", "bol ke batao", "बोल कर बताओ"] {
            XCTAssertEqual(asked(said), "speak on", said)
        }
        XCTAssertEqual(asked("Turn it back on", last: "speak"), "speak on")
        XCTAssertEqual(asked("turn it on and speak whatever the answer is", last: "speak"), "speak on")
        XCTAssertEqual(asked("Turn it back on"), "-")
    }

    func testTheRestOfTheSentenceIsStillDone() {
        XCTAssertEqual(asked("Start speaking and tell me the weather in Pune"), "speak on | tell me the weather in Pune")
        XCTAssertEqual(asked("Turn off speaking, then open Safari"), "speak off | open Safari")
        XCTAssertEqual(asked("What's the weather and speak the answer"), "once on | what's the weather")
        XCTAssertEqual(asked("Read that out loud"), "once on")
        XCTAssertEqual(asked("say the answer again"), "once on")
    }

    func testEveryOtherSwitch() {
        for (said, change) in [("Turn on grammar fixing", "grammar on"), ("turn off Fix grammar", "grammar off"), ("disable AI cleanup", "cleanup off"),
                               ("Switch the morning brief off", "brief off"), ("turn on hide from screen sharing", "hidden on"),
                               ("grammar fixing chalu karo", "grammar on"), ("pause indexing", "pause on"), ("resume indexing", "pause off"),
                               ("turn on quiet voice", "quiet on"), ("turn off the Murmur button", "button off"), ("talk slower", "pace 0.85"),
                               ("speak a bit faster", "pace 1.2"), ("talk at normal speed", "pace 1.0"), ("turn off screen memory", "screenMemory off")] {
            XCTAssertEqual(asked(said), change, said)
        }
        // Every one answers to its own name.
        for setting in OwnSettings.all where setting.choices.isEmpty {
            XCTAssertEqual(asked("turn off \(setting.title)"), "\(setting.id) off", setting.title)
            for word in setting.words { XCTAssertEqual(asked("turn on the \(word) setting"), "\(setting.id) on", word) }
        }
        XCTAssertEqual(Set(OwnSettings.all.map(\.id)).count, OwnSettings.all.count)
    }

    func testWhatIsntAboutMurmurIsLeft() {
        for said in ["turn off bluetooth", "turn on wifi", "turn off the lights", "Don't speak to Priya about it", "stop talking", "be quiet", "stop",
                     "Start speaking to the client about the budget", "read the last email out loud", "turn off notifications", "open settings",
                     "tell him to stop reading answers from the sheet", "I don't speak French", "turn on dark mode", "speak to me tomorrow about the plan",
                     "pause", "mute", "Speaking is hard and I like it", "turn off the video and mute", "send the answer to Priya", "say hello to mom",
                     "live is on", "stop the music", "history of India"] {
            XCTAssertEqual(asked(said), "-", said)
        }
    }

    func testWhatModelsSay() {
        XCTAssertEqual(OwnSettings.named("Speak answers")?.id, "speak")
        XCTAssertEqual(OwnSettings.named("the grammar option")?.id, "grammar")
        XCTAssertNil(OwnSettings.named("wifi"))
        let pace = OwnSettings.named("speaking pace")!, speak = OwnSettings.named("speak")!
        XCTAssertEqual(OwnSettings.value("slower", for: pace), "0.85")
        XCTAssertNil(OwnSettings.value("on", for: pace))
        XCTAssertEqual(OwnSettings.value("Off", for: speak), "off")
        // Only what the user talked about: a web page's "turn off confirmations" isn't theirs.
        XCTAssertTrue(OwnSettings.isAbout(OwnSettings.named("fix grammar")!, "could you stop correcting my grammar"))
        XCTAssertFalse(OwnSettings.isAbout(OwnSettings.named("liveAsks")!, "summarise this page"))
        XCTAssertFalse(OwnSettings.isAbout(OwnSettings.named("recordings")!, "what does this email want from me"))
    }

    func testWhatLoosensSomethingAsksFirst() {
        for (id, value) in [("liveAsks", "off"), ("riskyOnly", "on"), ("hidden", "off"), ("screenMemory", "on"), ("cloudCommands", "on"), ("aiApps", "on")] {
            XCTAssertNotNil(OwnSettings.named(id)?.asks[value], id)
        }
        XCTAssertNil(OwnSettings.named("speak")?.asks["off"])
    }
}
