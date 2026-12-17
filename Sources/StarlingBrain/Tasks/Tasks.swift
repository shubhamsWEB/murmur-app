// Port of starling/tasks/__init__.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): the task store (SQLite): active / queued / done tasks, notes and history.
//
// Same schema, same SQL, same transaction behaviour as Python's sqlite3 module (an implicit BEGIN before a write,
// `commit()` after it), so a tasks.sqlite file is read and written as the Python brain does. SQLite is the system's
// (libsqlite3 on macOS and Linux), opened at run time so StarlingBrain needs nothing but Foundation to build.
//
// The Python's `Task` row is `TasksTask` here: `Task` is Swift's concurrency type, which every file of this target uses.

import Foundation
import StarlingCore

/// `tasks.Task`: one row of the tasks table.
public struct TasksTask: Equatable, Sendable {
    public var id: Int
    public var title: String
    /// "active" | "queued" | "done"
    public var status: String

    public init(id: Int, title: String, status: String) {
        self.id = id
        self.title = title
        self.status = status
    }

    public init(_ id: Int, _ title: String, _ status: String) { self.init(id: id, title: title, status: status) }
}

/// A SQLite failure (`sqlite3.Error`): the library's message.
public struct SQLiteError: Error, Equatable, CustomStringConvertible, Sendable {
    public var code: Int32
    public var message: String
    public var description: String { message }
}

/// Module-level names of starling/tasks/__init__.py.
public enum STTasks {
    /// SCHEMA
    public static let schema = """

        CREATE TABLE IF NOT EXISTS tasks (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          title TEXT NOT NULL,
          status TEXT NOT NULL CHECK (status IN ('active','queued','done')),
          created REAL NOT NULL,
          updated REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS notes (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          task_id INTEGER,
          text TEXT NOT NULL,
          created REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS history (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          task_id INTEGER,
          session TEXT,
          kind TEXT NOT NULL,
          text TEXT NOT NULL,
          created REAL NOT NULL
        );

        """
}

/// `tasks.TaskStore`. Safe to share between tasks and threads (one connection, behind a lock).
public final class TaskStore: @unchecked Sendable {
    public let session: String
    let db: STSQLite
    private let lock = NSRecursiveLock()
    /// Where `time.time()` comes from (tests may fix it).
    var now: () -> Double = { Date().timeIntervalSince1970 }

    /// `TaskStore(path, session)`: ":memory:" (the default) or a file, whose folder is made owner-only when it is
    /// created.
    public init(_ path: String = ":memory:", session: String = "") throws {
        let inMemory = path == ":memory:"
        if !inMemory {
            // Private like the brain's control socket, which shares this folder.
            try STTasks.mkdirOwnerOnly((path as NSString).deletingLastPathComponent)
        }
        db = try STSQLite(path)
        try db.executescript(STTasks.schema)
        self.session = session
        if inMemory {
            // Sessions publish notes for every task. The rowid already orders each task's notes by id.
            try db.execute("CREATE INDEX notes_by_task ON notes(task_id)")
        }
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        db.close()
    }

    func row(_ r: [STSQLite.Value]) -> TasksTask {
        TasksTask(id: r[0].int ?? 0, title: r[1].text ?? "", status: r[2].text ?? "")
    }

    /// `add(title, activate)`: a new task, active when asked or when none is.
    @discardableResult
    public func add(_ title: String, activate: Bool = false) throws -> TasksTask {
        lock.lock()
        defer { lock.unlock() }
        let t = now()
        var status = "queued"
        if try activate || active() == nil {
            try deactivate()
            status = "active"
        }
        let id = try db.execute("INSERT INTO tasks (title, status, created, updated) VALUES (?,?,?,?)",
                                [.text(title), .text(status), .real(t), .real(t)])
        try db.commit()
        try log("task_add", title, id)
        return TasksTask(id: id, title: title, status: status)
    }

    func deactivate() throws {
        try db.execute("UPDATE tasks SET status='queued', updated=? WHERE status='active'", [.real(now())])
    }

    /// `activate(task_id)`: make it the active task (nil when there is no such task).
    @discardableResult
    public func activate(_ taskId: Int) throws -> TasksTask? {
        lock.lock()
        defer { lock.unlock() }
        if try get(taskId) == nil { return nil }
        try deactivate()
        try db.execute("UPDATE tasks SET status='active', updated=? WHERE id=?", [.real(now()), .int(taskId)])
        try db.commit()
        try log("task_activate", "", taskId)
        return try get(taskId)
    }

    /// `done(task_id)`
    @discardableResult
    public func done(_ taskId: Int) throws -> TasksTask? {
        lock.lock()
        defer { lock.unlock() }
        if try get(taskId) == nil { return nil }
        try db.execute("UPDATE tasks SET status='done', updated=? WHERE id=?", [.real(now()), .int(taskId)])
        try db.commit()
        try log("task_done", "", taskId)
        return try get(taskId)
    }

    /// `get(task_id)`
    public func get(_ taskId: Int) throws -> TasksTask? {
        lock.lock()
        defer { lock.unlock() }
        return try db.query("SELECT id, title, status FROM tasks WHERE id=?", [.int(taskId)], limit: 1).first.map(row)
    }

    /// `active()`: the active task, if any.
    public func active() throws -> TasksTask? {
        lock.lock()
        defer { lock.unlock() }
        return try db.query("SELECT id, title, status FROM tasks WHERE status='active' ORDER BY updated DESC", limit: 1)
            .first.map(row)
    }

    /// `list(status)`: every task (or those with `status`), by id.
    public func list(_ status: String? = nil) throws -> [TasksTask] {
        lock.lock()
        defer { lock.unlock() }
        if let status, !status.isEmpty {
            return try db.query("SELECT id, title, status FROM tasks WHERE status=? ORDER BY id", [.text(status)])
                .map(row)
        }
        return try db.query("SELECT id, title, status FROM tasks ORDER BY id").map(row)
    }

    /// `recent(limit)`: the last tasks, in the same order as list().
    public func recent(_ limit: Int) throws -> [TasksTask] {
        lock.lock()
        defer { lock.unlock() }
        return try db.query("SELECT id, title, status FROM tasks ORDER BY id DESC LIMIT ?", [.int(limit)]).map(row)
            .reversed()
    }

    /// `note_targets_since(note_id)`: new note ids and their targets, without loading the text.
    public func noteTargetsSince(_ noteId: Int) throws -> [(Int, Int?)] {
        lock.lock()
        defer { lock.unlock() }
        return try db.query("SELECT id, task_id FROM notes WHERE id > ? ORDER BY id", [.int(noteId)])
            .map { ($0[0].int ?? 0, $0[1].int) }
    }

    /// `note(text, task_id)`: a note for `taskId`, else for the active task (else unassigned).
    public func note(_ text: String, taskId: Int? = nil) throws {
        lock.lock()
        defer { lock.unlock() }
        var target = taskId
        if target == nil { target = try active()?.id }
        try noteFor(target, text)
    }

    /// `note_for(task_id, text)`: save to the chosen task. An unassigned note stays unassigned.
    public func noteFor(_ taskId: Int?, _ text: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try db.execute("INSERT INTO notes (task_id, text, created) VALUES (?,?,?)",
                       [taskId.map { .int($0) } ?? .null, .text(text), .real(now())])
        try db.commit()
    }

    /// `notes(task_id, limit)`: the last `limit` notes (of the task, or of all), oldest first.
    public func notes(_ taskId: Int? = nil, limit: Int = 10) throws -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let rows: [[STSQLite.Value]]
        if let taskId {
            rows = try db.query("SELECT text FROM notes WHERE task_id=? ORDER BY id DESC LIMIT ?",
                                [.int(taskId), .int(limit)])
        } else {
            rows = try db.query("SELECT text FROM notes ORDER BY id DESC LIMIT ?", [.int(limit)])
        }
        return rows.map { $0[0].text ?? "" }.reversed()
    }

    /// `log(kind, text, task_id)`: one history row.
    public func log(_ kind: String, _ text: String, _ taskId: Int? = nil) throws {
        lock.lock()
        defer { lock.unlock() }
        try db.execute("INSERT INTO history (task_id, session, kind, text, created) VALUES (?,?,?,?,?)",
                       [taskId.map { .int($0) } ?? .null, .text(session), .text(kind), .text(text), .real(now())])
        try db.commit()
    }

    /// `summary()`: "#1 [active] title" lines of the unfinished tasks, or "none".
    public func summary() throws -> String {
        lock.lock()
        defer { lock.unlock() }
        let rows = try db.query("SELECT id, title, status FROM tasks WHERE status!='done' ORDER BY id")
        let lines = rows.map { "#\($0[0].int ?? 0) [\($0[2].text ?? "")] \($0[1].text ?? "")" }
        return lines.isEmpty ? "none" : lines.joined(separator: "\n")
    }
}

extension STTasks {
    /// `Path(dir).mkdir(mode=0o700, parents=True, exist_ok=True)`: parents with the default mode, the folder itself
    /// owner-only when it is made here.
    static func mkdirOwnerOnly(_ dir: String) throws {
        if dir.isEmpty { return }
        var st = stat()
        if stat(dir, &st) == 0 { return }
        let parent = (dir as NSString).deletingLastPathComponent
        if !parent.isEmpty, parent != dir {
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        }
        if mkdir(dir, 0o700) != 0, errno != EEXIST {
            let e = errno
            throw SQLiteError(code: e, message: String(cString: strerror(e)))
        }
    }
}

// MARK: - SQLite, as Python's sqlite3 module drives it

/// The system SQLite opened at run time (dlopen), with Python's sqlite3 transaction rule: a write statement outside a
/// transaction first runs BEGIN; `commit()` ends it.
final class STSQLite {
    enum Value: Equatable {
        case null
        case int(Int)
        case real(Double)
        case text(String)

        var int: Int? { if case .int(let i) = self { return i }; return nil }
        var text: String? { if case .text(let s) = self { return s }; return nil }
    }

    private var handle: OpaquePointer?
    private let api: API

    init(_ path: String) throws {
        api = try API.shared()
        var h: OpaquePointer?
        // SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_URI? Python opens a plain path: no URI.
        let rc = api.open(path, &h, 0x0000_0002 | 0x0000_0004, nil)
        if rc != 0 {
            let message = h.map { String(cString: api.errmsg($0)) } ?? "unable to open database file"
            if let h { _ = api.close(h) }
            throw SQLiteError(code: rc, message: message)
        }
        handle = h
    }

    deinit { close() }

    func close() {
        if let h = handle {
            _ = api.close(h)
            handle = nil
        }
    }

    private func check(_ rc: Int32) throws {
        if rc != 0 && rc != 100 && rc != 101 {  // OK, ROW, DONE
            let message = handle.map { String(cString: api.errmsg($0)) } ?? "Cannot operate on a closed database."
            throw SQLiteError(code: rc, message: message)
        }
    }

    private func db() throws -> OpaquePointer {
        guard let h = handle else { throw SQLiteError(code: 21, message: "Cannot operate on a closed database.") }
        return h
    }

    /// Run every statement of `script` (sqlite3's `executescript`: commits a pending transaction first).
    func executescript(_ script: String) throws {
        try commit()
        let h = try db()
        try script.withCString { start in
            var tail: UnsafePointer<CChar>? = start
            while let sql = tail, sql.pointee != 0 {
                var stmt: OpaquePointer?
                var next: UnsafePointer<CChar>?
                try check(api.prepare(h, sql, -1, &stmt, &next))
                tail = next
                guard let stmt else { continue }  // whitespace or a comment
                defer { _ = api.finalize(stmt) }
                while true {
                    let rc = api.step(stmt)
                    if rc == 100 { continue }
                    try check(rc)
                    break
                }
            }
        }
    }

    static func isWrite(_ sql: String) -> Bool {
        let head = sql.drop { $0 == " " || $0 == "\n" || $0 == "\t" }.prefix(7).uppercased()
        return head.hasPrefix("INSERT") || head.hasPrefix("UPDATE") || head.hasPrefix("DELETE") || head.hasPrefix("REPLACE")
    }

    /// One statement; for a write, BEGIN first when no transaction is open. The last inserted rowid.
    @discardableResult
    func execute(_ sql: String, _ params: [Value] = []) throws -> Int {
        let h = try db()
        if STSQLite.isWrite(sql), api.getAutocommit(h) != 0 {
            _ = try run("BEGIN", [])
        }
        _ = try run(sql, params)
        return Int(api.lastInsertRowid(h))
    }

    func query(_ sql: String, _ params: [Value] = [], limit: Int? = nil) throws -> [[Value]] {
        try run(sql, params, limit: limit)
    }

    func commit() throws {
        let h = try db()
        if api.getAutocommit(h) == 0 { _ = try run("COMMIT", []) }
    }

    private func run(_ sql: String, _ params: [Value], limit: Int? = nil) throws -> [[Value]] {
        let h = try db()
        var stmt: OpaquePointer?
        try check(api.prepare(h, sql, -1, &stmt, nil))
        guard let stmt else { return [] }
        defer { _ = api.finalize(stmt) }
        for (i, p) in params.enumerated() {
            let idx = Int32(i + 1)
            switch p {
            case .null: try check(api.bindNull(stmt, idx))
            case .int(let v): try check(api.bindInt64(stmt, idx, Int64(v)))
            case .real(let v): try check(api.bindDouble(stmt, idx, v))
            case .text(let v): try check(api.bindText(stmt, idx, v, -1, -1))  // SQLITE_TRANSIENT
            }
        }
        var rows: [[Value]] = []
        while true {
            let rc = api.step(stmt)
            if rc == 101 { break }
            if rc != 100 { try check(rc); break }
            let n = api.columnCount(stmt)
            var row: [Value] = []
            for c in 0..<n {
                switch api.columnType(stmt, c) {
                case 1: row.append(.int(Int(api.columnInt64(stmt, c))))
                case 2: row.append(.real(api.columnDouble(stmt, c)))
                case 5: row.append(.null)
                default:
                    if let t = api.columnText(stmt, c) {
                        row.append(.text(String(cString: t)))
                    } else {
                        row.append(.null)
                    }
                }
            }
            rows.append(row)
            if let limit, rows.count >= limit { break }
        }
        return rows
    }

    /// `set_progress_handler(handler, n)`: the handler runs every `n` virtual machine steps; non-zero interrupts.
    func setProgressHandler(_ n: Int32, _ handler: (@convention(c) (UnsafeMutableRawPointer?) -> Int32)?) {
        guard let h = handle else { return }
        api.progressHandler(h, n, handler, nil)
    }

    /// The SQLite functions, looked up once.
    struct API: @unchecked Sendable {
        typealias Open = @convention(c) (UnsafePointer<CChar>?, UnsafeMutablePointer<OpaquePointer?>?, Int32,
                                         UnsafePointer<CChar>?) -> Int32
        typealias Close = @convention(c) (OpaquePointer?) -> Int32
        typealias Errmsg = @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>
        typealias Prepare = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, Int32, UnsafeMutablePointer<OpaquePointer?>?,
                                            UnsafeMutablePointer<UnsafePointer<CChar>?>?) -> Int32
        typealias Step = @convention(c) (OpaquePointer?) -> Int32
        typealias BindText = @convention(c) (OpaquePointer?, Int32, UnsafePointer<CChar>?, Int32, Int) -> Int32
        typealias BindInt64 = @convention(c) (OpaquePointer?, Int32, Int64) -> Int32
        typealias BindDouble = @convention(c) (OpaquePointer?, Int32, Double) -> Int32
        typealias BindNull = @convention(c) (OpaquePointer?, Int32) -> Int32
        typealias ColumnInt = @convention(c) (OpaquePointer?, Int32) -> Int32
        typealias ColumnInt64 = @convention(c) (OpaquePointer?, Int32) -> Int64
        typealias ColumnDouble = @convention(c) (OpaquePointer?, Int32) -> Double
        typealias ColumnText = @convention(c) (OpaquePointer?, Int32) -> UnsafePointer<CChar>?
        typealias LastRowid = @convention(c) (OpaquePointer?) -> Int64
        typealias Progress = @convention(c) (OpaquePointer?, Int32, (@convention(c) (UnsafeMutableRawPointer?) -> Int32)?,
                                             UnsafeMutableRawPointer?) -> Void

        let open: Open
        let close: Close
        let errmsg: Errmsg
        let prepare: Prepare
        let step: Step
        let finalize: Step
        let bindText: BindText
        let bindInt64: BindInt64
        let bindDouble: BindDouble
        let bindNull: BindNull
        let columnCount: Step
        let columnType: ColumnInt
        let columnInt64: ColumnInt64
        let columnDouble: ColumnDouble
        let columnText: ColumnText
        let lastInsertRowid: LastRowid
        let getAutocommit: Step
        let progressHandler: Progress

        private static let lock = NSLock()
        nonisolated(unsafe) private static var cached: API?

        static func shared() throws -> API {
            lock.lock()
            defer { lock.unlock() }
            if let cached { return cached }
            let names: [String]
            #if os(macOS) || os(iOS)
                names = ["/usr/lib/libsqlite3.dylib", "libsqlite3.dylib"]
            #else
                names = ["libsqlite3.so.0", "libsqlite3.so"]
            #endif
            guard let lib = names.lazy.compactMap({ dlopen($0, RTLD_NOW) }).first else {
                throw SQLiteError(code: 1, message: "SQLite is not available on this system")
            }
            func sym<T>(_ name: String, _ type: T.Type) throws -> T {
                guard let p = dlsym(lib, name) else { throw SQLiteError(code: 1, message: "SQLite has no \(name)") }
                return unsafeBitCast(p, to: type)
            }
            let api = API(
                open: try sym("sqlite3_open_v2", Open.self),
                close: try sym("sqlite3_close", Close.self),
                errmsg: try sym("sqlite3_errmsg", Errmsg.self),
                prepare: try sym("sqlite3_prepare_v2", Prepare.self),
                step: try sym("sqlite3_step", Step.self),
                finalize: try sym("sqlite3_finalize", Step.self),
                bindText: try sym("sqlite3_bind_text", BindText.self),
                bindInt64: try sym("sqlite3_bind_int64", BindInt64.self),
                bindDouble: try sym("sqlite3_bind_double", BindDouble.self),
                bindNull: try sym("sqlite3_bind_null", BindNull.self),
                columnCount: try sym("sqlite3_column_count", Step.self),
                columnType: try sym("sqlite3_column_type", ColumnInt.self),
                columnInt64: try sym("sqlite3_column_int64", ColumnInt64.self),
                columnDouble: try sym("sqlite3_column_double", ColumnDouble.self),
                columnText: try sym("sqlite3_column_text", ColumnText.self),
                lastInsertRowid: try sym("sqlite3_last_insert_rowid", LastRowid.self),
                getAutocommit: try sym("sqlite3_get_autocommit", Step.self),
                progressHandler: try sym("sqlite3_progress_handler", Progress.self))
            cached = api
            return api
        }
    }
}
