import XCTest
@testable import MurmurScreenAgent

final class TaskConductorTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    func testFirstSentenceStartsATask() {
        var c = TaskConductor()
        let p = c.plan("Open the Sudoku Clan website", now: t0)
        XCTAssertFalse(p.isFollowUp)
        XCTAssertEqual(p.brief, "Open the Sudoku Clan website")
        XCTAssertEqual(c.tasks.count, 1)
    }

    /// 21 Dec: "Click play for free" ran as its own task on the small model, knowing nothing of the Sudoku site.
    func testNextStepContinuesTheTaskAndCarriesContext() {
        var c = TaskConductor()
        let first = c.plan("Open the Sudoku Clan website and solve the puzzle", now: t0)
        XCTAssertEqual(first.tier, .heavy)
        c.finish(first.taskID, status: .done, message: "Opened the site.", now: t0 + 20)
        let next = c.plan("Click play for free", now: t0 + 30)
        XCTAssertTrue(next.isFollowUp)
        XCTAssertEqual(next.taskID, first.taskID)
        XCTAssertEqual(next.tier, .heavy, "a follow-up never drops below the task's size")
        XCTAssertTrue(next.brief.contains("Open the Sudoku Clan website"))
        XCTAssertTrue(next.brief.contains("Click play for free"))
        XCTAssertTrue(next.brief.contains("speech recognition"))
        XCTAssertEqual(c.tasks.count, 1)
    }

    func testReplyToQuestionContinues() {
        var c = TaskConductor()
        let p = c.plan("Book a table for tonight", now: t0)
        c.finish(p.taskID, status: .done, message: "Which restaurant do you want?", now: t0 + 10)
        XCTAssertEqual(c.tasks[0].status, .waiting)
        let reply = c.plan("The Italian place near the office, for four people at eight", now: t0 + 20)
        XCTAssertTrue(reply.isFollowUp)
        XCTAssertTrue(reply.brief.contains("Which restaurant do you want?"))
        XCTAssertTrue(reply.brief.contains("last asked"))
    }

    func testLongUnrelatedRequestIsANewTask() {
        var c = TaskConductor()
        let p = c.plan("Open the Sudoku Clan website", now: t0)
        c.finish(p.taskID, status: .done, message: "Done.", now: t0 + 10)
        let other = c.plan("Summarise my unread emails from this morning and draft replies to the urgent ones", now: t0 + 20)
        XCTAssertFalse(other.isFollowUp)
        XCTAssertNotEqual(other.taskID, p.taskID)
        XCTAssertEqual(c.tasks.count, 2)
    }

    /// 21 Dec: this started a new task that knew nothing of the Sudoku and said it could see no boxes.
    func testQuestionAboutTheTaskContinues() {
        var c = TaskConductor()
        let p = c.plan("Solve the Sudoku on screen", now: t0)
        let q = c.plan("How much time will you take? Can you start by solving one box at a time?", now: t0 + 20)
        XCTAssertTrue(q.isFollowUp)
        XCTAssertEqual(q.taskID, p.taskID)
        c.finish(p.taskID, status: .done, message: "Solved row one.", now: t0 + 40)
        XCTAssertTrue(c.plan("How long for the rest?", now: t0 + 50).isFollowUp)
    }

    func testOldTaskIsNotInHand() {
        var c = TaskConductor()
        let p = c.plan("Open the Sudoku Clan website", now: t0)
        c.finish(p.taskID, status: .done, message: "Done.", now: t0 + 10)
        let later = c.plan("Click play", now: t0 + 600)
        XCTAssertFalse(later.isFollowUp)
        XCTAssertEqual(later.brief, "Click play")
    }

    func testTierOnlyGoesUp() {
        var c = TaskConductor()
        let p = c.plan("Open Chrome", now: t0)
        XCTAssertEqual(p.tier, .quick)
        c.raise(p.taskID, to: .heavy)
        let next = c.plan("and open the first link", now: t0 + 5)
        XCTAssertEqual(next.tier, .heavy)
        c.raise(p.taskID, to: .quick)
        XCTAssertEqual(c.tasks[0].tier, .heavy)
    }

    func testCorrectionStaysWithTheTask() {
        var c = TaskConductor()
        let p = c.plan("Search for blue running shoes under five thousand rupees", now: t0)
        c.finish(p.taskID, status: .done, message: "Showing results.", now: t0 + 10)
        let fix = c.plan("No, I meant red ones", now: t0 + 15)
        XCTAssertTrue(fix.isFollowUp)
        XCTAssertEqual(fix.taskID, p.taskID)
    }

    func testClearStartsClean() {
        var c = TaskConductor()
        _ = c.plan("Open the Sudoku Clan website", now: t0)
        c.clear()
        XCTAssertFalse(c.plan("Click play", now: t0 + 5).isFollowUp)
    }

    func testKeepsOnlyTheLastFew() {
        var c = TaskConductor()
        c.keep = 3
        for i in 0..<5 {
            let p = c.plan("Summarise report number \(i) and send my notes about it to the whole team please", now: t0 + Double(i * 400))
            c.finish(p.taskID, status: .done, message: "Done.", now: t0 + Double(i * 400 + 5))
        }
        XCTAssertEqual(c.tasks.count, 3)
    }
}

final class LoopGuardTests: XCTestCase {
    /// 21 Dec: `inspect 0 0 1280 831` 45 times in 45 seconds on a text-only model.
    func testBlindInspectIsNudgedThenStopped() {
        var g = LoopGuard()
        XCTAssertEqual(g.record("inspect 0 0 1280 831", textOnly: true), .fine)
        guard case .nudge(let message) = g.record("inspect 0 0 1280 831", textOnly: true) else { return XCTFail("no nudge") }
        XCTAssertTrue(message.contains("not sent pictures"))
        XCTAssertEqual(g.record("inspect 0 0 1280 831", textOnly: true), .fine)
        guard case .stop = g.record("inspect 0 0 1280 831", textOnly: true) else { return XCTFail("no stop") }
    }

    func testSameClickThreeTimesIsNudgedOnce() {
        var g = LoopGuard()
        XCTAssertEqual(g.record("click #4", textOnly: false), .fine)
        XCTAssertEqual(g.record("click  #4", textOnly: false), .fine)
        guard case .nudge = g.record("Click #4", textOnly: false) else { return XCTFail("no nudge") }
        XCTAssertEqual(g.record("click #4", textOnly: false), .fine, "one nudge per step, then it goes on to a stop")
    }

    func testDifferentStepsAndBookkeepingAreFine() {
        var g = LoopGuard()
        for line in ["click #1", "type hello", "say \"hi\"", "click #2", "note x", "press enter", "click #3"] {
            XCTAssertEqual(g.record(line, textOnly: true), .fine)
        }
    }

    func testProgressResetsTheCount() {
        var g = LoopGuard()
        _ = g.record("click #4", textOnly: false)
        _ = g.record("click #4", textOnly: false)
        g.progressed()
        XCTAssertEqual(g.record("click #4", textOnly: false), .fine)
        XCTAssertEqual(g.record("click #4", textOnly: false), .fine)
    }
}
