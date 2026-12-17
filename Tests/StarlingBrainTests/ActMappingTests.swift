// Tests for Act/Mapping.swift, the port of starling/act/mapping.py (Starling @ e369e3e, MIT): the recorded fixture
// (docs/starling-port/recorders/act.py) and tests/test_act.py's mapping tests.

import Foundation
import XCTest
@testable import StarlingBrain

final class ActMappingTests: XCTestCase {
    func mapping(_ d: STPyJSON) -> Mapping {
        Mapping(shotW: d["shot_w"]!.int!, shotH: d["shot_h"]!.int!, originX: d["origin_x"]!.number!,
                originY: d["origin_y"]!.number!, widthPt: d["width_pt"]!.number!, heightPt: d["height_pt"]!.number!,
                displayId: d["display_id"]!.int!)
    }

    func pair(_ v: STPyJSON) -> [Double] { v.array!.map { $0.number! } }

    func testFixture() throws {
        let f = try FoundationsFixtures.load("act_mapping")
        var n = 0
        for c in f["cases"]!.array! {
            let m = mapping(c["mapping"]!)
            for row in c["to_global"]!.array! {
                let r = row.array!
                let (x, y) = m.toGlobal(r[0].number!, r[1].number!)
                XCTAssertEqual([x, y], pair(r[2]), "\(m) to_global \(r[0]) \(r[1])")
                n += 1
            }
            for row in c["to_shot"]!.array! {
                let r = row.array!
                if let p = m.toShot(r[0].number!, r[1].number!) {
                    XCTAssertEqual([p.0, p.1], r[2].array?.map { $0.int! }, "\(m) to_shot \(r[0]) \(r[1])")
                } else {
                    XCTAssertTrue(r[2].isNull, "\(m) to_shot \(r[0]) \(r[1])")
                }
                n += 1
            }
            for row in c["scale_delta"]!.array! {
                let r = row.array!
                let (x, y) = m.scaleDelta(r[0].number!, r[1].number!)
                XCTAssertEqual([x, y], pair(r[2]), "\(m) scale_delta \(r[0]) \(r[1])")
                n += 1
            }
        }
        XCTAssertGreaterThan(n, 1000)
        for c in f["for_frame"]!.array! {
            var display: DisplayGeometry? = nil
            if let d = c["display"]?.object {
                display = DisplayGeometry(displayId: d["display_id"]!.int!, x: d["x"]!.number!, y: d["y"]!.number!,
                                          widthPt: d["width_pt"]!.number!, heightPt: d["height_pt"]!.number!,
                                          scale: d["scale"]!.number!, isMain: d["is_main"]!.bool!)
            }
            let frame = Frame(Data(), c["width"]!.int!, c["height"]!.int!, 0.0, display: display)
            let m = Mapping.forFrame(frame)
            XCTAssertEqual(m, mapping(c["mapping"]!))
            let (x, y) = m.toGlobal(Double(frame.width) / 2, Double(frame.height) / 2)
            XCTAssertEqual([x, y], pair(c["center"]!))
        }
    }

    // tests/test_act.py

    let retina = Mapping(shotW: 1280, shotH: 831, originX: 0, originY: 0, widthPt: 1512, heightPt: 982)

    func testRetinaMappingToPoints() {
        let (x, y) = retina.toGlobal(640, 415)
        XCTAssertLessThan(abs(x - 756.6), 1)
        XCTAssertLessThan(abs(y - 491), 1)
        XCTAssertTrue(retina.toGlobal(0, 0) == (0.6, 0.6))
        let (gx, gy) = retina.toGlobal(5000, -5)
        XCTAssertLessThan(gx, 1512)
        XCTAssertLessThan(gy, 1)
    }

    func testSecondaryDisplayWithNegativeOrigin() {
        let m = Mapping(1280, 720, originX: -1920, originY: -200, widthPt: 1920, heightPt: 1080)
        let (gx, gy) = m.toGlobal(0, 0)
        XCTAssertLessThan(gx, -1918)
        XCTAssertLessThan(gy, -198)
        XCTAssertTrue(m.toShot(gx, gy)! == (0, 0))
        XCTAssertNil(m.toShot(10, 10))
    }

    func testMappingFromFrame() {
        let d = DisplayGeometry(7, 100, 50, 1000, 500, 2.0)
        let f = Frame(Data(), 500, 250, 0.0, display: d)
        let m = Mapping.forFrame(f)
        XCTAssertTrue(m.toGlobal(250, 125) == (601.0, 301.0))
    }
}
