import XCTest
@testable import StarlingBrain

/// The port's own tests sit beside this one, one file per Python module (`SafetyGateTests.swift`).
final class PortScaffoldTests: XCTestCase {
    func testModuleLoads() {
        XCTAssertTrue(true)
    }
}
