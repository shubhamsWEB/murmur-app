// Port of starling/app_notes.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): per-app notes, short instructions the user wants followed in one app only.
//
// "In Mail, sign emails with 'Best, Sam'" reaches the model only while Mail is the session's target app or the
// frontmost app the client reports, and never in any other app. Notes are the user's own words, kept in one owner-only
// JSON file in the data folder (app-notes.json). They are capped so they cannot crowd the prompt, and they never change
// the safety rules: the prompt says so, and the gate, confirmations and modes do not read them at all.
//
// StarlingCore's `AppNotes` is the Mac client's side (it reads the brain's `notes --json` answer and lists the running
// apps Settings offers); the store itself, which this is, lives in the brain. Inside StarlingBrain `AppNotes` is this
// class; StarlingCore's is `StarlingCore.AppNotes`. Windows' file locking (msvcrt) is not ported: the Swift brain runs
// on macOS and Linux, where the Python uses flock, as here.

import Foundation
import StarlingCore

/// `app_notes.AppNotesError` (a ValueError): a note or app name the store refuses, or a file it will not overwrite.
public struct AppNotesError: Error, Equatable, CustomStringConvertible, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// Module-level names of starling/app_notes.py.
public enum STAppNotes {
    public static let fileName = "app-notes.json"
    public static let maxApps = 10
    /// per app
    public static let maxLines = 5
    /// per line
    public static let maxChars = 200
    public static let maxAppName = 256
    /// how long a writer waits for another one on Windows (kept for parity; flock waits as long as it takes)
    public static let lockWaitS = 10.0

    /// `app_key(name)`: how app names are compared: case, spaces and a trailing .app or .exe do not matter ("Mail",
    /// "mail.app"). Matching is exact otherwise, so notes for "Mail" never reach "Mailspring".
    public static func appKey(_ name: String) -> String {
        var key = STPy.lower(STPy.strip(name))
        for suffix in [".app", ".exe"] { key = STPy.removeSuffix(key, suffix) }
        return STPy.strip(key)
    }

    /// `shown_name_hint(app, running)`: the name macOS shows for a running app that `app` names only by its bundle
    /// ("Mail" typed, "Mail.app" running, shown as "Courrier" on a French Mac), or nil. `running`: (bundle file name,
    /// shown name) pairs.
    public static func shownNameHint(_ app: String, _ running: [(String, String)]) -> String? {
        let key = appKey(app)
        for (bundle, shown) in running where !key.isEmpty && STPy.eq(appKey(bundle), key) && !STPy.eq(appKey(shown), key) {
            return shown
        }
        return nil
    }

    /// `_check_app(name)`
    static func checkApp(_ name: String) throws -> String {
        if appKey(name).isEmpty { throw AppNotesError("app name is empty") }
        let n = STPy.strip(name)
        if STPy.len(n) > maxAppName || !STPy.isPrintable(n) {
            throw AppNotesError("app name must be printable and at most \(maxAppName) characters")
        }
        return n
    }

    /// `_check_line(line)`
    static func checkLine(_ line: String) throws -> String {
        if STPy.strip(line).isEmpty { throw AppNotesError("note is empty") }
        let l = STPy.strip(line)
        if !STPy.isPrintable(l) { throw AppNotesError("a note is one line of plain text") }
        if STPy.len(l) > maxChars { throw AppNotesError("a note is at most \(maxChars) characters") }
        return l
    }
}

/// `app_notes.AppNotes`: the notes file. Every write holds an exclusive lock on `<file>.lock` for the whole
/// read-modify-write and replaces the file atomically, so a reader never sees half a file.
public final class AppNotes: @unchecked Sendable {
    public let path: String

    /// `AppNotes(path)` (a leading "~" is expanded).
    public init(_ path: String) {
        self.path = STConfig.expandUser(path)
    }

    /// `AppNotes.in_data_dir(data_dir)`
    public static func inDataDir(_ dataDir: String) -> AppNotes {
        AppNotes((STConfig.expandUser(dataDir) as NSString).appendingPathComponent(STAppNotes.fileName))
    }

    // MARK: read

    /// "[Errno 2] No such file or directory: '/x'", as Python's OSError reads.
    func osError(_ e: Int32) -> String { "[Errno \(e)] \(String(cString: strerror(e))): \(STPy.repr(path))" }

    /// `_read()`: the stored notes, as the caps allow; throws AppNotesError when the file is unreadable.
    func readNotes() throws -> [(String, [String])] {
        let fd = open(path, O_RDONLY)
        if fd < 0 {
            let e = errno
            if e == ENOENT { return [] }
            throw AppNotesError("cannot read \(path): \(osError(e))")
        }
        var bytes: [UInt8] = []
        do {
            defer { close(fd) }
            var st = stat()
            if fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
                throw AppNotesError("cannot read \(path): \(osError(EISDIR))")
            }
            var buf = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = read(fd, &buf, buf.count)
                if n < 0 {
                    let e = errno
                    if e == EINTR { continue }
                    throw AppNotesError("cannot read \(path): \(osError(e))")
                }
                if n == 0 { break }
                bytes.append(contentsOf: buf[0..<n])
            }
        }
        let raw: STPyJSON
        do {
            // read_text: universal newlines ("\r\n" and "\r" read as "\n").
            let text = try STConfig.decodeUTF8(bytes)
            raw = try STPy.jsonLoads(STPy.replace(STPy.replace(text, "\r\n", "\n"), "\r", "\n"))
        } catch {
            throw AppNotesError("cannot read \(path): \(error)")
        }
        guard let obj = raw.object, let apps = obj["apps"]?.object else {
            throw AppNotesError("cannot read \(path): no apps table")
        }
        let version = obj["version"] ?? .int(1)
        guard case .int(1) = version else {
            throw AppNotesError("cannot read \(path): unsupported app-notes version")
        }
        // The file can be edited by hand: keep only what the caps allow.
        var out = STPyDict()
        for (rawName, lines) in apps {
            guard out.count < STAppNotes.maxApps, let list = lines.array else { continue }
            guard let name = try? STAppNotes.checkApp(rawName) else { continue }
            var kept: [String] = []
            for line in list {
                if let s = line.string, let l = try? STAppNotes.checkLine(s) { kept.append(l) }
            }
            if !kept.isEmpty { out[name] = .array(kept.prefix(STAppNotes.maxLines).map { .string($0) }) }
        }
        return out.items.map { ($0.0, $0.1.array!.compactMap(\.string)) }
    }

    /// `all()`: every app's notes, in the file's order.
    public func all() throws -> [(String, [String])] { try readNotes() }

    /// `for_app(name)`: (stored app name, its notes) for `name`, or nil. Never throws: a broken file means no notes, not
    /// a failed task.
    public func forApp(_ name: String?) -> (String, [String])? {
        guard let name, !STAppNotes.appKey(name).isEmpty else { return nil }
        guard let notes = try? readNotes() else { return nil }
        let key = STAppNotes.appKey(name)
        return notes.first { STPy.eq(STAppNotes.appKey($0.0), key) }
    }

    // MARK: write

    /// `_locked()`: one writer at a time (the app and a terminal can both change notes), with an exclusive flock on a
    /// lock file next to the notes.
    func locked<T>(_ body: () throws -> T) throws -> T {
        // Private like the rest of the data folder (tasks, control endpoint).
        try STTelemetry.makeDirs((path as NSString).deletingLastPathComponent, mode: 0o700)
        let fd = open(path + ".lock", O_CREAT | O_RDWR, 0o600)
        if fd < 0 {
            let e = errno
            throw AppNotesError("[Errno \(e)] \(String(cString: strerror(e))): \(STPy.repr(path + ".lock"))")
        }
        defer { close(fd) }  // closing releases a flock
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { break }
        }
        return try body()
    }

    /// `_write(notes)`: replace the file atomically (a unique 0600 temp file in the same folder, then rename). No notes
    /// at all removes the file. Call with the lock held.
    func writeNotes(_ notes: [(String, [String])]) throws {
        if notes.isEmpty {
            unlinkNotes()
            return
        }
        let dir = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        var template = Array(((dir.isEmpty ? "." : dir) + "/" + name + ".XXXXXX.tmp").utf8CString)
        let fd = template.withUnsafeMutableBufferPointer { mkstemps($0.baseAddress!, 4) }
        if fd < 0 {
            let e = errno
            throw AppNotesError("[Errno \(e)] \(String(cString: strerror(e))): \(STPy.repr(dir))")
        }
        let tmp = String(cString: template)
        let body = STPyDict([("version", .int(1)),
                             ("apps", .object(STPyDict(notes.map { ($0.0, .array($0.1.map { .string($0) })) })))])
        let data = Data(STPy.jsonDumps(.object(body), ensureAscii: false, indent: 2).utf8)
        let ok = data.withUnsafeBytes { p -> Bool in
            var off = 0
            while off < p.count {
                let n = write(fd, p.baseAddress! + off, p.count - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
        close(fd)
        if !ok || rename(tmp, path) != 0 {
            let e = errno
            unlink(tmp)
            throw AppNotesError("[Errno \(e)] \(String(cString: strerror(e))): \(STPy.repr(path))")
        }
    }

    func unlinkNotes() {
        unlink(path)
    }

    /// `add(app, line)`: append one note for `app`; returns the app's stored name (as first added, so "mail.app" adds
    /// to "Mail") and its notes.
    @discardableResult
    public func add(_ app: String, _ line: String) throws -> (String, [String]) {
        let a = try STAppNotes.checkApp(app), l = try STAppNotes.checkLine(line)
        return try locked {
            var notes = try readNotes()
            var index = notes.firstIndex { STPy.eq(STAppNotes.appKey($0.0), STAppNotes.appKey(a)) }
            if index == nil {
                if notes.count >= STAppNotes.maxApps {
                    throw AppNotesError("notes are kept for at most \(STAppNotes.maxApps) apps; remove one first")
                }
                notes.append((a, []))
                index = notes.count - 1
            }
            let i = index!
            let stored = notes[i].0
            if notes[i].1.contains(where: { STPy.eq($0, l) }) {
                // Exact text only (case counts). Two equal notes add nothing.
                throw AppNotesError("\(stored) already has that note")
            }
            if notes[i].1.count >= STAppNotes.maxLines {
                throw AppNotesError("\(stored) already has \(STAppNotes.maxLines) notes; remove some first")
            }
            notes[i].1.append(l)
            try writeNotes(notes)
            return (stored, notes[i].1)
        }
    }

    /// `remove(app)`: forget every note for `app`; its stored name, or nil when it had none.
    @discardableResult
    public func remove(_ app: String) throws -> String? {
        if STAppNotes.appKey(app).isEmpty { return nil }
        return try locked {
            var notes = try readNotes()
            guard let i = notes.firstIndex(where: { STPy.eq(STAppNotes.appKey($0.0), STAppNotes.appKey(app)) }) else {
                return nil
            }
            let stored = notes[i].0
            notes.remove(at: i)
            try writeNotes(notes)
            return stored
        }
    }

    /// `clear()`: delete the notes file (all apps).
    public func clear() throws {
        try locked { unlinkNotes() }
    }
}
