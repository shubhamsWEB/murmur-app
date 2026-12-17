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
    /// Apple's libm may round the last bit the other way.
    static func sameDb(_ got: Double, _ want: Double) -> Bool {
        #if os(Linux)
        return got.bitPattern == want.bitPattern
        #else
        let a = Int64(bitPattern: got.bitPattern), b = Int64(bitPattern: want.bitPattern)
        return abs(a - b) <= 1
        #endif
    }
}
