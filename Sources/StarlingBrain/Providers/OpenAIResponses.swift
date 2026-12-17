// Port of starling/providers/openai_responses.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// Stream text commands from the OpenAI Responses SSE endpoint.
//
// As in the Python, each turn opens its own client (`httpx.AsyncClient(timeout=60)`: the proxy settings, no Starling
// user agent) and reads the key at call time: the key given, else `OPENAI_API_KEY` (from `environment`, the process
// environment unless the config's), else (Murmur) the app's key for "openai".

import Foundation

public enum STProvidersOpenAIResponses {
    public static let defaultModel = "gpt-6-luna"
    public static let defaultBaseUrl = "https://api.openai.com/v1"

    public static func imagePart(_ frame: Frame) -> PyValue {
        ["type": "input_image", "image_url": .str("data:image/jpeg;base64," + frame.b64())]
    }

    /// `image_part(frame)` as the brain's JSON value (decide's OpenAI Decisions body).
    public static func imagePartJSON(_ frame: Frame) -> STPyJSON { STProvidersPyjson.toPyJSON(imagePart(frame)) }

    public static func inputs(_ messages: [Message], _ images: [Frame]) -> [PyValue] {
        var items: [(String, PyValue)] = messages.map { ($0.role, .str($0.content)) }
        if !images.isEmpty {
            if items.last?.0 != "user" { items.append(("user", .str(""))) }
            let text = items[items.count - 1].1.string ?? ""
            var parts: [PyValue] = text.isEmpty ? [] : [["type": "input_text", "text": .str(text)]]
            parts += images.map(imagePart)
            items[items.count - 1].1 = .list(parts)
        }
        return items.map { ["role": .str($0.0), "content": $0.1] }
    }

    /// ": <code>: <message>" of an error event, scrubbed, or "".
    public static func _eventReason(_ event: PyValue) -> String {
        var err: PyValue? = (try? event.get("error")) ?? nil
        if err?.dict == nil {
            let response: PyValue? = (try? event.get("response")) ?? nil
            if let r = response?.dict {
                let e = r["error"] ?? .none
                err = e.truthy ? e : r["incomplete_details"]
            } else {
                err = nil
            }
        }
        guard let e = err, e.dict != nil else { return "" }
        let text = STProvidersHTTP.safeErrorText(of: ["error": e], limit: 200)
        return text.isEmpty ? "" : ": \(text)"
    }

    /// `create(model, config)`; throws the ValueError of a bad base URL.
    public static func create(_ model: String, _ config: Config) throws -> OpenAIResponses {
        let base = try config.baseUrl("openai")
        let p = OpenAIResponses(model, apiKey: STProvidersBase.apiKey(config, "openai"),
                                baseUrl: base.isEmpty ? defaultBaseUrl : base)
        p.environment = config.environment
        return p
    }
}

public final class OpenAIResponses: Provider, @unchecked Sendable {
    public let model: String
    public let name: String
    public var apiKey: String?
    public let baseUrl: String
    /// Where `OPENAI_API_KEY` is read at call time.
    public var environment: @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }
    public let timingCell = TimingCell()

    public init(_ model: String = STProvidersOpenAIResponses.defaultModel, apiKey: String? = nil,
                baseUrl: String = STProvidersOpenAIResponses.defaultBaseUrl)
    {
        self.model = model
        self.name = "openai:\(model)"
        self.apiKey = apiKey
        self.baseUrl = STPy.rstrip(baseUrl, "/")
    }

    public var supportsImages: Bool { true }
    public var supportsAudioIn: Bool { false }
    public var timing: StreamTiming? { timingCell.timing }

    /// `self.api_key or os.environ.get("OPENAI_API_KEY")`, then the app's key.
    func key() -> String? {
        if let k = apiKey, !k.isEmpty { return k }
        if let k = environment()["OPENAI_API_KEY"], !k.isEmpty { return k }
        return STProvidersBase.appKey("openai")
    }

    public func body(_ messages: [Message], _ images: [Frame], _ tools: [ToolSpec], _ maxTokens: Int) -> PyValue {
        var body: PyValueDict = [
            "model": .str(model), "input": .list(STProvidersOpenAIResponses.inputs(messages, images)), "stream": true,
            "store": false, "max_output_tokens": .int(maxTokens),
        ]
        if !tools.isEmpty {
            body["tools"] = .list(tools.map {
                ["type": "function", "name": .str($0.name), "description": .str($0.description),
                 "parameters": STProvidersPyjson.from(.object($0.parameters))]
            })
        }
        return .dict(body)
    }

    static func index(_ event: PyValue, _ key: String) throws -> PyValue {
        guard case .dict(let d) = event else {
            throw PyException("TypeError", "'\(event.typeName)' object is not subscriptable")
        }
        guard let v = d[key] else { throw PyException("KeyError", STPy.repr(key)) }
        return v
    }

    public func stream(_ messages: [Message], images: [Frame], tools: [ToolSpec], maxTokens: Int)
        -> AsyncThrowingStream<StreamChunk, Error>
    {
        STProvidersBase.generator { yield in
            self.timingCell.reset()
            let body = self.body(messages, images, tools, maxTokens)
            guard let key = self.key() else { throw ProviderError("no OpenAI API key (set OPENAI_API_KEY)") }
            let client = STProvidersHTTP.freshClient(timeout: .all(60))
            let response = try await client.stream("POST", "\(self.baseUrl)/responses",
                                                   headers: [("Authorization", "Bearer \(key)")], json: body)
            self.timingCell.markHeaders()
            let host = STProvidersHTTP.host(self.baseUrl) ?? ""
            if !response.isSuccess {
                // The body says why (invalid_api_key, model_not_found, rate_limit_exceeded); keys are scrubbed.
                let reason = STProvidersHTTP.safeErrorText(try await response.aread(), limit: 200)
                throw ProviderError("HTTP \(response.statusCode) from \(host)" + (reason.isEmpty ? "" : ": \(reason)"))
            }
            var sawEvent = false
            for try await line in response.lines() {
                guard STPy.startsWith(line, "data:") else { continue }
                let data = STPy.strip(STPy.slice(line, 5))
                if data == "[DONE]" {
                    self.timingCell.markDone()
                    return
                }
                let event: PyValue
                do {
                    event = try STProvidersPyjson.loads(data)
                } catch let e as PyJSONDecodeError {
                    if e.recursion { throw e }
                    throw ProviderError("\(host) sent a reply that is not valid JSON")
                }
                sawEvent = true
                var kind: PyValue = .none
                if case .dict(let d) = event { kind = d["type"] ?? .none }
                switch kind.string {
                case "response.output_text.delta":
                    self.timingCell.markToken()
                    yield(try OpenAIResponses.index(event, "delta").pyStr)
                case "response.completed":
                    self.timingCell.markDone()
                    let usage = pyOr(try OpenAIResponses.index(event, "response").get("usage"), .dict(PyValueDict()))
                    let input = try usage.get("input_tokens").flatMap(STProvidersBase.tokens)
                    let output = try usage.get("output_tokens").flatMap(STProvidersBase.tokens)
                    self.timingCell.setTokens(input: input, output: output)
                    return
                case let k? where ["error", "response.failed", "response.incomplete", "response.refusal.done"].contains(k):
                    throw ProviderError("OpenAI Responses: \(k)" + STProvidersOpenAIResponses._eventReason(event))
                default:
                    break
                }
            }
            try Task.checkCancellation()
            if !sawEvent {
                let ctype = STPy.partition(response.header("content-type") ?? "", ";").0
                throw ProviderError("\(host) sent no stream events (reply type \(ctype.isEmpty ? "no content type" : ctype))")
            }
            throw ProviderError("Responses stream ended prematurely")
        }
    }
}
