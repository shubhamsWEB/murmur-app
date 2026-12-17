// Starling's (MIT) provider tests that are about behaviour rather than one request or reply, ported: a stream sends
// nothing until it is read (an async generator), Gemini keeps its thinking setting when the fallback request is
// cancelled (test_providers.py), the fake's timing and delays, post_json and list_models, transport errors keep
// httpx's class and host; then Murmur's additions (the app's key lookup as the fallback after the environment, a
// vendor name of the app's own for the OpenAI-compatible adapter with a bearer token; Murmur Cloud itself is built in:
// SarvamTests); and the URLSession transport against a local HTTP server
// (test_http_client_loops.py: a loopback base URL skips the proxy, a remote one uses it; SSE as it is written; no
// redirects; a refused connection is a ConnectError naming the host).

import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import StarlingBrain
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class ProvidersBehaviourTests: XCTestCase {
    static let touched = ["OPENROUTER_API_KEY", "GEMINI_API_KEY", "ANTHROPIC_API_KEY", "CLAUDE_API_KEY", "OPENAI_API_KEY",
                          "http_proxy", "HTTP_PROXY"]
    var saved: [(String, String?)] = []

    override func setUp() {
        saved = Self.touched.map { ($0, ProcessInfo.processInfo.environment[$0]) }
    }

    override func tearDown() {
        STProvidersHTTP.transport = nil
        STProvidersBase.keyLookup = nil
        STProviders.unregisterVendor("acme-cloud")
        for (n, v) in saved { ProvidersFixtures.setEnv(n, v) }
    }

    let frame = Frame(Data("jpg".utf8), 4, 2, 0)

    func testAStreamSendsNothingUntilRead() async throws {
        ProvidersFixtures.setEnv("OPENROUTER_API_KEY", "test-openrouter-key-0006")
        let stub = StubTransport { _, _ in (200, [], [sseBody([["choices": [["delta": ["content": "wait 5\n"]]]]])]) }
        STProvidersHTTP.transport = stub
        let p = try STProviders.getProvider("openrouter:a/b", Config())
        let s = p.stream([Message(role: "user", content: "go")], images: [], tools: [], maxTokens: 50)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(stub.seen.count, 0, "a request before the stream was read")
        var it = s.makeAsyncIterator()
        let first = try await it.next()
        XCTAssertEqual(first?.text, "wait 5\n")
        XCTAssertEqual(stub.seen.count, 1)
    }

    /// The first request answers 400; the fallback request never answers until cancelled.
    final class HangSecond: HTTPTransport, @unchecked Sendable {
        let inner: StubTransport
        private let lock = NSLock()
        private var n = 0
        init(_ inner: StubTransport) { self.inner = inner }
        private func next() -> Int { lock.lock(); defer { lock.unlock() }; n += 1; return n }
        func send(_ request: HTTPRequest) async throws -> HTTPResponse {
            let k = next()
            let resp = try await inner.send(request)
            if k == 2 {
                try await Task.sleep(nanoseconds: 60_000_000_000)
            }
            return resp
        }
    }

    func testGeminiFailedFallbackKeepsThinkingForTheNextTurn() async throws {
        ProvidersFixtures.setEnv("GEMINI_API_KEY", "test-gemini-key-0003")
        let stub = StubTransport { _, n in
            if n == 1 { return (400, [], [Data(#"{"error": {"message": "Invalid request"}}"#.utf8)]) }
            return (200, [], [sseBody([["candidates": [["content": ["parts": [["text": "ready"]]]]]]])])
        }
        STProvidersHTTP.transport = HangSecond(stub)
        let p = try XCTUnwrap(try STProviders.getProvider("gemini:gemini-4-neon", Config()) as? GeminiProvider)
        let msgs = [Message(role: "system", content: "sys"), Message(role: "user", content: "do it")]
        let reader = Task { await collect(p.stream(msgs, images: [frame])) }
        for _ in 0..<100 where stub.seen.count < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        reader.cancel()
        _ = await reader.value
        XCTAssertEqual(stub.seen.count, 2)
        XCTAssertEqual(p.thinking, ["thinkingLevel": "low"])
        let (chunks, error) = await collect(p.stream(msgs, images: [frame]))
        XCTAssertNil(error)
        XCTAssertEqual(chunks.map(\.text), ["ready"])
        let seen = stub.seen
        XCTAssertEqual(seen.count, 3)
        XCTAssertEqual(seen[2].body, seen[0].body)
        XCTAssertFalse(String(decoding: seen[1].body, as: UTF8.self).contains("thinkingConfig"))
    }

    func testTheFakeMarksItsTimingAndWaitsItsDelays() async {
        let p = FakeProvider("bench", script: ["click 1 2\n"], chunk: 4, delayS: 0.02, firstTokenS: 0.1)
        let t0 = Date()
        let (chunks, error) = await collect(p.stream([Message(role: "user", content: "go")]))
        XCTAssertNil(error)
        XCTAssertEqual(chunks.map(\.text), ["clic", "k 1 ", "2\n"])
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(t0), 0.16)
        let t = p.timing!
        XCTAssertGreaterThanOrEqual(t.headersAt! - t.requestStart, 0.09)
        XCTAssert(t.firstTokenAt! >= t.headersAt! && t.doneAt! >= t.firstTokenAt!)
        XCTAssertEqual(p.calls.count, 1)
    }

    func testPostJsonReturnsTheReplyOrAScrubbedError() async throws {
        let stub = StubTransport { r, _ in
            switch r.url {
            case "https://api.example.com/ok": return (200, [], [Data(#"{"answers": [1, 2.5, NaN]}"#.utf8)])
            case "https://api.example.com/bad":
                return (500, [], [Data(#"{"error": {"message": "boom", "code": "e"}, "user": "x"}"#.utf8)])
            default: return (200, [("content-type", "text/html")], [Data("<html>".utf8)])
            }
        }
        STProvidersHTTP.transport = stub
        let ok = try await STProvidersHTTP.postJsonValue("https://api.example.com/ok", headers: [], payload: ["q": 1],
                                                         timeout: 10)
        XCTAssertEqual(ok.pyRepr, "{'answers': [1, 2.5, nan]}")
        let r = stub.seen[0]
        XCTAssertEqual(r.timeout, .all(10))
        XCTAssertEqual(r.header("content-type"), "application/json")
        XCTAssertEqual(r.header("user-agent"), "starling/0.1")
        XCTAssertEqual(String(decoding: r.body, as: UTF8.self), #"{"q":1}"#)
        do {
            _ = try await STProvidersHTTP.postJsonValue("https://api.example.com/bad", headers: [], payload: [:])
            XCTFail("no error")
        } catch let e as ProviderError {
            XCTAssertEqual(e.message, "HTTP 500 from api.example.com: boom (e)")
        }
        do {
            _ = try await STProvidersHTTP.postJsonValue("https://api.example.com/html", headers: [], payload: [:])
            XCTFail("no error")
        } catch let e as PyJSONDecodeError {
            XCTAssertEqual(e.pyTypeName, "JSONDecodeError")
            XCTAssertEqual(e.description, "Expecting value: line 1 column 1 (char 0)")
        }
    }

    func testOpenRouterListModelsReadsThePublicList() async throws {
        let stub = StubTransport { r, _ in
            r.url.hasSuffix("/api/v1/models") ? (200, [], [Data(#"{"data": [{"id": "a/b"}]}"#.utf8)]) : (503, [], [Data("{}".utf8)])
        }
        STProvidersHTTP.transport = stub
        let models = try await STProvidersOpenRouter.listModels("https://openrouter.ai/api/v1")
        XCTAssertEqual(models, [["id": "a/b"]])
        XCTAssertNil(stub.seen[0].header("authorization"))
        do {
            _ = try await STProvidersOpenRouter.listModels("https://down.example/v1")
            XCTFail("no error")
        } catch let e as HTTPError {
            XCTAssertEqual(e.pyTypeName, "HTTPStatusError")
            XCTAssertEqual(e.message, "Server error '503 Service Unavailable' for url 'https://down.example/v1/models'\n"
                + "For more information check: https://developer.mozilla.org/en-US/docs/Web/HTTP/Status/503")
        }
    }

    func testTransportErrorsKeepTheirClassAndHost() async throws {
        STProvidersHTTP.transport = StubTransport { r, _ in
            throw HTTPError(.connectError, "All connection attempts failed", url: r.url)
        }
        ProvidersFixtures.setEnv("ANTHROPIC_API_KEY", "test-anthropic-key-0001")
        let p = try STProviders.getProvider("anthropic:m", Config())
        let (_, error) = await collect(p.stream([Message(role: "user", content: "go")]))
        let e = try XCTUnwrap(error as? HTTPError)
        XCTAssertEqual(e.pyTypeName, "ConnectError")
        XCTAssertEqual(e.requestHost, "api.anthropic.com")
        XCTAssertEqual(STRedact.errorText(e), "ConnectError: All connection attempts failed (api.anthropic.com)")
    }

    func testTheAppsKeyIsTheFallbackAfterTheEnvironment() async throws {
        let stub = StubTransport { _, _ in (200, [], [sseBody([["type": "message_stop"]])]) }
        STProvidersHTTP.transport = stub
        ProvidersFixtures.setEnv("ANTHROPIC_API_KEY", nil)
        ProvidersFixtures.setEnv("CLAUDE_API_KEY", nil)
        STProvidersBase.keyLookup = { $0 == "anthropic" ? "keychain-anthropic-key" : nil }
        _ = await collect(try STProviders.getProvider("anthropic:m", Config()).stream([Message(role: "user", content: "go")]))
        XCTAssertEqual(stub.seen[0].header("x-api-key"), "keychain-anthropic-key")
        // The environment, as the Python reads it, comes first.
        ProvidersFixtures.setEnv("ANTHROPIC_API_KEY", "env-anthropic-key-0001")
        _ = await collect(try STProviders.getProvider("anthropic:m", Config()).stream([Message(role: "user", content: "go")]))
        XCTAssertEqual(stub.seen[1].header("x-api-key"), "env-anthropic-key-0001")
        // OpenAI Responses reads its key at call time: the app's, when no OPENAI_API_KEY is set.
        ProvidersFixtures.setEnv("OPENAI_API_KEY", nil)
        STProvidersBase.keyLookup = { $0 == "openai" ? "keychain-openai-key" : nil }
        let stub2 = StubTransport { _, _ in (200, [], [sseBody([["type": "response.completed", "response": [:]]])]) }
        STProvidersHTTP.transport = stub2
        _ = await collect(try STProviders.getProvider("openai:gpt-6-luna", Config()).stream([Message(role: "user", content: "go")]))
        XCTAssertEqual(stub2.seen[0].header("authorization"), "Bearer keychain-openai-key")
    }

    func testAnAppVendorIsAnOpenAICompatibleVendorWithABearerToken() async throws {
        let stub = StubTransport { _, _ in (200, [], [sseBody([["choices": [["delta": ["content": "click 1 2\n"]]]]])]) }
        STProvidersHTTP.transport = stub
        STProviders.registerVendor("acme-cloud", "openai_compatible")
        STProvidersBase.keyLookup = { $0 == "acme-cloud" ? "acme-token-0001" : nil }
        let cfg = Config()
        cfg.baseUrls["acme-cloud"] = "https://cloud.acme.example/api/v1/"
        cfg.keyEnvs["acme-cloud"] = []
        let p = try STProviders.getProvider("acme-cloud:acme-1", cfg)
        XCTAssertEqual(p.name, "acme-cloud:acme-1")
        let (chunks, error) = await collect(p.stream([Message(role: "user", content: "go")], images: [frame]))
        XCTAssertNil(error)
        XCTAssertEqual(chunks.map(\.text), ["click 1 2\n"])
        let r = stub.seen[0]
        XCTAssertEqual(r.url, "https://cloud.acme.example/api/v1/chat/completions")
        XCTAssertEqual(r.header("authorization"), "Bearer acme-token-0001")
        // Python's table is unchanged; a known name cannot be taken over.
        STProviders.registerVendor("openai", "fake")
        XCTAssert(try STProviders.getProvider("openai:gpt-6-luna", cfg) is OpenAIResponses)
    }

    // MARK: URLSession against a local server

    /// A loopback HTTP/1.1 server on a background thread; each request's target (an absolute URL when proxied).
    final class LocalServer: @unchecked Sendable {
        let fd: Int32
        let port: Int
        private let lock = NSLock()
        private var targets: [String] = []
        var seen: [String] { lock.lock(); defer { lock.unlock() }; return targets }

        init() throws {
            #if os(Linux)
            let sock = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            #else
            let sock = socket(AF_INET, SOCK_STREAM, 0)
            #endif
            var one: Int32 = 1
            setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            addr.sin_port = 0
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            // The socket call by its module: inside a test case, a bare `bind` is NSObject's bindings method.
            #if os(Linux)
            _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Glibc.bind(sock, $0, len) } }
            #else
            _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(sock, $0, len) } }
            #endif
            listen(sock, 16)
            _ = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) }
            }
            fd = sock
            port = Int(UInt16(bigEndian: addr.sin_port))
            Thread.detachNewThread { [self] in
                while true {
                    let c = accept(sock, nil, nil)
                    if c < 0 { return }
                    Thread.detachNewThread { self.handle(c) }
                }
            }
        }

        func send(_ c: Int32, _ s: String) { _ = s.withCString { write(c, $0, strlen($0)) } }

        func handle(_ c: Int32) {
            defer { close(c) }
            var buf = [UInt8](repeating: 0, count: 65536)
            var data = [UInt8]()
            while !String(decoding: data, as: UTF8.self).contains("\r\n\r\n") {
                let n = read(c, &buf, buf.count)
                if n <= 0 { return }
                data += buf[0..<n]
            }
            let head = String(decoding: data, as: UTF8.self)
            let target = head.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            lock.lock(); targets.append(target); lock.unlock()
            let proxied = target.hasPrefix("http://")
            let path = proxied ? "/" + target.split(separator: "/", maxSplits: 3).dropFirst(3).joined() : target
            switch path {
            case "/v1/chat/completions":
                send(c, "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n")
                for text in ["click 1 ", "2\\n", "done \\\"ok\\\"\\n"] {
                    send(c, "data: {\"choices\": [{\"delta\": {\"content\": \"\(text)\"}}]}\n\n")
                    usleep(30000)
                }
                send(c, "data: [DONE]\n\n")
            case "/redirect":
                send(c, "HTTP/1.1 302 Found\r\nlocation: /json\r\ncontent-length: 0\r\nconnection: close\r\n\r\n")
            default:
                let body = proxied ? #"{"proxy": true}"# : #"{"proxy": false}"#
                send(c, "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: \(body.utf8.count)\r\nconnection: close\r\n\r\n\(body)")
            }
        }

        func stop() { shutdown(fd, Int32(SHUT_RDWR)); close(fd) }
    }

    func testURLSessionTransportAgainstALocalServer() async throws {
        let server = try LocalServer()
        defer { server.stop() }
        let local = "http://127.0.0.1:\(server.port)"
        STProvidersHTTP.transport = nil
        STProvidersHTTP.acloseAll()
        ProvidersFixtures.setEnv("http_proxy", local)
        ProvidersFixtures.setEnv("HTTP_PROXY", local)
        defer { STProvidersHTTP.acloseAll() }
        // A loopback base URL skips the proxy.
        let direct = try await STProvidersHTTP.postJsonValue("\(local)/chat", headers: [], payload: [:])
        XCTAssertEqual(direct, ["proxy": false])
        // SSE arrives as it is written, through an adapter.
        let p = OpenAICompatibleProvider("m", apiKey: nil, baseUrl: "\(local)/v1")
        let (chunks, error) = await collect(p.stream([Message(role: "user", content: "go")], images: [], tools: [], maxTokens: 50))
        XCTAssertNil(error)
        XCTAssertEqual(chunks.map(\.text), ["click 1 ", "2\n", "done \"ok\"\n"])
        let t = p.timing!
        XCTAssert(t.firstTokenAt! + 0.04 < t.doneAt!, "the reply was read as it came")
        // Redirects are not followed.
        let r = try await STProvidersHTTP.client(local).get("\(local)/redirect")
        XCTAssertEqual(r.statusCode, 302)
        // A refused connection is a ConnectError naming the host.
        do {
            _ = try await STProvidersHTTP.postJsonValue("http://127.0.0.1:9/x", headers: [], payload: [:])
            XCTFail("no error")
        } catch let e as HTTPError {
            XCTAssertEqual(e.pyTypeName, "ConnectError")
            XCTAssertEqual(e.requestHost, "127.0.0.1")
        }
        // A remote base URL uses the proxy (the environment's, as libcurl and URLSession read it).
        let remote = try? await STProvidersHTTP.postJsonValue("http://model.invalid/chat", headers: [], payload: [:])
        if let remote {
            XCTAssertEqual(remote, ["proxy": true])
        } else {
            print("ProvidersBehaviourTests: this URLSession does not read http_proxy from the environment")
        }
        XCTAssertFalse(server.seen.contains { $0.hasPrefix("http://127.0.0.1") }, "\(server.seen)")
    }
}
