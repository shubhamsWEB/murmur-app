#if os(macOS) && canImport(VoiceKit)
import XCTest
@testable import VoiceKit

/// Installing BlackHole: a Mac that won't let its sound be restarted must still end up with BlackHole installed.
@MainActor
final class VirtualMicTests: XCTestCase {
    func testARefusedSoundRestartDoesntFailTheInstall() {
        let command = VirtualMic.installCommand("/tmp/murmur blackhole/BlackHole2ch-0.7.1.pkg")
        // The package path is quoted, and only the installer decides whether the command fails.
        XCTAssertTrue(command.hasPrefix("/usr/sbin/installer -pkg '/tmp/murmur blackhole/BlackHole2ch-0.7.1.pkg' -target / && "))
        XCTAssertTrue(command.contains("kickstart -k system/com.apple.audio.coreaudiod"))
        XCTAssertTrue(command.contains("|| /usr/bin/killall coreaudiod"))
        XCTAssertTrue(command.hasSuffix("; true; }"))
    }
}
#endif
