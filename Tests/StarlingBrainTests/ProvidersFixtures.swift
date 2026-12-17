// Test support for the providers' port (Starling @ e369e3e, MIT): reads the fixtures recorded from the Python
// (docs/starling-port/recorders/providers_*.py) out of shell/starling/clients/brain/agent/tests/fixtures/, found from
// #filePath (symlinks resolved), with this port's own Python-faithful JSON reader; and a stub HTTP transport.

import Foundation
import XCTest
@testable import StarlingBrain

enum ProvidersFixtures {
    static func directory() throws -> URL {
        var dir = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = dir.appendingPathComponent("shell/starling/clients/brain/agent/tests/fixtures")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            dir = dir.deletingLastPathComponent()
        }
        throw CocoaError(.fileNoSuchFile)
    }

    static func load(_ name: String) throws -> PyValue {
        let data = try Data(contentsOf: try directory().appendingPathComponent(name + ".json"))
        return try STProvidersPyjson.loads(String(decoding: data, as: UTF8.self))
    }

    /// Bytes of a recorded chunk: text, or {"b64": ...}.
    static func bytes(_ v: PyValue) -> Data {
        if case .str(let s) = v { return Data(s.utf8) }
        return Data(base64Encoded: v["b64"].text) ?? Data()
    }

    static func setEnv(_ name: String, _ value: String?) {
        if let value { setenv(name, value, 1) } else { unsetenv(name) }
    }
}

extension PyValue {
    subscript(key: String) -> PyValue { (try? get(key)).flatMap { $0 } ?? .none }
    subscript(index: Int) -> PyValue {
        if case .list(let l) = self, index < l.count { return l[index] }
        return .none
    }
    var text: String { string ?? "" }
    var list: [PyValue] { if case .list(let l) = self { return l }; return [] }
    var intValue: Int? { if case .int(let i) = self { return i }; return nil }
    var boolValue: Bool? { if case .bool(let b) = self { return b }; return nil }
    var isNone: Bool { self == .none }
}

/// Replies in order, the last one repeating, from a function of the request and its number; every request kept.
final class StubTransport: HTTPTransport, @unchecked Sendable {
    typealias Reply = @Sendable (HTTPRequest, Int) throws -> (Int, [(String, String)], [Data])
    private let lock = NSLock()
    private var requests: [HTTPRequest] = []
    let reply: Reply

    init(_ reply: @escaping Reply) { self.reply = reply }

    var seen: [HTTPRequest] { lock.lock(); defer { lock.unlock() }; return requests }

    private func record(_ r: HTTPRequest) -> Int {
        lock.lock()
        defer { lock.unlock() }
        requests.append(r)
        return requests.count
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let n = record(request)
        let (status, headers, chunks) = try reply(request, n)
        let (stream, cont) = AsyncThrowingStream<Data, Error>.makeStream()
        for c in chunks { cont.yield(c) }
        cont.finish()
        return HTTPResponse(statusCode: status, headers: headers, url: request.url, body: stream)
    }
}

func sseBody(_ events: [PyValue]) -> Data {
    var s = ""
    for e in events { s += "data: \(STProvidersPyjson.dumps(e))\n\n" }
    s += "data: [DONE]\n\n"
    return Data(s.utf8)
}

/// Read a provider's whole reply: its chunks and the error that ended it, if any.
func collect(_ stream: AsyncThrowingStream<StreamChunk, Error>) async -> ([StreamChunk], Error?) {
    var out: [StreamChunk] = []
    do {
        for try await c in stream { out.append(c) }
    } catch {
        return (out, error)
    }
    return (out, nil)
}
