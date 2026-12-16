import Foundation
import Testing
@testable import AgentKit

/// The session's thread: what each command did, made and failed at, handed to the next one wherever it's said.
/// 15 Dec: six commands on one job (screenshot an email, post it on LinkedIn), each starting over, because the next
/// command was told almost nothing of the one before, and nothing at all after a tab switch.
struct SessionThreadTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let shotResult = "Saved a screenshot of Google Chrome's window “You're in!” to /Users/shubhamagr/Desktop/"
        + "Murmur Screenshot 2026-12-15 at 20.11.19.png (2744×1722). 1 place covered on it."
    private var plan: [TaskResume.Step] {
        [.init(text: "Post drafted in LinkedIn compose box", done: true),
         .init(text: "Attach the screenshot to the LinkedIn post", done: false)]
    }

    @Test func whatIsAStep() {
        #expect(SessionThread.step(tool: "read_screen", args: [:], result: "App: Chrome …") == nil)
        #expect(SessionThread.step(tool: "look", args: [:], result: "Couldn't take a screenshot (no window).")?.failed == true)
        let shot = SessionThread.step(tool: "screenshot", args: ["of": "window"], result: shotResult)
        #expect(shot?.failed == false)
        #expect(shot?.what == "of: window")
        let attach = SessionThread.step(tool: "attach_file", args: ["path": "/a/b.png", "button": "Media", "way": ""],
                                        result: "Clicked pop-up \"Media\". No file chooser opened after it. Nothing was attached.")
        #expect(attach?.failed == true)
        #expect(attach?.what == "path: /a/b.png, button: Media")
        #expect(SessionThread.step(tool: "browser_click", args: ["text": "Start a post"],
                                   result: "Clicked button.\nNothing changed: the page is still “Feed”")?.failed == true)
    }

    @Test func filesItMade() {
        let files = SessionThread.files(in: [shotResult, "Exit status 0. ⏎ Output: ⏎ -rw-r--r-- /Users/x/Desktop/old.png",
                                             "Wrote the notes to ~/Documents/Trip plan.md."])
        #expect(files == ["/Users/shubhamagr/Desktop/Murmur Screenshot 2026-12-15 at 20.11.19.png", "~/Documents/Trip plan.md"])
    }

    @Test func howItEnded() {
        func ending(_ answer: String?, plan: [TaskResume.Step] = [], stopped: Bool = false, ranOut: Bool = false,
                    failed: Bool = false) -> SessionThread.Ending {
            SessionThread.ending(stoppedByUser: stopped, ranOut: ranOut, answer: answer, plan: plan, lastActionFailed: failed)
        }
        #expect(ending(nil, stopped: true, ranOut: true) == .stopped)
        #expect(ending(nil, ranOut: true) == .ranOut)
        #expect(ending("Here's where it is.", plan: plan) == .unfinished)
        #expect(ending("I haven't posted yet. I couldn't get it attached.") == .unfinished)
        #expect(ending("Which resume do you mean?") == .asked)
        #expect(ending("Posted it.") == .finished)
        #expect(ending(nil, failed: true) == .unfinished)
    }

    @Test func oneSessionUntilALongGap() {
        func episode(_ minutes: Double) -> SessionThread.Episode {
            .init(request: "r", at: t0.addingTimeInterval(minutes * 60), app: "", window: "", steps: [], ending: .finished)
        }
        // Commands half an hour apart are one session an hour on; forty quiet minutes end it.
        #expect(SessionThread.live([episode(0), episode(30)], now: t0.addingTimeInterval(60 * 60)).count == 2)
        #expect(SessionThread.live([episode(0), episode(30)], now: t0.addingTimeInterval(71 * 60)).isEmpty)
        // A gap in the middle: only what came after it.
        #expect(SessionThread.live([episode(0), episode(50), episode(60)], now: t0.addingTimeInterval(65 * 60)).count == 2)
    }

    @Test func theNextCommandIsToldWhatHappened() throws {
        let attach = try #require(SessionThread.step(tool: "attach_file", args: ["path": "/a/b.png", "button": "Media"],
            result: "Clicked pop-up \"Media\". No file chooser opened after it. Nothing was attached."))
        let shot = try #require(SessionThread.step(tool: "screenshot", args: ["of": "window"], result: shotResult))
        let job = SessionThread.Episode(
            request: "Screenshot this email and draft a LinkedIn post with the image.", at: t0, app: "Google Chrome",
            window: "You're in! - Gmail", steps: [shot, attach], plan: plan, files: SessionThread.files(in: [shotResult]),
            answer: "The post text is in, but I couldn't attach the screenshot.", ending: .unfinished)
        // Said in another window since (the tab changed), with a quick question in between.
        let aside = SessionThread.Episode(request: "what time is it", at: t0.addingTimeInterval(60), app: "Google Chrome",
                                          window: "Feed | LinkedIn", steps: [], answer: "8 pm", ending: .finished)
        let text = try #require(SessionThread.context([job, aside], now: t0.addingTimeInterval(120)))
        #expect(text.contains("FAILED attach_file(path: /a/b.png, button: Media)"))
        #expect(text.contains("Files it made: /Users/shubhamagr/Desktop/Murmur Screenshot 2026-12-15 at 20.11.19.png"))
        #expect(text.contains("[x] Post drafted in LinkedIn compose box · [ ] Attach the screenshot to the LinkedIn post"))
        #expect(text.contains("It ended NOT finished"))
        // The unfinished job's next step is said last, and a question asked since doesn't close it.
        #expect(text.hasSuffix("go on from the first open step: “Attach the screenshot to the LinkedIn post”."))
        #expect(SessionThread.context([], now: t0) == nil)
    }

    @Test func aSmallModelGetsLess() throws {
        let steps = (0..<20).map { SessionThread.Step(tool: "click", what: "id: \($0)", result: "Clicked button \($0).", failed: $0 == 3) }
        let episodes = (0..<6).map { index in
            SessionThread.Episode(request: "request \(index) " + String(repeating: "x", count: 200),
                                  at: t0.addingTimeInterval(Double(index) * 60), app: "App", window: "W", steps: steps,
                                  plan: index == 5 ? plan : [], ending: index == 5 ? .ranOut : .finished)
        }
        let text = try #require(SessionThread.context(episodes, now: t0.addingTimeInterval(400), limit: 2600))
        #expect(text.count < 2900)
        #expect(text.contains("request 5"))
        #expect(!text.contains("request 0"))
        // Its failure is kept among twenty steps.
        #expect(text.contains("FAILED click(id: 3)"))
    }

    /// After a question, a request of its own isn't taken as the answer; a reply about what was asked is.
    @Test func aNewRequestIsNotAnAnswer() {
        let asked = "Do you want me to keep clicking OK through the prompts, or stop here?"
        #expect(TaskResume.isNewRequest("click the Refresh totals button on this page", question: asked))
        #expect(TaskResume.isNewRequest("open TextEdit and write a shopping list", question: asked))
        #expect(!TaskResume.isNewRequest("yes", question: asked))
        #expect(!TaskResume.isNewRequest("click OK", question: asked))
        #expect(!TaskResume.isNewRequest("click OK and keep going through the prompts", question: asked))
        #expect(!TaskResume.isNewRequest("stop here and tell me what it says", question: asked))
    }
}
