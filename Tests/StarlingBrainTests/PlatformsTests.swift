// Tests for Platforms.swift, the port of starling/platforms.py (Starling @ e369e3e, MIT), against the fixture
// foundations-rust recorded (docs/starling-port/recorders/platforms.py: every OS the brain may run on).

import Foundation
import XCTest
@testable import StarlingBrain

final class PlatformsTests: XCTestCase {
    override func tearDown() { STActKeys.hostIsWindows = false }

    func testPlatformsFixture() throws {
        let f = try FoundationsFixtures.load("platforms")
        XCTAssertEqual(STPlatforms.platforms, FoundationsFixtures.strings(f["platforms"]))
        for pair in f["platform_names"]!.array! {
            XCTAssertEqual(STPlatforms.platformNames[pair.array![0].string!], pair.array![1].string)
        }
        for c in f["cases"]!.array! {
            let host = c["host"]!.string!
            // The Python brain says "macos" for any host but win32.
            STActKeys.hostIsWindows = host == "win32"
            if let local = c["local_platform"]?.string {
                XCTAssertEqual(STPlatforms.localPlatform(), local, host)
                continue
            }
            let arg = c["arg"]?.string
            do {
                let out = try STPlatforms.resolvePlatform(arg)
                XCTAssertEqual(out, c["out"]?.string, FoundationsFixtures.label(c))
            } catch {
                XCTAssertEqual("\(error)", c["error"]?.string, FoundationsFixtures.label(c))
            }
        }
    }
}
