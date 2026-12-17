// Tests for Types.swift, the port of starling/types.py (Starling @ e369e3e, MIT): the dataclass defaults and Frame's
// base64 forms against the recorded fixture (docs/starling-port/recorders/clock.py writes types.json), and Frame's
// sharing by reference.

import Foundation
import XCTest
@testable import StarlingBrain

final class TypesTests: XCTestCase {
    func testTypesFixture() throws {
        let f = try FoundationsFixtures.load("types")
        let d = DisplayGeometry(0, 0.0, 0.0, 10.0, 10.0)
        XCTAssertEqual(d.scale, f["display_defaults"]!["scale"]!.number!)
        XCTAssertEqual(d.isMain, f["display_defaults"]!["is_main"]!.bool!)
        let frame = Frame(Data(), 1, 1, 0.0)
        let fd = f["frame_defaults"]!
        XCTAssertEqual(frame.seq, fd["seq"]!.int!)
        XCTAssertNil(frame.display)
        XCTAssertEqual(frame.changed, fd["changed"]!.bool!)
        XCTAssertEqual(frame.diff, fd["diff"]!.number!)
        XCTAssertEqual(frame.label, fd["label"]!.string!)
        XCTAssertTrue(frame.meta.isEmpty)
        XCTAssertEqual(Message(role: "user", content: "hi"), Message(role: f["message"]!["role"]!.string!,
                                                                     content: f["message"]!["content"]!.string!))
        XCTAssertTrue(ToolSpec(name: "n", description: "d").parameters.isEmpty)
        for c in f["frames"]!.array! {
            let hex = c["jpeg_hex"]!.string!
            var bytes = Data()
            var i = hex.startIndex
            while i < hex.endIndex {
                let j = hex.index(i, offsetBy: 2)
                bytes.append(UInt8(hex[i..<j], radix: 16)!)
                i = j
            }
            let fr = Frame(bytes, 4, 2, 0.0)
            XCTAssertEqual(fr.b64(), c["b64"]!.string!)
            XCTAssertEqual(fr.dataUrl(), c["data_url"]!.string!)
            XCTAssertEqual(fr.mime, c["mime"]!.string!)
        }
    }

    func testFrameIsSharedByReference() {
        let f = Frame(Data([1]), 2, 2, 1.0)
        let g = f
        g.meta["captured"] = .float(1.5)
        g.seq = 7
        XCTAssertEqual(f.meta["captured"], .float(1.5))
        XCTAssertEqual(f.seq, 7)
        let c = f.copy()
        c.seq = 8
        XCTAssertEqual(f.seq, 7)
    }
}
