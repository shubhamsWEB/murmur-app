// Test support for the audio ports: the PCM specs, hashes and float bits of the audio fixtures (recorded by
// docs/starling-port/recorders/audio_*.py; the format is described in audio_pcm.py there).

import Foundation
import XCTest
@testable import StarlingBrain

enum AudioSupport {
    static func load(_ name: String) throws -> STPyJSON { try FoundationsFixtures.load(name) }

    static func b64(_ s: String) -> [UInt8] { [UInt8](Data(base64Encoded: s)!) }

    static func label(_ v: STPyJSON) -> String { FoundationsFixtures.label(v) }

    static func push(_ out: inout [UInt8], _ v: Int) {
        let u = UInt16(bitPattern: Int16(truncatingIfNeeded: v))
        out.append(UInt8(u & 0xFF))
        out.append(UInt8(u >> 8))
    }

    /// The bytes a spec describes; `signals` is the fixture's `signals` object (or nil).
    static func build(_ spec: STPyJSON, _ signals: STPyJSON? = nil) -> [UInt8] {
        var out: [UInt8] = []
        for s in spec.array! {
            if let n = s["z"]?.int {
                out += [UInt8](repeating: 0, count: n)
            } else if let b = s["b"]?.string {
                out += b64(b)
            } else if let r = s["r"]?.string {
                let p = b64(r)
                for _ in 0..<s["n"]!.int! { out += p }
            } else if let seed = s["lcg"]?.int {
                var st = UInt64(seed)
                let a = s["a"]!.int!
                out.reserveCapacity(out.count + 2 * s["n"]!.int!)
                for _ in 0..<s["n"]!.int! {
                    st = st &* 6364136223846793005 &+ 1442695040888963407
                    push(&out, Int((st >> 33) % UInt64(2 * a + 1)) - a)
                }
            } else if let n = s["sq"]?.int {
                let a = s["a"]!.int!, p = s["p"]!.int!
                for i in 0..<n { push(&out, i % p < p / 2 ? a : -a) }
            } else if let name = s["ref"]?.string {
                out += b64(signals![name]!.string!).prefix(s["n"]!.int!)
            } else {
                fatalError("unknown segment \(s)")
            }
        }
        return out
    }

    static func fnv(_ b: [UInt8]) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for x in b { h = (h ^ UInt64(x)) &* 0x100000001b3 }
        return hex(h)
    }

    static func hex(_ h: UInt64) -> String {
        let s = String(h, radix: 16)
        return String(repeating: "0", count: 16 - s.count) + s
    }

    static func bits(_ x: Double) -> String { hex(x.bitPattern) }

    static func unbits(_ v: STPyJSON?) -> Double { Double(bitPattern: UInt64(v!.string!, radix: 16)!) }

    /// Python's `math.log10` is the C library's: exact where the fixture was recorded (Linux, glibc); on the Mac,
    /// Apple's libm may round the last bits the other way (by two in 4 of the 400 levels recorded).
    static func sameDb(_ got: Double, _ want: Double) -> Bool { near(got.bitPattern, want.bitPattern, 4) }

    /// A recorded row and a played one: the same, but for the last bits of a level on the Mac. A level the VAD smooths
    /// carries the difference from one row to the next, so a row is given a little more than one level is.
    static func sameRow(_ got: STPyJSON, _ want: STPyJSON) -> Bool {
        switch (got, want) {
        case (.array(let a), .array(let b)): return a.count == b.count && zip(a, b).allSatisfy(sameRow)
        case (.string(let a), .string(let b)) where a != b && a.count == 16 && b.count == 16:
            guard let x = UInt64(a, radix: 16), let y = UInt64(b, radix: 16) else { return false }
            return near(x, y, 16)
        default: return got == want
        }
    }

    /// Two doubles' bits within `steps` of each other; on Linux, where the fixtures come from, only the same bits.
    static func near(_ a: UInt64, _ b: UInt64, _ steps: UInt64) -> Bool {
        #if os(Linux)
        return a == b
        #else
        return (a > b ? a - b : b - a) <= steps
        #endif
    }
}
