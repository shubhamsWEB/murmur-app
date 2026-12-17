// Starling's (MIT) model adapters held to the Python: shell/starling/clients/brain/agent/tests/fixtures/
// providers_scenarios.json is recorded from the Python by docs/starling-port/recorders/providers_scenarios.py. Each
// scenario builds a provider from a spec, an environment and a config, runs its turns against a stub transport that
// hands back the recorded replies, and must send the same requests (method, URL, headers, and the body byte for byte),
// yield the same chunks, fail with the same error and set the same timing marks as the Python did.

import Foundation
import XCTest
@testable import StarlingBrain

final class ProvidersScenariosTests: XCTestCase {
    struct Keys {
        var pairs: [(String, String)]

        /// "<KEY:ENV>" -> the key's value.
        func fill(_ s: String) -> String {
            var s = s
            for (name, value) in pairs { s = s.replacingOccurrences(of: "<KEY:\(name)>", with: value) }
            return s
        }

        /// A key's value -> "<KEY:ENV>" (for the keys set now), longest first.
        func scrub(_ s: String) -> String {
            var s = s
            for (name, value) in pairs.sorted(by: { $0.1.count > $1.1.count })
            where ProcessInfo.processInfo.environment[name] == value {
                s = s.replacingOccurrences(of: value, with: "<KEY:\(name)>")
            }
            return s
        }
    }

    static func envNames(_ keys: [String]) -> [String] {
        var names = keys
        for (_, envs) in STConfig.defaultKeyEnvs { names += envs }
        for vendor in STConfig.defaultBaseUrls.map(\.0) + ["murmur-cloud", "x"] {
            names.append("STARLING_\(STPy.replace(vendor.uppercased(), "-", "_"))_BASE_URL")
        }
        names += ["STARLING_ALLOW_CLEARTEXT_BASE_URL", "STARLING_FAKE_SCRIPT_FILE", "STARLING_FAKE_UNRELIABLE",
                  "STARLING_FAKE_CHUNK_MS", "STARLING_FAKE_TTFT_MS", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY",
                  "http_proxy", "https_proxy", "all_proxy", "NO_PROXY", "no_proxy"]
        return names
    }

    func info(_ p: Provider) -> PyValue {
        var o: PyValueDict = [
            "class": .str(String(describing: type(of: p))), "name": .str(p.name), "supports_images": .bool(p.supportsImages),
            "supports_audio_in": .bool(p.supportsAudioIn), "coordinate_space": p.coordinateSpace.map { .str($0) } ?? .none,
        ]
        switch p {
        case let a as AnthropicProvider:
            o["model"] = .str(a.model); o["base_url"] = .str(a.baseUrl); o["key"] = .bool(a.hasKey)
        case let g as GeminiProvider:
            o["model"] = .str(g.model); o["base_url"] = .str(g.baseUrl); o["key"] = .bool(g.hasKey)
            o["thinking"] = g.thinking.map { .dict($0) } ?? PyValue.none
        case let r as OpenAIResponses:
            o["model"] = .str(r.model); o["base_url"] = .str(r.baseUrl); o["key"] = .bool(r.apiKey != nil)
        case let c as OpenAICompatibleProvider:
            o["model"] = .str(c.model); o["base_url"] = .str(c.baseUrl); o["key"] = .bool(c.hasKey)
            o["vendor"] = .str(c.vendor); o["think_off"] = .bool(c.thinkOff); o["reasoning_effort"] = .str(c.reasoningEffort)
        case let f as FakeProvider:
            o["model"] = .str(f.model); o["key"] = false
        default:
            break
        }
        return .dict(o)
    }

    func wantInfo(_ p: PyValue) -> PyValue {
        var o: PyValueDict = [
            "class": p["class"], "name": p["name"], "supports_images": p["supports_images"],
            "supports_audio_in": p["supports_audio_in"], "coordinate_space": p["coordinate_space"], "model": p["model"],
            "key": .bool(!p["key"].isNone),
        ]
        for k in ["base_url", "vendor", "think_off", "reasoning_effort", "thinking"] where p.has(k) { o[k] = p[k] }
        return .dict(o)
    }

    func timingJSON(_ t: StreamTiming?) -> PyValue {
        guard let t else { return .none }
        return ["headers": .bool(t.headersAt != nil), "first_token": .bool(t.firstTokenAt != nil),
                "done": .bool(t.doneAt != nil), "input_tokens": t.inputTokens.map { .int($0) } ?? .none,
                "output_tokens": t.outputTokens.map { .int($0) } ?? .none]
    }

    /// The Python's token counts as this port keeps them: an int, else None.
    func wantTiming(_ t: PyValue) -> PyValue {
        guard case .dict(var d) = t else { return .none }
        for k in ["input_tokens", "output_tokens"] where d[k]?.intValue == nil { d[k] = PyValue.none }
        return .dict(d)
    }

    func testEveryScenarioMatchesThePython() async throws {
        let fx = try ProvidersFixtures.load("providers_scenarios")
        guard case .dict(let keyMap) = fx["keys"] else { return XCTFail("keys") }
        let keys = Keys(pairs: keyMap.items.map { ($0.0, $0.1.text) })
        let names = Self.envNames(keyMap.keys)
        // The process environment as it was, put back at the end (other tests and the machine's proxy settings).
        let saved = names.map { ($0, ProcessInfo.processInfo.environment[$0]) }
        defer { for (n, v) in saved { ProvidersFixtures.setEnv(n, v) } }
        var frames: [String: Frame] = [:]
        for (k, f) in fx["frames"].dict?.items ?? [] {
            frames[k] = Frame(Data(base64Encoded: f["jpeg_b64"].text)!, f["width"].intValue!, f["height"].intValue!,
                              f["t"].floatValue, seq: f["seq"].intValue!)
        }
        var messages: [String: [Message]] = [:]
        for (k, ms) in fx["messages"].dict?.items ?? [] {
            messages[k] = ms.list.map { Message(role: $0[0].text, content: $0[1].text) }
        }
        var tools: [String: [ToolSpec]] = [:]
        for (k, ts) in fx["tools"].dict?.items ?? [] {
            tools[k] = ts.list.map {
                ToolSpec(name: $0["name"].text, description: $0["description"].text,
                         parameters: STProvidersPyjson.toPyJSON($0["parameters"]).object ?? STPyDict())
            }
        }
        let transportHeaders = Set(fx["transport_headers"].list.map(\.text))
        STProvidersBase.keyLookup = nil
        var failures: [String] = []
        let scenarios = fx["scenarios"].list
        for sc in scenarios {
            let id = sc["id"].text
            func fail(_ what: String, _ got: String, _ want: String) {
                failures.append("\(id): \(what)\n   got: \(got)\n  want: \(want)")
            }
            for n in names { ProvidersFixtures.setEnv(n, nil) }
            for (k, v) in sc["env"].dict?.items ?? [] { ProvidersFixtures.setEnv(k, keys.fill(v.text)) }
            let cfg = Config()
            if case .dict(let c) = sc["config"] {
                if let r = c["reasoning_effort"] { cfg.reasoningEffort = r.text }
                if let o = c["ollama"]?.dict {
                    var t = STTomlTable()
                    for (k, v) in o.items {
                        switch v {
                        case .bool(let b): t[k] = .bool(b)
                        case .list(let l): t[k] = .array(l.map { .string($0.text) })
                        default: break
                        }
                    }
                    cfg.ollama = t
                }
                for (k, v) in c["base_urls"]?.dict?.items ?? [] { cfg.baseUrls[k] = v.text }
                for (vendor, env) in c["keys"]?.dict?.items ?? [] { cfg.setKeyEnv(vendor, env.text) }
            }
            let replies = sc["responses"].list
            let stub = StubTransport { request, n in
                let spec = replies[min(n - 1, replies.count - 1)]
                if case .str(let kind)? = spec.dict?["raise"] {
                    throw HTTPError(HTTPErrorKind(rawValue: kind)!, spec["message"].text, url: request.url)
                }
                let headers = (spec["headers"].dict?.items ?? []).map { ($0.0, $0.1.text) }
                return (spec["status"].intValue!, headers, spec["chunks"].list.map(ProvidersFixtures.bytes))
            }
            STProvidersHTTP.transport = stub
            let expect = sc["expect"]
            let provider: Provider
            do {
                provider = try STProviders.getProvider(sc["spec"].text, cfg)
                if expect.has("create_error") {
                    fail("create", "a provider", expect["create_error"].pyRepr)
                    continue
                }
            } catch {
                // The registry also knows Murmur's vendors (sarvam, murmur-cloud).
                let pythonKnown = STProviders.vendors.map(\.0).sorted {
                    $0.unicodeScalars.map(\.value).lexicographicallyPrecedes($1.unicodeScalars.map(\.value))
                }.joined(separator: ", ")
                let message = ((error as? STPyError)?.pyMessage ?? "\(error)")
                    .replacingOccurrences(of: STProviders.knownVendors().joined(separator: ", "), with: pythonKnown)
                let got: PyValue = ["type": .str((error as? STPyError)?.pyTypeName ?? "\(type(of: error))"),
                                    "message": .str(message)]
                if got != expect["create_error"] { fail("create error", got.pyRepr, expect["create_error"].pyRepr) }
                continue
            }
            if info(provider) != wantInfo(expect["provider"]) {
                fail("provider", info(provider).pyRepr, wantInfo(expect["provider"]).pyRepr)
            }
            for (i, turn) in sc["turns"].list.enumerated() {
                let msgs = messages[turn.has("messages") ? turn["messages"].text : "su"]!
                let imgs = turn["images"].list.map { frames[$0.text]! }
                let tls = tools[turn.has("tools") ? turn["tools"].text : "none"]!
                let maxTokens = turn["max_tokens"].intValue ?? 800
                let (chunks, error) = await collect(provider.stream(msgs, images: imgs, tools: tls, maxTokens: maxTokens))
                let want = expect["turns"][i]
                let gotChunks = chunks.map(\.text)
                let wantChunks = want["chunks"].list.map(\.text)
                if gotChunks != wantChunks { fail("turn \(i) chunks", "\(gotChunks)", "\(wantChunks)") }
                var gotError: PyValue = .none
                if let error {
                    let e = error as? STPyError
                    gotError = ["type": .str(e?.pyTypeName ?? "\(type(of: error))"),
                                "message": .str(keys.scrub(e?.pyMessage ?? "\(error)"))]
                }
                if gotError != want["error"] { fail("turn \(i) error", gotError.pyRepr, want["error"].pyRepr) }
                if timingJSON(provider.timing) != wantTiming(want["timing"]) {
                    fail("turn \(i) timing", timingJSON(provider.timing).pyRepr, wantTiming(want["timing"]).pyRepr)
                }
            }
            let seen = stub.seen
            let wantRequests = expect["requests"].list
            if seen.count != wantRequests.count { fail("request count", "\(seen.count)", "\(wantRequests.count)") }
            for (r, w) in zip(seen, wantRequests) {
                if r.method != w["method"].text { fail("method", r.method, w["method"].text) }
                if r.url != keys.fill(w["url"].text) { fail("url", r.url, keys.fill(w["url"].text)) }
                var got: [String: String] = [:]
                for (k, v) in r.headers { got[k.lowercased()] = v }
                var wantHeaders: [String: String] = [:]
                for (k, v) in w["headers"].dict?.items ?? [] where !transportHeaders.contains(k) {
                    if k == "user-agent" && v.text.hasPrefix("python-httpx") { continue }
                    wantHeaders[k] = keys.fill(v.text)
                }
                if got != wantHeaders { fail("headers", "\(got.sorted { $0.0 < $1.0 })", "\(wantHeaders.sorted { $0.0 < $1.0 })") }
                let body = String(decoding: r.body, as: UTF8.self)
                if body != keys.fill(w["body_text"].text) { fail("body", body, keys.fill(w["body_text"].text)) }
            }
            if let g = provider as? GeminiProvider, expect.has("after") {
                let got = g.thinking.map { PyValue.dict($0) } ?? .none
                if got != expect["after"]["thinking"] { fail("thinking after", got.pyRepr, expect["after"]["thinking"].pyRepr) }
            }
        }
        STProvidersHTTP.transport = nil
        XCTAssertGreaterThan(scenarios.count, 900)
        XCTAssert(failures.isEmpty, "\(failures.count) of \(scenarios.count) scenarios differ:\n"
            + failures.prefix(40).joined(separator: "\n"))
    }
}

extension PyValue {
    var floatValue: Double {
        switch self {
        case .int(let i): return Double(i)
        case .float(let f): return f
        default: return 0
        }
    }
}
