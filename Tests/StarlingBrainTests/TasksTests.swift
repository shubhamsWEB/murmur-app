// Tests for Tasks/Tasks.swift, the port of starling/tasks/__init__.py (Starling @ e369e3e, MIT): the recorded scripts
// (docs/starling-port/recorders/tasks.py: every call's answer and the tables after) and the Python's own tests
// (tests/test_safety_tasks_capture.py, test_task_queries.py, test_data_dir.py).

import Foundation
import XCTest
@testable import StarlingBrain

final class TasksTests: XCTestCase {
    func enc(_ t: TasksTask?) -> STPyJSON {
        guard let t else { return .null }
        return ["id": .int(t.id), "title": .string(t.title), "status": .string(t.status)]
    }

    func call(_ s: TaskStore, _ step: [STPyJSON]) throws -> STPyJSON {
        let fn = step[0].string!
        let a = Array(step.dropFirst())
        switch fn {
        case "add": return enc(try s.add(a[0].string!, activate: a.count > 1 ? a[1].bool! : false))
        case "activate": return enc(try s.activate(a[0].int!))
        case "done": return enc(try s.done(a[0].int!))
        case "get": return enc(try s.get(a[0].int!))
        case "active": return enc(try s.active())
        case "list": return .array(try s.list(a.first?.string).map(enc))
        case "recent": return .array(try s.recent(a[0].int!).map(enc))
        case "note_targets_since":
            return .array(try s.noteTargetsSince(a[0].int!).map { .array([.int($0.0), $0.1.map { .int($0) } ?? .null]) })
        case "note": try s.note(a[0].string!); return .null
        case "note_for": try s.noteFor(a[0].int, a[1].string!); return .null
        case "notes":
            let id = a.first.flatMap { $0.int }
            return .array(try s.notes(id, limit: a.count > 1 ? a[1].int! : 10).map { .string($0) })
        case "log": try s.log(a[0].string!, a[1].string!, a[2].int); return .null
        case "summary": return .string(try s.summary())
        default: XCTFail(fn); return .null
        }
    }

    func testFixture() throws {
        let f = try FoundationsFixtures.load("tasks")
        XCTAssertEqual(f["schema"]!.string!, STTasks.schema)
        for c in f["cases"]!.array! {
            let name = "\(c["name"]!.string!) (\(c["where"]!.string!))"
            let dir = try FoundationsFixtures.tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let path = c["where"]!.string! == "memory" ? ":memory:" : dir.path + "/sub/tasks.sqlite"
            let s = try TaskStore(path, session: c["session"]!.string!)
            for step in c["steps"]!.array! {
                let args = step["call"]!.array!
                XCTAssertEqual(try call(s, args), step["out"]!, "\(name): \(STPy.jsonDumps(.array(args)))")
            }
            let tables = c["tables"]!
            func rows(_ sql: String) throws -> STPyJSON {
                .array(try s.db.query(sql).map { r in
                    .array(r.map { v -> STPyJSON in
                        switch v {
                        case .null: return .null
                        case .int(let i): return .int(i)
                        case .real(let d): return .float(d)
                        case .text(let t): return .string(t)
                        }
                    })
                })
            }
            XCTAssertEqual(try rows("SELECT id, title, status FROM tasks ORDER BY id"), tables["tasks"]!, name)
            XCTAssertEqual(try rows("SELECT id, task_id, text FROM notes ORDER BY id"), tables["notes"]!, name)
            XCTAssertEqual(try rows("SELECT id, task_id, session, kind, text FROM history ORDER BY id"), tables["history"]!,
                           name)
            s.close()
        }
    }

    // tests/test_safety_tasks_capture.py

    func testTaskStore() throws {
        let dir = try FoundationsFixtures.tempDir()
        let s = try TaskStore(dir.path + "/t.sqlite")
        let a = try s.add("first")
        let b = try s.add("second")
        XCTAssertEqual(a.status, "active")
        XCTAssertEqual(b.status, "queued")
        try s.activate(b.id)
        XCTAssertEqual(try s.active()?.id, b.id)
        XCTAssertEqual(try s.get(a.id)?.status, "queued")
        try s.note("remember x")
        XCTAssertEqual(try s.notes(b.id), ["remember x"])
        try s.done(b.id)
        XCTAssertTrue(try s.summary().contains("#1"))
        XCTAssertFalse(try s.summary().contains("#2"))
        XCTAssertNil(try s.activate(99))
    }

    // tests/test_task_queries.py

    func testSessionNotesSkipUnrelatedTasks() throws {
        let store = try TaskStore()
        defer { store.close() }
        let first = try store.add("first")
        let second = try store.add("second")
        try store.noteFor(first.id, "first")
        for i in 0..<2000 { try store.noteFor(second.id, String(i)) }
        try store.noteFor(nil, "unassigned")
        // Interrupt a full scan well before it can visit all 2,000 unrelated rows: the index is used.
        store.db.setProgressHandler(1000) { _ in 1 }
        XCTAssertEqual(try store.notes(first.id), ["first"])
        XCTAssertEqual(try store.notes(second.id), (1990..<2000).map(String.init))
        XCTAssertEqual(try store.notes(second.id + 1), [])
        XCTAssertEqual(try store.notes(limit: 3), ["1998", "1999", "unassigned"])
    }

    func testSummaryFetchesOnlyUnfinishedTasksInIdOrder() throws {
        let dir = try FoundationsFixtures.tempDir()
        let store = try TaskStore(dir.path + "/tasks.sqlite")
        defer { store.close() }
        let finished = try store.add("finished")
        let queued = try store.add("waiting")
        let active = try store.add("current", activate: true)
        try store.done(finished.id)
        XCTAssertEqual(try store.summary(), "#\(queued.id) [queued] waiting\n#\(active.id) [active] current")
        try store.done(queued.id)
        try store.done(active.id)
        XCTAssertEqual(try store.summary(), "none")
    }

    // tests/test_data_dir.py

    func testStoreFolderIsOwnerOnly() throws {
        let home = try FoundationsFixtures.tempDir()
        try TaskStore(home.path + "/.starling/tasks.sqlite").close()
        let attrs = try FileManager.default.attributesOfItem(atPath: home.path + "/.starling")
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0 & 0o777, 0o700)
    }

    func testTwoStoresShareAFile() throws {
        let dir = try FoundationsFixtures.tempDir()
        let path = dir.path + "/tasks.sqlite"
        let a = try TaskStore(path, session: "a")
        let b = try TaskStore(path, session: "b")
        try a.add("one")
        try b.add("two", activate: true)
        XCTAssertEqual(try a.list().map(\.title), ["one", "two"])
        XCTAssertEqual(try a.active()?.title, "two")
        a.close()
        b.close()
    }
}
