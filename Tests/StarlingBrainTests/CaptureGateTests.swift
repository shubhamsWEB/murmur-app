// Tests for Capture/Gate.swift (starling/capture/gate.py, Starling @ e369e3e, MIT): Pillow's own pixels, recorded by
// foundations-rust (docs/starling-port/recorders/capture_gate.py), for convert("L"), BILINEAR resize, thumbnail,
// downscale, diff_score and ChangeGate; and tests/test_safety_tasks_capture.py's gate tests.

import Foundation
import XCTest
@testable import StarlingBrain

final class CaptureGateTests: XCTestCase {
    func image(_ d: STPyJSON) -> STImage {
        let hex = d["hex"]!.string!
        var bytes = [UInt8]()
        bytes.reserveCapacity(hex.utf8.count / 2)
        var it = hex.utf8.makeIterator()
        func nib(_ c: UInt8) -> UInt8 { c <= 0x39 ? c - 0x30 : (c | 0x20) - 0x61 + 10 }
        while let a = it.next(), let b = it.next() { bytes.append(nib(a) << 4 | nib(b)) }
        let size = d["size"]!.array!
        return STImage(mode: d["mode"]!.string!, width: size[0].int!, height: size[1].int!, pixels: bytes)
    }

    func testFixture() throws {
        let f = try FoundationsFixtures.load("capture_gate")
        XCTAssertEqual(f["thumb"]!.array!.map { $0.int! }, [STCaptureGate.thumb.0, STCaptureGate.thumb.1])
        for c in f["fit_size"]!.array! {
            let a = c["args"]!.array!.map { $0.int! }
            let (w, h) = STCaptureGate.fitSize(a[0], a[1], a[2])
            XCTAssertEqual([w, h], c["out"]!.array!.map { $0.int! }, "\(a)")
        }
        for c in f["convert"]!.array! {
            let src = image(c["src"]!)
            if let l = c["L"] { XCTAssertEqual(src.convertL(), image(l), "convert \(src.mode) \(src.width)x\(src.height)") }
            if let rgb = c["RGB"] { XCTAssertEqual(src.convertRGB(), image(rgb), "convert \(src.mode) to RGB") }
        }
        var resized = 0
        for c in f["resize"]!.array! {
            let src = image(c["src"]!)
            let size = c["size"]!.array!.map { $0.int! }
            XCTAssertEqual(src.resize(size[0], size[1]), image(c["out"]!),
                           "resize \(src.mode) \(src.width)x\(src.height) -> \(size)")
            resized += 1
        }
        XCTAssertGreaterThan(resized, 20)
        for c in f["thumbnail"]!.array! {
            let src = image(c["src"]!)
            XCTAssertEqual(STCaptureGate.thumbnail(src), image(c["thumbnail"]!), "thumbnail \(src.width)x\(src.height)")
        }
        for c in f["downscale"]!.array! {
            let src = image(c["src"]!)
            XCTAssertEqual(STCaptureGate.downscale(src, c["max_edge"]!.int!), image(c["out"]!), "downscale")
        }
        for c in f["diff_score"]!.array! {
            let a = c["a"]!.isNull ? nil : image(c["a"]!)
            XCTAssertEqual(STCaptureGate.diffScore(a, image(c["b"]!)), c["out"]!.number!)
        }
        for c in f["change_gate"]!.array! {
            let g = ChangeGate(threshold: c["threshold"]!.number!, heartbeatS: c["heartbeat_s"]!.number!)
            var images = ["black": STImage.new("RGB", 200, 100, [0]), "white": STImage.new("RGB", 200, 100, [255])]
            for (k, v) in c["images"]?.object ?? STPyDict() { images[k] = image(v) }
            for s in c["steps"]!.array! {
                let (keep, changed, score) = g.check(images[s["image"]!.string!]!, s["t"]!.number!)
                let out = s["out"]!.array!
                XCTAssertEqual(keep, out[0].bool!)
                XCTAssertEqual(changed, out[1].bool!)
                XCTAssertEqual(score, out[2].number!)
            }
        }
    }

    // tests/test_safety_tasks_capture.py

    func testFitAndDownscale() {
        XCTAssertTrue(STCaptureGate.fitSize(3024, 1964, 1280) == (1280, 831))
        XCTAssertTrue(STCaptureGate.fitSize(800, 600, 1280) == (800, 600))
        let img = STCaptureGate.downscale(STImage.new("RGB", 2560, 1600), 1280)
        XCTAssertTrue(img.size == (1280, 800))
        XCTAssertThrowsError(try STCaptureGate.encodeJpeg(img))  // no codec on Linux: the client's job
    }

    func testChangeGate() {
        let g = ChangeGate(threshold: 2.0, heartbeatS: 1.0)
        let black = STImage.new("RGB", 200, 100, [0])
        let white = STImage.new("RGB", 200, 100, [255])
        var r = g.check(black, 0.0)
        XCTAssertTrue(r.0 && r.1)
        r = g.check(black, 0.2)
        XCTAssertTrue(!r.0 && !r.1 && r.2 == 0.0)
        r = g.check(white, 0.4)
        XCTAssertTrue(r.0 && r.1 && r.2 > 200)
        r = g.check(white, 1.5)
        XCTAssertTrue(r.0 && !r.1)  // heartbeat
    }
}
