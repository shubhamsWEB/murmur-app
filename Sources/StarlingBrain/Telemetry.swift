// Port of starling/telemetry.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): local-only JSONL log of timings and events. Nothing ever leaves the machine.
//
// One file per session under `runs/`. Each line is a JSON object with `t` (session seconds), `type` and fields, written
// as Python's json.dumps writes it. Frames are not stored, only their sizes and timestamps. Typed text is stored, so
// treat runs/ as private: the folder is made owner-only and every log is 0600.

import Foundation
import StarlingCore

/// `telemetry.Telemetry`. Safe to share: writes are serialized.
public final class Telemetry: @unchecked Sendable {
    public let clock: SessionClock
    public let sessionId: String
    public let enabled: Bool
    public private(set) var path: String?
    private var fh: FileHandle?
    private let lock = NSLock()

    /// `Telemetry(runs_dir, clock, session_id, enabled)`. With `enabled`, creates `runsDir` (owner-only when made here)
    /// and opens `<session_id>.jsonl` for appending (0600).
    public init(_ runsDir: String, _ clock: SessionClock, sessionId: String? = nil, enabled: Bool = true) throws {
        self.clock = clock
        self.sessionId = sessionId ?? Telemetry.newSessionId()
        self.enabled = enabled
        if enabled {
            // Typed text lands here: a new runs dir and every log are owner-only. An existing dir keeps its mode.
            try STTelemetry.makeDirs(runsDir, mode: 0o700)
            let p = (runsDir as NSString).appendingPathComponent(self.sessionId + ".jsonl")
            let fd = open(p, O_CREAT | O_APPEND | O_WRONLY, 0o600)
            if fd < 0 {
                let e = errno
                throw STPyValueError("[Errno \(e)] \(String(cString: strerror(e))): \(STPy.repr(p))")
            }
            path = p
            fh = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
    }

    /// `time.strftime("%Y%m%d-%H%M%S-") + uuid.uuid4().hex[:6]` (local time).
    static func newSessionId() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyyMMdd-HHmmss-"
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return f.string(from: Date()) + String(hex.prefix(6))
    }

    /// `event(type_, **fields)`: one line `{"t": <now, 4 decimals>, "type": type_, **fields}`.
    public func event(_ type: String, _ fields: KeyValuePairs<String, STPyJSON> = [:]) {
        event(type, fields: STPyDict(fields.map { ($0.key, $0.value) }))
    }

    /// `event(type_, **fields)` with the fields as a dict (their order kept).
    public func event(_ type: String, fields: STPyDict) {
        lock.lock()
        defer { lock.unlock() }
        guard let fh else { return }
        var rec = STPyDict()
        rec["t"] = .float(STPy.round(clock.now(), 4))
        rec["type"] = .string(type)
        for (k, v) in fields { rec[k] = v }
        fh.write(Data((STPy.jsonDumps(.object(rec)) + "\n").utf8))
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        try? fh?.close()
        fh = nil
    }
}

/// `telemetry.RunRecordError` (a ValueError): "line N: message"; `unterminated` when the record is an interrupted final
/// write.
public struct RunRecordError: Error, Equatable, CustomStringConvertible, Sendable {
    public var line: Int
    public var message: String
    public var unterminated: Bool

    public init(_ line: Int, _ message: String, unterminated: Bool = false) {
        self.line = line
        self.message = message
        self.unterminated = unterminated
    }

    public var description: String { "line \(line): \(message)" }
}

/// Module-level names of starling/telemetry.py.
public enum STTelemetry {
    /// `Path(dir).mkdir(mode, parents=True, exist_ok=True)`: parents with the default mode, the folder itself with
    /// `mode` when it is made here.
    static func makeDirs(_ dir: String, mode: mode_t) throws {
        var st = stat()
        if stat(dir, &st) == 0 { return }
        let parent = (dir as NSString).deletingLastPathComponent
        if !parent.isEmpty, parent != dir {
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        }
        if mkdir(dir, mode) != 0, errno != EEXIST {
            let e = errno
            throw STPyValueError("[Errno \(e)] \(String(cString: strerror(e))): \(STPy.repr(dir))")
        }
    }

    /// `iter_run(path)`: the events in order, each handed to `body` as it is read, so the records before a broken one
    /// are seen (the Python is a generator). A broken record throws `RunRecordError`.
    public static func iterRun(_ path: String, _ body: (STPyDict) throws -> Void) throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        var bytes = [UInt8](data)
        var start = 0
        var lineno = 0
        while start < bytes.count {
            var end = start
            while end < bytes.count, bytes[end] != 0x0A { end += 1 }
            let stop = end < bytes.count ? end + 1 : end
            lineno += 1
            var row = Array(bytes[start..<stop])
            start = stop
            // Windows PowerShell may prepend a BOM to the file, never to each record.
            if lineno == 1, row.starts(with: [0xEF, 0xBB, 0xBF]) { row.removeFirst(3) }
            if row.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D, 0x0B, 0x0C].contains($0) }) { continue }
            let unterminated = row.last != 0x0A
            // Decode each record separately so a partial UTF-8 sequence at EOF does not prevent earlier records from
            // being read.
            if let err = STConfig.utf8Error(row) {
                throw RunRecordError(lineno, "invalid UTF-8",
                                     unterminated: unterminated && err.hasSuffix(": unexpected end of data"))
            }
            let line = String(decoding: row, as: UTF8.self)
            let record: STPyJSON
            do {
                record = try STPy.jsonLoads(line)
            } catch {
                throw RunRecordError(lineno, "invalid JSON record", unterminated: unterminated)
            }
            guard let obj = record.object, obj["type"]?.string != nil else {
                throw RunRecordError(lineno, "expected an event object with a string type")
            }
            try body(obj)
        }
        bytes.removeAll()
    }

    /// `read_run(path)`
    public static func readRun(_ path: String) throws -> [STPyDict] {
        var out: [STPyDict] = []
        try iterRun(path) { out.append($0) }
        return out
    }
}
