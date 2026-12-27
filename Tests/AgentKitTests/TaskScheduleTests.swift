import XCTest
@testable import AgentKit

final class TaskScheduleTests: XCTestCase {
    var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        return c
    }()
    lazy var f: DateFormatter = {
        let f = DateFormatter()
        f.calendar = cal
        f.timeZone = cal.timeZone
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    func testWhenItRuns() {
        let now = f.date(from: "2026-12-22 13:20")!  // a Tuesday
        XCTAssertEqual(ScheduleTime.first(inMinutes: 2, at: nil, repeats: .none, now: now, calendar: cal), now.addingTimeInterval(120))
        XCTAssertEqual(f.string(from: ScheduleTime.first(inMinutes: nil, at: "6:30 pm", repeats: .none, now: now, calendar: cal)!), "2026-12-22 18:30")
        XCTAssertEqual(f.string(from: ScheduleTime.first(inMinutes: nil, at: "09:00", repeats: .daily, now: now, calendar: cal)!), "2026-12-23 09:00")
        let saturday = f.date(from: "2026-12-26 13:00")!
        XCTAssertEqual(f.string(from: ScheduleTime.first(inMinutes: nil, at: "9am", repeats: .weekdays, now: saturday, calendar: cal)!), "2026-12-28 09:00")
        XCTAssertNil(ScheduleTime.first(inMinutes: nil, at: "soon", repeats: .none, now: now, calendar: cal))
        let old = f.date(from: "2026-12-20 09:00")!
        XCTAssertEqual(f.string(from: ScheduleTime.next(after: old, repeats: .daily, now: now, calendar: cal)!), "2026-12-23 09:00")
    }

    func testQueueRunsDueJobsInOrderAndKeepsRepeats() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sched-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let now = f.date(from: "2026-12-22 13:20")!
        let s = TaskSchedule(file: url)
        s.add(ScheduledJob(request: "Open Sudoku Clan and start a solo game", kind: .task, runAt: now.addingTimeInterval(120)))
        s.add(ScheduledJob(request: "Drink water", kind: .remind, runAt: now.addingTimeInterval(60)))
        s.add(ScheduledJob(request: "Check my email", kind: .task, runAt: f.date(from: "2026-12-22 09:00")!, repeats: .daily))
        XCTAssertEqual(TaskSchedule(file: url).jobs.count, 3, "kept across restarts")
        let r = s.takeDue(now: now.addingTimeInterval(90), calendar: cal)
        XCTAssertEqual(r.due.map(\.request), ["Check my email", "Drink water"])
        XCTAssertEqual(s.jobs.count, 2)
        XCTAssertEqual(s.cancel("sudoku").count, 1)
        s.add(ScheduledJob(request: "Old thing", kind: .task, runAt: now.addingTimeInterval(-7 * 3600)))
        XCTAssertEqual(s.takeDue(now: now, calendar: cal).missed.map(\.request), ["Old thing"])
        XCTAssertEqual(s.cancel("all").count, 1)
        XCTAssertEqual(s.summary(), "Nothing is scheduled.")
    }

    /// Where a task runs and what it may do without asking are kept with it, changed in place, and a schedule file
    /// from before either existed still loads.
    func testWhereATaskRunsIsKept() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sched-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let now = f.date(from: "2026-12-27 08:00")!
        let s = TaskSchedule(file: url)
        let web = s.add(ScheduledJob(request: "Check flight prices to Raipur", kind: .task, runAt: now.addingTimeInterval(3600),
                                     repeats: .daily, runsIn: "background"))!
        let screen = s.add(ScheduledJob(request: "Open my calendar", kind: .task, runAt: now.addingTimeInterval(60)))!
        let nudge = s.add(ScheduledJob(request: "Stretch", kind: .remind, runAt: now.addingTimeInterval(30), runsIn: "background"))!
        XCTAssertTrue(web.inBackground)
        XCTAssertFalse(screen.inBackground)
        XCTAssertFalse(nudge.inBackground, "a reminder only reminds")
        XCTAssertTrue(s.summary(now: now, calendar: cal).contains("repeats daily, in the background: Check flight prices"))
        XCTAssertEqual(s.update(screen.id) { $0.runsIn = "background" }?.inBackground, true)
        s.update(web.id) { $0.allowed = ["sending"] }
        XCTAssertNil(s.update("nope") { $0.runsIn = nil })
        let again = TaskSchedule(file: url)
        XCTAssertEqual(again.jobs.first { $0.id == web.id }?.allowed, ["sending"])
        XCTAssertEqual(again.jobs.filter(\.inBackground).count, 2)
        XCTAssertEqual(again.jobs.map(\.id), s.jobs.map(\.id), "still soonest first")

        // A file an earlier Murmur wrote (no runsIn, no allowed), and one a later Murmur might (a place this one doesn't know).
        let old = """
            [{"id":"abc123","request":"Check my email","kind":"task","runAt":"2026-12-28T03:30:00Z","repeats":"daily","created":"2026-12-22T07:50:00Z"},
             {"id":"def456","request":"Water the plants","kind":"task","runAt":"2026-12-28T04:30:00Z","repeats":"none","created":"2026-12-22T07:50:00Z","runsIn":"somewhere new"}]
            """
        try old.write(to: url, atomically: true, encoding: .utf8)
        let loaded = TaskSchedule(file: url)
        XCTAssertEqual(loaded.jobs.map(\.id), ["abc123", "def456"])
        XCTAssertEqual(loaded.jobs.map(\.inBackground), [false, false])
    }
}
