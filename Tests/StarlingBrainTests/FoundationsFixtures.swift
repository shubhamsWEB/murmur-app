// Test support for the foundation modules' ports (Starling @ e369e3e, MIT): reads the fixtures recorded from the Python
// (docs/starling-port/recorders/) out of shell/starling/clients/brain/agent/tests/fixtures/, found from #filePath (with
// symlinks resolved, so it works in Murmur's tree and in a Linux dev package that links the tests in).

import Foundation
import XCTest
@testable import StarlingBrain

enum FoundationsFixtures {
    static func directory() throws -> URL {
        var dir = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = dir.appendingPathComponent("shell/starling/clients/brain/agent/tests/fixtures")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            dir = dir.deletingLastPathComponent()
        }
        throw CocoaError(.fileNoSuchFile)
    }

    /// The fixture `<name>.json`, read with Python's JSON rules (key order and int/float kept).
    static func load(_ name: String) throws -> STPyJSON {
        let url = try directory().appendingPathComponent(name + ".json")
        let data = try Data(contentsOf: url)
        return try STPy.jsonLoads(String(decoding: data, as: UTF8.self))
    }

    static func strings(_ v: STPyJSON?) -> [String] { (v?.array ?? []).compactMap(\.string) }

    static func env(_ v: STPyJSON?) -> [String: String] {
        var out: [String: String] = [:]
        for (k, x) in v?.object ?? STPyDict() { out[k] = x.string ?? "" }
        return out
    }

    /// A short label for a failing case.
    static func label(_ v: STPyJSON) -> String {
        let s = STPy.jsonDumps(v)
        return STPy.len(s) > 300 ? STPy.slice(s, 0, 300) + "..." : s
    }

    /// A fresh scratch folder.
    static func tempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ffb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
