// Tests for Telemetry.swift, the port of starling/telemetry.py (Starling @ e369e3e, MIT): the recorded fixture
// (docs/starling-port/recorders/telemetry.py) and the Python's tests (tests/test_safety_tasks_capture.py,
// test_replay*.py).

import Foundation
import XCTest
@testable import StarlingBrain

final class TelemetryTests: XCTestCase {
    final class FixedClock: SessionClock, @unchecked Sendable {
        var t = 0.0
        override func now() -> Double { t }
    }

    func testEventLinesMatchThePython() throws {
        let f = try FoundationsFixtures.load("telemetry")
        let dir = try FoundationsFixtures.tempDir()
        let clock = FixedClock()
        let tele = try Telemetry(dir.path + "/runs", clock, sessionId: "fixed")
        // The fixture's events (telemetry.py), as Swift values; the 20-digit int is left out (beyond Int64).
        let events: [(Double, String, KeyValuePairs<String, STPyJSON>)] = [
            (0.0, "start", [:]),
            (1.23456789, "turn", ["n": 1, "text": "typed secret", "ok": true, "none": nil]),
            (2.00005, "frame", ["w": 1280, "h": 831, "diff": 1.5, "label": "screen 1 of 2 (cursor here)"]),
            (3.5, "unicode", ["text": "é 😀 \u{2028} \u{01} \"q\" \\"]),
            (4.0, "nested", ["cmd": ["verb": "click", "args": ["x": 1, "y": 2]], "list": [1, 2.0, "x", [], [:]]]),
            (5.12345, "override", ["t": 99, "type": "other"]),
            (1e-5, "tiny", ["nan": .float(.nan), "inf": .float(.infinity)]),
            (123456.78915, "long", ["x": .string(String(repeating: "y", count: 50))]),
        ]
        for (t, type, fields) in events {
            clock.t = t
            tele.event(type, fields)
        }
        tele.close()
        let lines = try String(contentsOfFile: tele.path!, encoding: .utf8).split(separator: "\n").map(String.init)
        let want = f["events"]!.array!.map { $0["line"]!.string!.replacingOccurrences(of: ", \"big\": 12345678901234567890", with: "") }
        XCTAssertEqual(lines, want)
    }

    func testReadRunFixture() throws {
        let f = try FoundationsFixtures.load("telemetry")
        for c in f["read_run"]!.array! {
            let hex = c["hex"]!.string!
            var bytes = Data()
            var i = hex.startIndex
            while i < hex.endIndex {
                let j = hex.index(i, offsetBy: 2)
                bytes.append(UInt8(hex[i..<j], radix: 16)!)
                i = j
            }
            let path = try FoundationsFixtures.tempDir().path + "/run.jsonl"
            try bytes.write(to: URL(fileURLWithPath: path))
            do {
                let recs = try STTelemetry.readRun(path)
                XCTAssertEqual(recs.map { STPy.jsonDumps(.object($0)) }, FoundationsFixtures.strings(c["records"]), hex)
            } catch let e as RunRecordError {
                XCTAssertEqual(e.description, c["error"]?.string, hex)
                XCTAssertEqual(e.unterminated, c["unterminated"]?.bool, hex)
            }
        }
    }

    // tests/test_safety_tasks_capture.py

    func testRunLogsAreOwnerOnly() throws {
        let dir = try FoundationsFixtures.tempDir()
        let t = try Telemetry(dir.path + "/runs", SessionClock())
        t.event("x", ["text": "typed secret"])
        t.close()
        let mode = { (p: String) -> Int in
            ((try? FileManager.default.attributesOfItem(atPath: p))?[.posixPermissions] as? NSNumber)?.intValue ?? 0
        }
        XCTAssertEqual(mode(dir.path + "/runs") & 0o777, 0o700)
        XCTAssertEqual(mode(t.path!) & 0o777, 0o600)
        XCTAssertEqual(try STTelemetry.readRun(t.path!)[0]["text"], "typed secret")
    }

    func testDisabledTelemetryWritesNothing() throws {
        let dir = try FoundationsFixtures.tempDir()
        let t = try Telemetry(dir.path + "/runs", SessionClock(), enabled: false)
        t.event("x")
        XCTAssertNil(t.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path + "/runs"))
        XCTAssertEqual(t.sessionId.count, 22)  // 20261216-143000-abcdef
    }

    // tests/test_replay_tail.py: read_run stays strict for benchmark callers.

    func testReadRunIsStrictAboutAnInterruptedTail() throws {
        let path = try FoundationsFixtures.tempDir().path + "/run.jsonl"
        try Data("{\"t\": 0.0, \"type\": \"a\"}\n{\"t\": 1.0, \"ty".utf8).write(to: URL(fileURLWithPath: path))
        XCTAssertThrowsError(try STTelemetry.readRun(path)) { e in
            XCTAssertEqual((e as? RunRecordError)?.line, 2)
            XCTAssertEqual((e as? RunRecordError)?.unterminated, true)
        }
        var seen: [String] = []
        XCTAssertThrowsError(try STTelemetry.iterRun(path) { seen.append($0["type"]!.string!) })
        XCTAssertEqual(seen, ["a"])  // the records before the broken one were read
    }
}
