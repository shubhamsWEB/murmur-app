// Port of starling/platforms.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): the client's OS, from `platform` in session.create: macos, windows, linux.
//
// It decides which keyboard the planner writes for (ctrl shortcuts on Windows and Linux, where `cmd` is the Windows or
// Super key), which key combos the safety gate treats as deleting or as plain navigation, and which shell text it
// denies. A client that names no platform gets the brain's own OS.

import Foundation
import StarlingCore

/// Module-level names of starling/platforms.py.
public enum STPlatforms {
    /// PLATFORMS
    public static let platforms = ["macos", "windows", "linux"]
    /// PLATFORM_NAMES
    public static let platformNames = ["macos": "macOS", "windows": "Windows", "linux": "Linux"]

    /// `local_platform()`: the brain's own OS: Windows when it runs there, else macOS. (The brain's host is
    /// `STActKeys.hostIsWindows`, the Python's `sys.platform == "win32"`, which tests set.)
    public static func localPlatform() -> String { STActKeys.hostIsWindows ? "windows" : "macos" }

    /// `resolve_platform(platform)`: nil means the brain's own OS; anything else must be one of PLATFORMS (a ValueError
    /// "unknown platform 'x'" otherwise).
    public static func resolvePlatform(_ platform: String?) throws -> String {
        guard let platform else { return localPlatform() }
        if !platforms.contains(where: { STPy.eq($0, platform) }) {
            throw STPyValueError("unknown platform \(STPy.repr(platform))")
        }
        return platform
    }
}
