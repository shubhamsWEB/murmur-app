// Tests for Server/ (starling/server/routines.py, dispatch.py's helpers and session.py's module functions; Starling @
// e369e3e, MIT), held to shell/starling/clients/brain/agent/tests/fixtures/server.json, the fixture the Rust port
// recorded (docs/starling-port/recorders/server.py). Frame pixels (stale's and crop_png's) need a JPEG codec: they are
// compared only when one is set (on the Mac); their other branches are compared everywhere.

import Foundation
import XCTest
import StarlingCore
@testable import StarlingBrain

final class ServerSwiftTests: XCTestCase {
    nonisolated(unsafe) static var cached: STPyJSON?
    func fixture() throws -> STPyJSON {
        if let c = Self.cached { return c }
        let f = try FoundationsFixtures.load("server")
        Self.cached = f
        return f
    }

    func pairs(_ v: STPyJSON?) -> [[STPyJSON]] { v!.array!.map { $0.array! } }

    func testMemoryHintMatches() throws {
        for c in pairs(try fixture()["helpers"]!["memory_hint"]) {
            XCTAssertEqual(STServerSession.memoryHint(c[0].string!), c[1].string!)
        }
    }

    func testHistoryHintMatches() throws {
        for c in pairs(try fixture()["helpers"]!["history_hint"]) {
            let rows = c[0].array!.map { r -> (String, String, Bool) in
                let a = r.array!
                return (a[0].string!, a[1].string!, a[2].bool!)
            }
            XCTAssertEqual(STServerSession.historyHint(rows), c[1].string!)
        }
    }

    func testInsertTextMatches() throws {
        for c in pairs(try fixture()["helpers"]!["insert_text"]) {
            XCTAssertTrue(STPy.eq(STServerSession.insertText(c[0].string!), c[1].string!), c[0].string!)
        }
    }

    func testFailureMessagesMatch() throws {
        for c in pairs(try fixture()["helpers"]!["failure"]) {
            let d = c[0].object!
            let r = RunResult(d["status"]!.string!, error: d["error"]?.string)
            r.summary = d["summary"]!.string!
            r.turns = d["turns"]!.int!
            r.failedModel = d["failed_model"]!.string!
            let msg = STServerSession.failureMessage(r)
            XCTAssertEqual(msg, c[1].string!)
            XCTAssertEqual(STServerSession.failureNote(r, msg), c[2].string!)
        }
    }

    func testPointMatches() throws {
        for c in pairs(try fixture()["helpers"]!["point"]) {
            let got = STServerSession.point(c[0]).map { STPyJSON.object($0) } ?? .null
            XCTAssertEqual(got, c[1])
        }
    }

    func testKeyVendorMatches() throws {
        for c in pairs(try fixture()["helpers"]!["key_vendor"]) {
            XCTAssertEqual(STServerSession.keyVendor(c[0].string!), c[1].string, c[0].string!)
        }
    }

    func testRecoverableMatches() throws {
        for c in pairs(try fixture()["helpers"]!["recoverable"]) {
            XCTAssertEqual(STServerDispatch.recoverable(c[0], c[1].string!), c[2].string)
        }
    }

    func testCmdSerialMatches() throws {
        for c in pairs(try fixture()["helpers"]!["cmd_serial"]) {
            let got = STServerDispatch.cmdSerial(c[0])
            if let want = c[1].int { XCTAssertEqual(got, want) } else { XCTAssertEqual(got, Int.max) }  // 22 digits
        }
    }

    func testClientToSessionMatches() throws {
        for c in pairs(try fixture()["helpers"]!["client_to_session"]) {
            var meta: [String: STPyJSON] = [:]
            for (k, v) in c[1].object! { meta[k] = v }
            let f = Frame(jpeg: Data(), width: 10, height: 10, t: 5.0, meta: meta)
            XCTAssertEqual(STServerDispatch.clientToSession(c[0], f), c[2].number)
        }
    }

    func testScriptedMatches() throws {
        for c in pairs(try fixture()["helpers"]!["scripted"]) {
            XCTAssertEqual(STServerDispatch.scripted(c[0].string), c[1].bool!)
        }
    }

    func testMissingKeyAndDryRunOnlyMatch() throws {
        let h = try fixture()["helpers"]!
        for c in pairs(h["missing_key"]) {
            XCTAssertEqual("\(MissingKey(c[0].string!, c[1].string!))", c[2].string!)
        }
        XCTAssertEqual(DryRunOnly.MESSAGE, h["dry_run_only"]!.string!)
    }

    func testReportedNamesAndHeldMatch() throws {
        let h = try fixture()["helpers"]!
        for c in pairs(h["reported_name"]) {
            XCTAssertEqual(STServerDispatch.reportedName(c[0].string!), c[1].string!)
        }
        for c in pairs(h["reported_held"]) {
            let got = STServerDispatch.reportedHeld(["held": c[0]]).sorted()
            XCTAssertEqual(got, c[1].array!.map { $0.string! }, FoundationsFixtures.label(c[0]))
        }
    }

    func testTargetsAndStaleMatch() throws {
        let h = try fixture()["helpers"]!
        var frames: [String: Data] = [:]
        for (k, v) in h["frames"]!.object! { frames[k] = PointFixture.hex(v.string!) }
        let sizes = ["base": (64, 48), "moved": (64, 48), "gray": (40, 30)]
        let codec = STCaptureGate.codec
        var compared = 0
        for c in h["dispatch_frames"]!.array! {
            if c["rejected"] != nil { continue }
            let name = c["frame"]!.string!
            let (w, hh) = sizes[name]!
            let fr = Frame(jpeg: frames[name]!, width: w, height: hh, t: 1.0, seq: 3, meta: ["display": 2])
            guard let cmd = STCommands.parseLine(c["line"]!.string!, width: w, height: hh)?.command else {
                XCTFail(c["line"]!.string!)
                continue
            }
            let target = STServerDispatch.target(cmd, fr).map { STPyJSON.object($0) } ?? .null
            XCTAssertEqual(target, c["target"]!, c["line"]!.string!)
            XCTAssertEqual(STServerDispatch.stale(cmd, fr, fr, 9.0), c["stale_same"]!.bool!)
            let other = Frame(jpeg: frames[name]!, width: w, height: hh, t: 2.5, seq: 4, meta: ["display": 9])
            XCTAssertEqual(STServerDispatch.stale(cmd, fr, other, 9.0), c["stale_display"]!.bool!)
            for s in c["stale"]!.array! {
                let a = s.array!
                let o = a[0].string!
                let (ow, oh) = sizes[o]!
                let latest = Frame(jpeg: frames[o]!, width: ow, height: oh, t: 2.5, seq: 4, meta: ["display": 2])
                let now = a[1].number!
                // Without a codec, only the cases decided before the pixels are compared.
                let needsPixels = STServerDispatch.target(cmd, fr) != nil && now - fr.t > 1.5 && (ow, oh) == (w, hh)
                    && frames[o]! != frames[name]!
                if needsPixels && codec == nil { continue }
                XCTAssertEqual(STServerDispatch.stale(cmd, fr, latest, now), a[2].bool!, "\(c["line"]!) \(o) \(now)")
                compared += 1
            }
        }
        XCTAssertGreaterThan(compared, 50)
    }

    func testPngWriterRoundTripsThroughTheHeader() {
        let img = STImage(mode: "RGB", width: 3, height: 2, pixels: Array(0..<18))
        let png = Array(STServerDispatch.png(img))
        XCTAssertEqual(Array(png[0..<8]), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        XCTAssertEqual(Array(png[12..<16]), Array("IHDR".utf8))
        XCTAssertEqual(Array(png.suffix(8).prefix(4)), Array("IEND".utf8))
    }

    // MARK: routines

    func plan(_ r: Routine) -> STPyJSON { r.payload() }

    func testCatalogMatches() throws {
        for c in pairs(try fixture()["routines"]!["catalog"]) {
            do {
                let got = try STServerRoutines.catalog(c[0].object!)
                let want = c[1].object!
                XCTAssertNil(want["error"], FoundationsFixtures.label(c[0]))
                XCTAssertEqual(got.map(\.0), want.keys)
                for (k, r) in got { XCTAssertEqual(plan(r), want[k]!) }
            } catch {
                XCTAssertEqual("\(error)", c[1]["message"]?.string, FoundationsFixtures.label(c[0]))
            }
        }
    }

    func testMatchMatches() throws {
        let r = try fixture()["routines"]!
        let catalog = try STServerRoutines.catalog(["routines": .array([
            .object(["name": "Morning Mail", "plan": r["plan"]!]), .object(["name": "go.", "plan": r["plan"]!]),
        ])])
        for c in pairs(r["match"]) {
            let m = STServerRoutines.match(catalog, c[0].string!, exact: c[1].bool!)
            XCTAssertEqual(m.map(plan) ?? .null, c[2], c[0].string!)
        }
    }

    func testHandoffMatches() throws {
        let r = try fixture()["routines"]!
        let routine = try Routine.read(r["plan"]!)
        for c in pairs(r["handoff"]) {
            let errors: [STPyJSON?] = c[0].array!.map { $0 == .null ? nil : $0 }
            XCTAssertEqual(STServerRoutines.handoff(errors, routine), c[1].string!)
        }
    }
}
