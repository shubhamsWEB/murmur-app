// Providers/OpenAIRealtime.swift and Providers/GeminiComputerUse.swift held to the fixtures the Rust ports are held
// to (shell/starling/clients/brain/agent/tests/fixtures/openai_realtime.json and gemini_computer_use.json, recorded
// from the Python by docs/starling-port/recorders/). Realtime: every text frame sent, byte for byte, through a scripted
// socket. Computer use: the helpers, every action on macOS and Windows, the request bodies byte for byte as httpx sent
// them, and whole streams against a stub HTTP transport. Keys are made-up test strings.

import Foundation
import XCTest
@testable import StarlingBrain

final class OpenAIRealtimeTests: XCTestCase {
    final class FakeWs: LiveWsConnection, @unchecked Sendable {
        let lock = NSLock()
        var replies: [String]
        var sent: [String] = []
        init(_ replies: [String]) { self.replies = replies }
        func send(_ text: String) async throws { lock.lock(); sent.append(text); lock.unlock() }
        func recv() async throws -> String {
            lock.lock()
            defer { lock.unlock() }
            if replies.isEmpty { throw PyException("RuntimeError", "script ran out") }
            return replies.removeFirst()
        }
        func close() async {}
    }

    let frames = [Frame(Data([0xFF, 0xD8] + Array("jpeg-one".utf8)), 64, 40, 0), Frame(Data(0..<40), 32, 20, 0)]
    var tools: [ToolSpec] {
        [ToolSpec(name: "lookup", description: "Look a word up \u{e9}", parameters: [
            "properties": ["word": ["type": "string"]], "required": ["word"], "type": "object",
        ]), ToolSpec(name: "noop", description: "Nothing")]
    }

    func testEveryCaseMatchesThePython() async throws {
        let cases = try ProvidersFixtures.load("openai_realtime")["cases"].list
        XCTAssertEqual(cases.count, 70)
        for (i, row) in cases.enumerated() {
            let c = row["case"]
            let replies = c["replies"].list.map { r -> String in
                if case .str(let s) = r { return s }
                return STDecideStructured.dumps(r)
            }
            let ws = FakeWs(replies)
            let request = Locked<LiveWsRequest?>(nil)
            let p = OpenAIRealtime(c["model"].string ?? "gpt-realtime-2.1", apiKey: c["key"].string,
                                   baseUrl: c["base_url"].string ?? "https://api.openai.com/v1")
            p.connector = { req in request.value = req; return ws }
            let envKey = c["env_key"].string
            p.environment = { envKey.map { ["OPENAI_API_KEY": $0] } ?? [:] }
            let ms = c["messages"].list.map { Message(role: $0[0].text, content: $0[1].text) }
            let images = Array(frames.prefix(c["images"].intValue ?? 0))
            let tl = Array(tools.prefix(c["tools"].intValue ?? 0))
            var audio: AsyncStream<Data>?
            if case .list(let chunks) = c["audio"] {
                audio = AsyncStream { cont in
                    for ch in chunks { cont.yield(Data(ch.list.map { UInt8($0.intValue!) })) }
                    cont.finish()
                }
            }
            var yielded: [PyValue] = []
            var failure: PyValue = .none
            do {
                for try await chunk in p.stream(ms, images: images, tools: tl, maxTokens: c["max_tokens"].intValue ?? 800,
                                                audio: audio) {
                    yielded.append(.str(chunk.text))
                }
            } catch {
                let e = error as? STPyError
                failure = ["type": .str(e?.pyTypeName ?? "\(type(of: error))"), "message": .str(e?.pyMessage ?? "\(error)")]
            }
            let req = request.value
            let label = "case \(i): \(c.pyRepr)"
            XCTAssertEqual(PyValue.str(p.name), row["name"], label)
            XCTAssertEqual(PyValue.str(p.baseUrl), row["base_url"], label)
            XCTAssertEqual(req.map { PyValue.str($0.url) } ?? .none, row["url"], label)
            XCTAssertEqual(req.map { PyValue.list($0.headers.map { [.str($0.0), .str($0.1)] }) } ?? .none, row["headers"], label)
            XCTAssertEqual(req?.proxy.map { PyValue.bool($0) } ?? .none, row["proxy"], label)
            XCTAssertEqual(ws.sent, row["sent"].list.map(\.text), label)
            XCTAssertEqual(PyValue.list(yielded), row["yielded"], label)
            XCTAssertEqual(failure, row["error"], label)
            XCTAssertEqual(PyValue.bool(p.timing?.doneAt != nil), row["done_marked"], label)
            XCTAssertEqual(PyValue.bool(p.timing?.firstTokenAt != nil), row["token_marked"], label)
            XCTAssertEqual(PyValue.bool(p.timing?.headersAt != nil), row["headers_marked"], label)
        }
    }

    func testTheRegistryBuildsIt() throws {
        let p = try STProviders.getProvider("openai-realtime:gpt-realtime-2.1", Config())
        XCTAssertEqual(p.name, "openai-realtime:gpt-realtime-2.1")
        XCTAssertTrue(p.supportsImages && p.supportsAudioIn)
        XCTAssertEqual((try STProviders.getProvider("realtime:x", Config()) as? OpenAIRealtime)?.url,
                       "wss://api.openai.com/v1/realtime?model=x")
    }
}

final class GeminiComputerUseTests: XCTestCase {
    typealias CU = STProvidersGeminiComputerUse

    /// The fixture's `{"$float": "nan"}` tags back to floats.
    static func untag(_ v: PyValue) -> PyValue {
        switch v {
        case .dict(let d) where d.count == 1 && d["$float"] != nil:
            switch d["$float"]!.text {
            case "nan": return .float(.nan)
            case "inf": return .float(.infinity)
            default: return .float(-.infinity)
            }
        case .dict(let d): return .dict(PyValueDict(d.items.map { ($0.0, untag($0.1)) }))
        case .list(let l): return .list(l.map(untag))
        default: return v
        }
    }

    static let fixture: PyValue? = (try? ProvidersFixtures.load("gemini_computer_use")).map(untag)

    func fx() throws -> PyValue { try XCTUnwrap(Self.fixture) }

    let frames = [Frame(Data([0xFF, 0xD8] + Array("jpeg-one".utf8)), 640, 400, 0), Frame(Data(0..<30), 1512, 982, 0)]
    var tools: [ToolSpec] {
        [ToolSpec(name: "lookup", description: "Look up", parameters: [
            "properties": ["q": ["type": "string"]], "required": ["q"], "type": "object",
        ]), ToolSpec(name: "noop", description: "Nothing")]
    }

    func messages(_ kind: String) -> [Message] {
        let rows: [(String, String)]
        switch kind {
        case "su": rows = [("system", "SYSTEM"), ("user", "Task: open a tab")]
        case "full": rows = [("system", "A"), ("system", ""), ("system", "B"), ("user", "u1"), ("assistant", "a1"),
                             ("user", "u2")]
        case "ends_model": rows = [("system", "S"), ("user", "u"), ("assistant", "a")]
        case "system_only": rows = [("system", "S")]
        default: rows = []
        }
        return rows.map { Message(role: $0.0, content: $0.1) }
    }

    func onWindows<T>(_ windows: Bool, _ body: () throws -> T) rethrows -> T {
        let saved = STActKeys.hostIsWindows
        STActKeys.hostIsWindows = windows
        defer { STActKeys.hostIsWindows = saved }
        return try body()
    }

    func result(_ body: () throws -> Int) -> PyValue {
        do { return ["ok": .int(try body())] } catch {
            return ["error": ["type": "ValueError", "message": .str("\(error)")]]
        }
    }

    /// Equality that treats NaN as equal to itself (echoed inputs).
    func same(_ a: PyValue, _ b: PyValue) -> Bool { a.pyRepr == b.pyRepr }

    func testHelpersMatchThePython() throws {
        let h = try fx()["helpers"]
        for r in h["quote_arg"].list { XCTAssertEqual(CU.quoteArg(r[0].text), r[1].text) }
        for r in h["format_say"].list { XCTAssertEqual(CU.formatSay(r[0].text), r[1].text) }
        for r in h["denormalize_coord"].list {
            let got = result { try CU.denormalizeCoord(r[0], r[1].intValue!) }
            XCTAssertTrue(same(got, r[2]), "\(r.pyRepr): \(got.pyRepr)")
        }
        for r in h["denormalize_magnitude"].list {
            let got = result { try CU.denormalizeMagnitude(r[0], r[1].intValue!) }
            XCTAssertTrue(same(got, r[2]), "\(r.pyRepr): \(got.pyRepr)")
        }
        for (platform, windows) in [("macos", false), ("windows", true)] {
            onWindows(windows) {
                for r in h["normalize_gemini_key"][platform].list {
                    XCTAssertEqual(CU.normalizeGeminiKey(r[0].text), r[1].string, "\(platform) \(r[0].pyRepr)")
                }
            }
        }
        let c = try fx()["constants"]
        XCTAssertEqual(c["DEFAULT_MODEL"].text, CU.DEFAULT_MODEL)
        XCTAssertEqual(c["DEFAULT_BASE_URL"].text, CU.DEFAULT_BASE_URL)
        XCTAssertEqual(c["aliases"].dict!.items.map { "\($0.0)=\($0.1.text)" }, CU.keyAliases.map { "\($0.0)=\($0.1)" })
    }

    func testEveryActionMatchesThePython() throws {
        let rows = try fx()["actions"].list
        XCTAssertEqual(rows.count, 945)
        var failures = 0
        for row in rows {
            let (name, args) = (row["name"].text, row["args"])
            let (w, h) = (row["width"].intValue!, row["height"].intValue!)
            for (platform, windows) in [("macos", false), ("windows", true)] {
                let got = onWindows(windows) { CU.actionToLines(name, args, width: w, height: h) }
                if got != row[platform].list.map(\.text) {
                    failures += 1
                    XCTFail("\(platform) \(name) \(args.pyRepr) \(w)x\(h): \(got) vs \(row[platform].pyRepr)")
                }
            }
            if row.has("no_confirmation_block") {
                let got = onWindows(false) {
                    CU.actionToLines(name, args, width: w, height: h, requireConfirmationBlocks: false)
                }
                XCTAssertEqual(got, row["no_confirmation_block"].list.map(\.text), name)
            }
            if failures > 20 { break }
        }
    }

    func testPayloadsMatchThePythonByteForByte() throws {
        for row in try fx()["payloads"].list {
            let o = row["options"]
            var opts = CU.PayloadOptions()
            if let n = o["max_tokens"].intValue { opts.maxTokens = n }
            if let e = o["environment"].string { opts.environment = e }
            if o.has("excluded_predefined_functions") { opts.excludedPredefinedFunctions = o["excluded_predefined_functions"].list.map(\.text) }
            if let b = o["enable_prompt_injection_detection"].boolValue { opts.enablePromptInjectionDetection = b }
            if o.has("thinking_level") { opts.thinkingLevel = o["thinking_level"].string }
            let body = CU.buildPayload(messages(row["messages"].text), Array(frames.prefix(row["images"].intValue!)),
                                       tools: Array(tools.prefix(row["tools"].intValue!)), opts)
            XCTAssertEqual(PyValue.dict(body), row["body"], row.pyRepr)
            XCTAssertEqual(STProvidersPyjson.dumps(.dict(body)), row["body_text"].text)
        }
    }

    func testStreamsMatchThePython() async throws {
        defer { STProvidersHTTP.transport = nil }
        for (i, row) in try fx()["streams"].list.enumerated() {
            let c = row["case"]
            let responses = row["responses"].list.map { r -> (Int, [(String, String)], [Data]) in
                (r["status"].intValue!, [("content-type", r["ctype"].string ?? "text/event-stream")],
                 [Data(r["body"].text.utf8)])
            }
            let stub = StubTransport { _, n in responses[min(n, responses.count) - 1] }
            STProvidersHTTP.transport = stub
            let key: String? = c.has("key") ? c["key"].string : "test-gemini-key-0001"
            let thinking: GeminiComputerUseProvider.Thinking = c.has("thinking") ? .level(c["thinking"].string) : .auto
            let p = GeminiComputerUseProvider(c["model"].string ?? CU.DEFAULT_MODEL, apiKey: key,
                                              baseUrl: c["base_url"].string ?? CU.DEFAULT_BASE_URL, thinking: thinking)
            if c["no_block"].boolValue == true { p.requireConfirmationBlocks = false }
            let info = row["provider"]
            XCTAssertEqual(PyValue.str(p.name), info["name"], "stream \(i)")
            XCTAssertEqual(PyValue.str(p.model), info["model"], "stream \(i)")
            XCTAssertEqual(PyValue.str(p.baseUrl), info["base_url"], "stream \(i)")
            XCTAssertEqual(p.thinkingLevel.map { PyValue.str($0) } ?? .none, info["thinking_level"], "stream \(i)")
            let ms = messages(c["messages"].string ?? "su")
            let images = Array(frames.prefix(c["images"].intValue ?? 0))
            let tl = Array(tools.prefix(c["tools"].intValue ?? 0))
            for (t, want) in row["turns"].list.enumerated() {
                var yielded: [PyValue] = []
                var failure: PyValue = .none
                do {
                    for try await chunk in p.stream(ms, images: images, tools: tl, maxTokens: 800) {
                        yielded.append(.str(chunk.text))
                    }
                } catch {
                    let e = error as? STPyError
                    failure = ["type": .str(e?.pyTypeName ?? "\(type(of: error))"), "message": .str(e?.pyMessage ?? "\(error)")]
                }
                let label = "stream \(i) turn \(t) \(c.pyRepr)"
                XCTAssertEqual(PyValue.list(yielded), want["yielded"], label)
                XCTAssertEqual(failure, want["error"], label)
                XCTAssertEqual(p.timing?.inputTokens.map { PyValue.int($0) } ?? .none, want["input_tokens"], label)
                XCTAssertEqual(p.timing?.outputTokens.map { PyValue.int($0) } ?? .none, want["output_tokens"], label)
                XCTAssertEqual(PyValue.bool(p.timing?.doneAt != nil), want["done"], label)
                XCTAssertEqual(p.thinkingLevel.map { PyValue.str($0) } ?? .none, want["thinking_level_after"], label)
            }
            let seen = stub.seen
            let want = row["requests"].list
            XCTAssertEqual(seen.count, want.count, "stream \(i)")
            for (r, w) in zip(seen, want) {
                XCTAssertEqual(r.url, w["url"].text, "stream \(i)")
                XCTAssertEqual(r.header("x-goog-api-key"), w["headers"]["x-goog-api-key"].string, "stream \(i)")
                XCTAssertEqual(r.header("content-type"), w["headers"]["content-type"].string, "stream \(i)")
                XCTAssertEqual(String(decoding: r.body, as: UTF8.self), w["body_text"].text, "stream \(i)")
            }
        }
    }

    func testTheRegistryBuildsIt() throws {
        let p = try STProviders.getProvider("gemini-computer-use:gemini-4-neon", Config())
        XCTAssertEqual(p.name, "gemini-computer-use:gemini-4-neon")
        XCTAssertEqual(p.coordinateSpace, "pixels")
        XCTAssertTrue(p.supportsImages && !p.supportsAudioIn)
    }
}
