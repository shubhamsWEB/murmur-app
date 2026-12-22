// `sarvam:<model>` and `murmur-cloud:<model>`: the registry, the request Murmur's router sends today (Chat
// Completions, a bearer key or token, reasoning off, asked again without it when refused), text only (frames are left
// out and the model is told), and the decider over them. Every request goes to a stub transport; the keys are made-up
// test strings handed over by a test key lookup.

import Foundation
import XCTest
@testable import StarlingBrain

final class SarvamTests: XCTestCase {
    static let sarvamTestKey = "test-sarvam-key-0001"
    static let cloudTestToken = "test-cloud-token-0001"

    override func setUp() {
        STProvidersSarvam.resetSettled()
        STProvidersBase.keyLookup = { vendor in
            switch vendor {
            case "sarvam": return SarvamTests.sarvamTestKey
            case "murmur-cloud": return SarvamTests.cloudTestToken
            default: return nil
            }
        }
    }

    override func tearDown() {
        STProvidersHTTP.transport = nil
        STProvidersBase.keyLookup = nil
    }

    let frame = Frame(Data("jpg".utf8), 4, 2, 0)

    /// A config that reads no real environment.
    func config(_ env: [String: String] = [:], effort: String = "") -> Config {
        let c = Config()
        c.environment = { env }
        c.reasoningEffort = effort
        return c
    }

    func sse(_ texts: [String]) -> (Int, [(String, String)], [Data]) {
        var events: [PyValue] = texts.map { ["choices": [["delta": ["content": .str($0)]]]] }
        events.append(["choices": [], "usage": ["prompt_tokens": 120, "completion_tokens": 9]])
        return (200, [("content-type", "text/event-stream")], [sseBody(events)])
    }

    func failure(_ status: Int, _ message: String) -> (Int, [(String, String)], [Data]) {
        (status, [("content-type", "application/json")],
         [Data(#"{"error": {"code": "bad_request", "message": "\#(message)"}}"#.utf8)])
    }

    func body(_ r: HTTPRequest) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] ?? [:]
    }

    func text(_ chunks: [StreamChunk]) -> [String] { chunks.map(\.text) }

    func testTheSpecsBuildSarvamAndMurmurCloud() throws {
        let p = try XCTUnwrap(try STProviders.getProvider("sarvam:sarvam-105b", config()) as? SarvamProvider)
        XCTAssertEqual(p.name, "sarvam:sarvam-105b")
        XCTAssertEqual(p.baseUrl, "https://api.sarvam.ai/v2")
        XCTAssertTrue(p.hasKey)
        XCTAssertFalse(p.supportsImages)
        XCTAssertEqual(p.effort, "none")
        XCTAssertEqual(try STProviders.getProvider("sarvam:", config()).name, "sarvam:sarvam-105b")
        let c = try XCTUnwrap(try STProviders.getProvider("murmur-cloud:", config()) as? SarvamProvider)
        XCTAssertEqual(c.name, "murmur-cloud:sarvam-105b")
        XCTAssertEqual(c.baseUrl, "https://cloud.usemurmur.live/sarvam/v2")
        XCTAssertTrue(STProviders.knownVendors().contains("sarvam"))
        XCTAssertTrue(STProviders.knownVendors().contains("murmur-cloud"))
        // Built in: an app name cannot take them over.
        STProviders.registerVendor("sarvam", "fake")
        XCTAssert(try STProviders.getProvider("sarvam:x", config()) is SarvamProvider)
        // Another Murmur Cloud server; the base URL is checked as every vendor's is.
        let other = try STProviders.getProvider(
            "murmur-cloud:sarvam-105b", config(["STARLING_MURMUR_CLOUD_BASE_URL": "https://cloud.test.example/sarvam/v2/"]))
        XCTAssertEqual((other as? SarvamProvider)?.baseUrl, "https://cloud.test.example/sarvam/v2")
        let plain = config()
        plain.baseUrls["sarvam"] = "http://sarvam.test.example/v2"
        XCTAssertThrowsError(try STProviders.getProvider("sarvam:sarvam-105b", plain)) { error in
            XCTAssertTrue("\(error)".contains("cleartext"), "\(error)")
        }
        // The key: the environment first, then the app's.
        let fromEnv = try XCTUnwrap(
            try STProviders.getProvider("sarvam:sarvam-105b", config(["SARVAM_API_KEY": "test-env-key-0002"])) as? SarvamProvider)
        XCTAssertEqual(try fromEnv.headers().last?.1, "Bearer test-env-key-0002")
        XCTAssertEqual(try p.headers().last?.1, "Bearer \(Self.sarvamTestKey)")
        let low = try XCTUnwrap(try STProviders.getProvider("sarvam:sarvam-105b", config(effort: "low")) as? SarvamProvider)
        XCTAssertEqual(low.effort, "low")
    }

    func testSarvamGetsMurmursRequestWithTextOnly() async throws {
        let stub = StubTransport { _, _ in self.sse(["press cmd+t\n", "done \"ok\"\n"]) }
        STProvidersHTTP.transport = stub
        let p = try STProviders.getProvider("sarvam:sarvam-105b", config())
        let msgs = [Message(role: "system", content: "plan"), Message(role: "user", content: "Task: open a tab")]
        let (chunks, error) = await collect(p.stream(msgs, images: [frame, frame], tools: [], maxTokens: 256))
        XCTAssertNil(error)
        XCTAssertEqual(text(chunks), ["press cmd+t\n", "done \"ok\"\n"])
        let r = stub.seen[0]
        XCTAssertEqual(r.method, "POST")
        XCTAssertEqual(r.url, "https://api.sarvam.ai/v2/chat/completions")
        XCTAssertEqual(r.header("authorization"), "Bearer \(Self.sarvamTestKey)")
        let b = body(r)
        XCTAssertEqual(b["model"] as? String, "sarvam-105b")
        XCTAssertEqual(b["stream"] as? Bool, true)
        XCTAssertEqual(b["max_tokens"] as? Int, 256)
        XCTAssertEqual(b["temperature"] as? Double, 0.2)
        XCTAssertEqual((b["stream_options"] as? [String: Any])?["include_usage"] as? Bool, true)
        XCTAssertEqual(b["reasoning_effort"] as? String, "none")
        let messages = try XCTUnwrap(b["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["content"] as? String, "plan")
        XCTAssertEqual(messages[1]["content"] as? String, "Task: open a tab\n\n" + STProvidersSarvam.textOnlyNote)
        XCTAssertFalse(String(decoding: r.body, as: UTF8.self).contains("image_url"))
        XCTAssertEqual(p.timing?.inputTokens, 120)
        XCTAssertEqual(p.timing?.outputTokens, 9)
        // Without frames, the messages go as they are.
        _ = await collect(p.stream(msgs, images: [], tools: [], maxTokens: 256))
        XCTAssertEqual((body(stub.seen[1])["messages"] as? [[String: Any]])?[1]["content"] as? String, "Task: open a tab")
    }

    func testMurmurCloudSendsTheTokenAndShowsItsErrors() async throws {
        let stub = StubTransport { _, n in
            n == 1 ? self.sse(["wait 100\n"]) : self.failure(429, "This month's free allowance is used up.")
        }
        STProvidersHTTP.transport = stub
        let p = try STProviders.getProvider("murmur-cloud:sarvam-105b", config())
        let msgs = [Message(role: "user", content: "go")]
        let (chunks, error) = await collect(p.stream(msgs, images: [frame], tools: [], maxTokens: 256))
        XCTAssertNil(error)
        XCTAssertEqual(text(chunks), ["wait 100\n"])
        XCTAssertEqual(stub.seen[0].url, "https://cloud.usemurmur.live/sarvam/v2/chat/completions")
        XCTAssertEqual(stub.seen[0].header("authorization"), "Bearer \(Self.cloudTestToken)")
        XCTAssertEqual(body(stub.seen[0])["reasoning_effort"] as? String, "none")
        let (_, failed) = await collect(p.stream(msgs, images: [], tools: [], maxTokens: 256))
        let message = (failed as? ProviderError)?.message ?? ""
        XCTAssertTrue(message.hasPrefix("HTTP 429 from cloud.usemurmur.live"), message)
        XCTAssertTrue(message.contains("free allowance is used up"), message)
        // Not signed in, no key: plain errors, nothing sent.
        STProvidersBase.keyLookup = nil
        let before = stub.seen.count
        let (_, e1) = await collect(
            try STProviders.getProvider("murmur-cloud:sarvam-105b", config()).stream(msgs, images: [], tools: [], maxTokens: 9))
        XCTAssertEqual((e1 as? ProviderError)?.message, "not signed in to Murmur Cloud (sign in in Murmur's settings)")
        let (_, e2) = await collect(
            try STProviders.getProvider("sarvam:sarvam-105b", config()).stream(msgs, images: [], tools: [], maxTokens: 9))
        XCTAssertEqual((e2 as? ProviderError)?.message,
                       "no Sarvam API key (add it in Murmur's settings or set SARVAM_API_KEY)")
        XCTAssertEqual(stub.seen.count, before)
    }

    func testAModelThatRefusesReasoningOffIsAskedAgainWithoutIt() async throws {
        let stub = StubTransport { r, _ in
            let sent = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] ?? [:]
            return sent["reasoning_effort"] != nil
                ? self.failure(400, "reasoning_effort is not supported for this model") : self.sse(["click 1 2\n"])
        }
        STProvidersHTTP.transport = stub
        let p = try STProviders.getProvider("sarvam:glm-5.3-flash", config())
        let msgs = [Message(role: "user", content: "go")]
        var (chunks, error) = await collect(p.stream(msgs, images: [], tools: [], maxTokens: 64))
        XCTAssertNil(error)
        XCTAssertEqual(text(chunks), ["click 1 2\n"])
        XCTAssertEqual(stub.seen.count, 3)
        XCTAssertEqual(body(stub.seen[0])["reasoning_effort"] as? String, "none")
        XCTAssertEqual(body(stub.seen[1])["reasoning_effort"] as? String, "low")
        XCTAssertNil(body(stub.seen[2])["reasoning_effort"])
        // Remembered for the model.
        (chunks, error) = await collect(p.stream(msgs, images: [], tools: [], maxTokens: 64))
        XCTAssertEqual(text(chunks), ["click 1 2\n"])
        XCTAssertEqual(stub.seen.count, 4)
        XCTAssertNil(body(stub.seen[3])["reasoning_effort"])
        // Another model still asks with it first.
        _ = await collect(try STProviders.getProvider("sarvam:sarvam-105b", config()).stream(msgs, images: [], tools: [],
                                                                                            maxTokens: 64))
        XCTAssertEqual(body(stub.seen[4])["reasoning_effort"] as? String, "none")
    }

    func testAModelThatAlwaysThinksIsAskedToThinkLittle() async throws {
        // GLM 5.3 Flash refuses "none" but takes "low" (left to itself it thinks at "high").
        let stub = StubTransport { r, _ in
            let sent = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] ?? [:]
            return sent["reasoning_effort"] as? String == "none"
                ? self.failure(400, "reasoning_effort 'none' is not supported for this model") : self.sse(["click 1 2\n"])
        }
        STProvidersHTTP.transport = stub
        let p = try STProviders.getProvider("sarvam:glm5.3-flash", config())
        let msgs = [Message(role: "user", content: "go")]
        _ = await collect(p.stream(msgs, images: [], tools: [], maxTokens: 64))
        XCTAssertEqual(stub.seen.count, 2)
        XCTAssertEqual(body(stub.seen[1])["reasoning_effort"] as? String, "low")
        _ = await collect(p.stream(msgs, images: [], tools: [], maxTokens: 64))
        XCTAssertEqual(body(stub.seen[2])["reasoning_effort"] as? String, "low")
    }

    func testOtherErrorsAreNotAskedAgain() async throws {
        var stub = StubTransport { _, _ in self.failure(400, "messages must not be empty") }
        STProvidersHTTP.transport = stub
        let msgs = [Message(role: "user", content: "go")]
        var (_, error) = await collect(
            try STProviders.getProvider("sarvam:sarvam-105b", config()).stream(msgs, images: [], tools: [], maxTokens: 9))
        XCTAssertTrue("\(error!)".contains("messages must not be empty"))
        XCTAssertEqual(stub.seen.count, 1)
        stub = StubTransport { _, _ in self.failure(400, "reasoning is always on for this model") }
        STProvidersHTTP.transport = stub
        (_, error) = await collect(
            try STProviders.getProvider("sarvam:kimi", config()).stream(msgs, images: [], tools: [], maxTokens: 9))
        XCTAssertTrue("\(error!)".contains("reasoning is always on"))
        XCTAssertEqual(stub.seen.count, 3) // "none", "low", then without: each way once
    }

    func testTheDeciderAnswersFromTextOnly() async throws {
        let stub = StubTransport { _, _ in
            self.sse(["{\"answers\":[{\"name\":\"risky\",\"type\":\"predicate\",", "\"probability\":0.25}]}"])
        }
        STProvidersHTTP.transport = stub
        let d = try STDecide.getDecider("sarvam", config())
        XCTAssertEqual(d.name, "structured:sarvam:sarvam-105b")
        XCTAssertTrue(d.textOnly)
        let c = try STDecide.getDecider("murmur-cloud:sarvam-105b", config())
        XCTAssertEqual(c.name, "structured:murmur-cloud:sarvam-105b")
        XCTAssertTrue(c.textOnly)
        XCTAssertFalse(try STDecide.getDecider("structured:openrouter:a/b", config()).textOnly)
        let answers = try await d.decide([Question("risky", "predicate", "Does this send anything?")],
                                         text: "press #3 (Send)", images: [frame])
        XCTAssertEqual(answers[0].probability, 0.25)
        let r = stub.seen[0]
        XCTAssertEqual(r.url, "https://api.sarvam.ai/v2/chat/completions")
        XCTAssertEqual(body(r)["reasoning_effort"] as? String, "none")
        let user = (body(r)["messages"] as? [[String: Any]])?[1]["content"] as? String ?? ""
        XCTAssertTrue(user.hasSuffix(STProvidersSarvam.textOnlyNote))
        XCTAssertFalse(String(decoding: r.body, as: UTF8.self).contains("image_url"))
        XCTAssertThrowsError(try STDecide.getDecider("sarvm", config())) { error in
            XCTAssertTrue("\(error)".contains("murmur-cloud, nemotron"), "\(error)")
        }
    }
}
