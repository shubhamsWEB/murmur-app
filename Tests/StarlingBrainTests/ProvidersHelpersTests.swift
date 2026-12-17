// The helpers under Starling's (MIT) model adapters held to the Python: providers_helpers.json is recorded from the
// Python by docs/starling-port/recorders/providers_helpers.py. Python's json.loads (values, str() and repr(), the
// error's message and position), httpx's line reading, _http.sse_json's events, _safe_error_text, _event_reason, the
// URL host and origin, gemini.default_thinking, vercel.tool_call_line, is_ollama, and the fake provider (unreliable()
// with Python's random, the demo script, its chunks and create()).

import Foundation
import XCTest
@testable import StarlingBrain

final class ProvidersHelpersTests: XCTestCase {
    static let fx: PyValue = (try? ProvidersFixtures.load("providers_helpers")) ?? .none

    var fx: PyValue { Self.fx }

    func testConstants() {
        let vendors = PyValue.dict(PyValueDict(STProviders.vendors.map { ($0.0, .str($0.1)) }))
        XCTAssertEqual(vendors, fx["vendors"])
        XCTAssertEqual(STProvidersHTTP.userAgent, fx["user_agent"].text)
        let t = STProvidersHTTP.defaultTimeout
        XCTAssertEqual([t.connect, t.read, t.write, t.pool],
                       ["connect", "read", "write", "pool"].map { fx["default_timeout"][$0].floatValue })
        XCTAssertEqual(STProvidersFake.defaultScript, fx["default_script"].text)
        XCTAssertEqual(STProvidersFake.demoScript, fx["demo_script"].text)
    }

    /// Python's repr of a lone surrogate ("\ud800") as the U+FFFD this port reads it as.
    func loneSurrogates(_ s: String) -> String {
        s.replacingOccurrences(of: #"\\u[dD][89a-fA-F][0-9a-fA-F]{2}"#, with: "\u{FFFD}", options: .regularExpression)
    }

    func testJsonLoadsLikePython() {
        var bad: [String] = []
        let cases = fx["json"].list
        for c in cases {
            let text = c["text"].text
            do {
                let v = try STProvidersPyjson.loads(text)
                if c.has("error") {
                    bad.append("\(STPy.repr(text)): read \(v.pyRepr), want error \(c["error"].text)")
                } else if v.pyStr != loneSurrogates(c["str"].text) || v.pyRepr != loneSurrogates(c["repr"].text)
                    || v.typeName != c["type"].text
                {
                    bad.append("\(STPy.repr(text)): \(v.pyRepr) (\(v.typeName)), want \(c["repr"].text) (\(c["type"].text))")
                } else if case .str(let dumped) = c["dumps"], STProvidersPyjson.dumps(v) != dumped {
                    bad.append("\(STPy.repr(text)): dumps \(STProvidersPyjson.dumps(v)), want \(dumped)")
                }
            } catch let e as PyJSONDecodeError {
                if e.msg != c["error"].text || e.pos != c["pos"].intValue || e.description != c["str"].text {
                    bad.append("\(STPy.repr(text)): \(e.description), want \(c["str"].text)")
                }
            } catch {
                bad.append("\(STPy.repr(text)): \(error)")
            }
        }
        XCTAssertGreaterThan(cases.count, 500)
        XCTAssert(bad.isEmpty, "\(bad.count) of \(cases.count):\n" + bad.joined(separator: "\n"))
    }

    func testLinesLikeHttpx() {
        for c in fx["lines"].list {
            var text = UTF8Decoder()
            var dec = LineDecoder()
            var out: [String] = []
            for chunk in c["chunks"].list {
                let t = text.decode([UInt8](ProvidersFixtures.bytes(chunk)))
                if !t.isEmpty { out += dec.decode(t) }
            }
            let t = text.flush()
            if !t.isEmpty { out += dec.decode(t) }
            out += dec.flush()
            XCTAssertEqual(out, c["lines"].list.map(\.text), c["chunks"].pyRepr)
        }
    }

    func testSseEventsLikePython() async throws {
        for c in fx["sse"].list {
            let chunks = c["chunks"].list.map(ProvidersFixtures.bytes)
            STProvidersHTTP.transport = StubTransport { _, _ in (200, [], chunks) }
            var got: [String] = []
            for try await e in STProvidersHTTP.sseJson("http://127.0.0.1:1/x", headers: [], payload: .dict(PyValueDict()),
                                                      timing: nil)
            {
                got.append(PyValue.dict(e).pyStr)
            }
            XCTAssertEqual(got, c["events"].list.map(\.text), c["chunks"].pyRepr)
        }
        STProvidersHTTP.transport = nil
    }

    func testSafeErrorTextLikePython() {
        for c in fx["safe_error_text"].list {
            let got = STProvidersHTTP.safeErrorText(ProvidersFixtures.bytes(c["body"]), limit: c["limit"].intValue!)
            XCTAssertEqual(got, c["text"].text, "\(c["body"].pyRepr) limit \(c["limit"].pyRepr)")
        }
    }

    func testEventReasonLikePython() {
        for c in fx["event_reason"].list {
            XCTAssertEqual(STProvidersOpenAIResponses._eventReason(c["event"]), c["reason"].text, c["event"].pyRepr)
        }
    }

    func testHostsAndOriginsLikeHttpx() {
        for c in fx["urls"].list {
            let url = c["url"].text
            XCTAssertEqual(STProvidersHTTP.origin(url), c["origin"].text, url)
            XCTAssertEqual(STProvidersHTTP.host(url), c["host"].text, url)
        }
    }

    func testDefaultThinkingLikePython() {
        for c in fx["default_thinking"].list {
            let got = STProvidersGemini.defaultThinking(c["model"].text).map { PyValue.dict($0) } ?? .none
            XCTAssertEqual(got, c["thinking"], c["model"].text)
        }
    }

    func toolset(_ name: String) -> [ToolSpec] {
        fx["toolsets"][name].list.map {
            ToolSpec(name: $0["name"].text, description: $0["description"].text,
                     parameters: STProvidersPyjson.toPyJSON($0["parameters"]).object ?? STPyDict())
        }
    }

    func testToolCallLinesLikePython() {
        for c in fx["tool_call_line"].list {
            let got = STProvidersVercel.toolCallLine(c["name"].text, c["arguments"].text, toolset(c["tools"].text))
            XCTAssertEqual(got, c["line"].text, "\(c["name"].text) \(c["arguments"].text)")
        }
    }

    func testOllamaDetectionLikePython() {
        for c in fx["is_ollama"].list {
            XCTAssertEqual(STProvidersOpenAICompatible.isOllama(c["vendor"].text, c["base_url"].text),
                           c["is_ollama"].boolValue, c.pyRepr)
        }
    }

    func testUnreliableLikePython() {
        let cases = fx["unreliable"].list
        for c in cases {
            let got = STProvidersFake.unreliable(c["text"].text, chunk: c["chunk"].intValue!, seed: c["seed"].intValue!,
                                                 restartAfter: c["restart_after"].intValue)
            let want = c["deltas"].list.map { Delta($0[0].text, $0[1].intValue!, $0[2].intValue!) }
            XCTAssertEqual(got, want, c.pyRepr)
        }
        XCTAssertEqual(cases.count, 1200)
    }

    func testDemoScriptFitsTheFrame() {
        for c in fx["demo"].list {
            let frame = c["frame"].isNone ? nil : Frame(Data(), c["frame"][0].intValue!, c["frame"][1].intValue!, 0)
            XCTAssertEqual(STProvidersFake._demoScript(frame), c["script"].text, c["frame"].pyRepr)
        }
    }

    func frames(_ name: String) -> [Frame] {
        switch name {
        case "normal": return [Frame(Data(), 1280, 720, 0)]
        case "two": return [Frame(Data(), 1280, 720, 0), Frame(Data(), 640, 180, 1)]
        case "small": return [Frame(Data(), 100, 50, 0)]
        default: return []
        }
    }

    func testFakeStreamsLikePython() async {
        for c in fx["fake"].list {
            let script: [String]?
            switch c["script"] {
            case .str(let s): script = [s]
            case .list(let l): script = l.map(\.text)
            default: script = nil
            }
            let p = FakeProvider(c["model"].text, script: script, chunk: c["chunk"].intValue!,
                                 unreliableSeed: c["unreliable_seed"].intValue, restartAfter: c["restart_after"].intValue)
            XCTAssertEqual(p.name, c["name"].text)
            for want in c["turns"].list {
                let (chunks, error) = await collect(p.stream([Message(role: "user", content: "go")], images: frames(c["frames"].text)))
                XCTAssertNil(error)
                let got: [PyValue] = chunks.map { ch in
                    if let d = ch.asDelta { return [.str(d.text), .int(d.offset), .int(d.attempt)] }
                    return [.str(ch.text), .none, .none]
                }
                XCTAssertEqual(PyValue.list(got), want, c.pyRepr)
            }
            XCTAssertEqual(p.calls.map(\.images), c["calls"].list.map { $0.intValue! })
        }
    }

    func testFakeCreateReadsItsSettingsLikePython() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ff-fake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("script.txt").path
        func ms(_ v: PyValue) -> Double {
            if case .dict(let d) = v {
                switch d["float"]?.string {
                case "inf": return .infinity
                case "-inf": return -.infinity
                default: return .nan
                }
            }
            return v.floatValue
        }
        for c in fx["fake_create"].list {
            var env: [String: String] = [:]
            try? FileManager.default.removeItem(atPath: path)
            if !c["file"].isNone {
                if c["file"].string != "missing" {
                    try ProvidersFixtures.bytes(c["file"]).write(to: URL(fileURLWithPath: path))
                }
                env["STARLING_FAKE_SCRIPT_FILE"] = path
            }
            for (k, v) in c["env"].dict?.items ?? [] { env[k] = v.text }
            do {
                let p = try STProvidersFake.create(c["model"].text, nil, environment: env)
                XCTAssertFalse(c.has("error"), c.pyRepr)
                XCTAssertEqual(p.scripts, c["scripts"].list.map(\.text), c.pyRepr)
                let (d, f) = (ms(c["delay_s"]), ms(c["first_token_s"]))
                XCTAssert(p.delayS == d || (p.delayS.isNaN && d.isNaN), c.pyRepr)
                XCTAssert(p.firstTokenS == f || (p.firstTokenS.isNaN && f.isNaN), c.pyRepr)
                XCTAssertEqual(p.unreliableSeed, c["unreliable_seed"].intValue, c.pyRepr)
                XCTAssertEqual(p.chunk, c["chunk"].intValue)
            } catch let e as STPyValueError {
                XCTAssertEqual(c["error"]["type"].text, "ValueError", c.pyRepr)
                XCTAssertEqual(e.description.replacingOccurrences(of: path, with: "<PATH>"), c["error"]["message"].text,
                               c.pyRepr)
            }
        }
    }
}
