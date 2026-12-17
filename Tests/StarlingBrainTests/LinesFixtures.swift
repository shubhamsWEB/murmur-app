// Test support for the ports of starling/commands.py, elements.py, draw.py and instant.py (Starling @ e369e3e, MIT):
// reads the fixtures recorded from the Python (docs/starling-port/recorders/) out of
// shell/starling/clients/brain/agent/tests/fixtures/, and Starling's own line fixture
// (shell/starling/clients/brain/lines/tests/fixtures/lines_cases.json), found from #filePath with symlinks resolved, so
// it works in Murmur's tree and in a Linux dev package that links the tests in.

import Foundation
import XCTest
@testable import StarlingBrain

enum LinesFixtures {
    static func find(_ relative: String) throws -> URL {
        var dir = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = dir.appendingPathComponent(relative)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            dir = dir.deletingLastPathComponent()
        }
        throw CocoaError(.fileNoSuchFile)
    }

    static func read(_ url: URL) throws -> STPyJSON {
        try STPy.jsonLoads(String(decoding: try Data(contentsOf: url), as: UTF8.self))
    }

    /// `<name>.json` of the brain's fixtures, read with Python's JSON rules (key order and int/float kept).
    static func load(_ name: String) throws -> STPyJSON {
        try read(find("shell/starling/clients/brain/agent/tests/fixtures/\(name).json"))
    }

    /// Starling's line fixture (the Rust line parser's parity cases).
    static func linesCases() throws -> STPyJSON {
        try read(find("shell/starling/clients/brain/lines/tests/fixtures/lines_cases.json"))
    }

    /// Python's `==` would take 1 for 1.0 and True: compare the JSON text instead (sorted keys), so an int where the
    /// Python has a float fails.
    static func same(_ a: STPyJSON, _ b: STPyJSON) -> Bool {
        STPy.jsonDumps(a, ensureAscii: false, sortKeys: true) == STPy.jsonDumps(b, ensureAscii: false, sortKeys: true)
    }

    static func show(_ v: STPyJSON) -> String {
        let s = STPy.jsonDumps(v, ensureAscii: false, sortKeys: true)
        return STPy.len(s) > 400 ? STPy.slice(s, 0, 400) + "..." : s
    }

    static func json(_ p: Parsed?) -> STPyJSON { p?.json ?? .null }

    static func strings(_ v: STPyJSON?) -> [String] { (v?.array ?? []).compactMap(\.string) }

    static func int(_ v: STPyJSON?) -> Int? {
        switch v {
        case .int(let i)?: return i
        case .bool(let b)?: return b ? 1 : 0
        default: return nil
        }
    }

    static func sortedJSON(_ s: Set<String>) -> STPyJSON { .array(s.sorted().map(STPyJSON.string)) }

    /// Run `body` with the brain reading key names as on Windows (or a Mac), then restore the host.
    static func host<T>(windows: Bool, _ body: () throws -> T) rethrows -> T {
        let saved = STActKeys.hostIsWindows
        STActKeys.hostIsWindows = windows
        defer { STActKeys.hostIsWindows = saved }
        return try body()
    }

    /// An element table of a fixture: `{"table": id or null, "items": {"n": {...}}}`.
    static func elements(_ t: STPyJSON) -> CommandElements {
        var items: [Int: STPyJSON] = [:]
        var order: [(Int, STPyDict)] = []
        for (k, v) in t["items"]?.object ?? STPyDict() {
            items[Int(k)!] = v
            order.append((Int(k)!, v.object ?? STPyDict()))
        }
        if let id = t["table"]?.string { return ElementTable(id, 0, 0, 0, order) }
        return ElementMap(items)
    }
}
