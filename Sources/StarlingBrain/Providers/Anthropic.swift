// Port of starling/providers/anthropic.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// Anthropic Messages API (streaming SSE) over the shared HTTP client.

import Foundation

public enum STProvidersAnthropic {
    public static let apiVersion = "2023-06-01"

    public static func buildPayload(_ model: String, _ messages: [Message], _ images: [Frame], _ maxTokens: Int)
        -> PyValue
    {
        let system = messages.filter { $0.role == "system" }.map(\.content).joined(separator: "\n\n")
        var convo: [(String, [PyValue])] = []
        for m in messages where m.role != "system" {
            convo.append((m.role, [["type": "text", "text": .str(m.content)]]))
        }
        if !images.isEmpty {
            if convo.last?.0 != "user" { convo.append(("user", [])) }
            let blocks: [PyValue] = images.map {
                ["type": "image", "source": ["type": "base64", "media_type": .str($0.mime), "data": .str($0.b64())]]
            }
            // Images before the text of the last user turn, as Anthropic recommends.
            convo[convo.count - 1].1 = blocks + convo[convo.count - 1].1
        }
        var payload: PyValueDict = [
            "model": .str(model), "max_tokens": .int(maxTokens),
            "messages": .list(convo.map { ["role": .str($0.0), "content": .list($0.1)] }), "stream": true,
        ]
        if !system.isEmpty { payload["system"] = .str(system) }
        return .dict(payload)
    }

    /// `create(model, config)`; throws the ValueError of a bad base URL.
    public static func create(_ model: String, _ config: Config) throws -> AnthropicProvider {
        AnthropicProvider(model, apiKey: STProvidersBase.apiKey(config, "anthropic"), baseUrl: try config.baseUrl("anthropic"))
    }
}

public final class AnthropicProvider: Provider, @unchecked Sendable {
    public let model: String
    public let name: String
    let key: String?
    public let baseUrl: String
    public let timingCell = TimingCell()

    public init(_ model: String, apiKey: String?, baseUrl: String) {
        self.model = model
        self.name = "anthropic:\(model)"
        self.key = apiKey
        self.baseUrl = baseUrl
    }

    /// Whether a key was found (never the key).
    public var hasKey: Bool { !(key ?? "").isEmpty }
    public var supportsImages: Bool { true }
    public var supportsAudioIn: Bool { false }
    public var timing: StreamTiming? { timingCell.timing }

    public func stream(_ messages: [Message], images: [Frame], tools: [ToolSpec], maxTokens: Int)
        -> AsyncThrowingStream<StreamChunk, Error>
    {
        STProvidersBase.generator { yield in
            guard let key = self.key, !key.isEmpty else {
                throw ProviderError("no Anthropic API key (set ANTHROPIC_API_KEY)")
            }
            self.timingCell.reset()
            let headers = [("x-api-key", key), ("anthropic-version", STProvidersAnthropic.apiVersion),
                           ("content-type", "application/json")]
            let payload = STProvidersAnthropic.buildPayload(self.model, messages, images, maxTokens)
            let events = STProvidersHTTP.sseJson("\(self.baseUrl)/messages", headers: headers, payload: payload,
                                                 timing: self.timingCell, baseUrl: self.baseUrl)
            for try await d in events {
                let ev = PyValue.dict(d)
                switch try ev.get("type")?.string {
                case "content_block_delta":
                    guard let delta = try ev.get("delta"), case .dict = delta else {
                        throw ProviderError("Anthropic sent an invalid content block delta")
                    }
                    if try delta.get("type")?.string != "text_delta" { continue }
                    guard case .str(let text)? = try delta.get("text") else {
                        throw ProviderError("Anthropic sent an invalid content block delta")
                    }
                    if !text.isEmpty {
                        self.timingCell.markToken()
                        yield(text)
                    }
                case "message_start":
                    let usage = try ev.get("message").map { try $0.get("usage") } ?? nil
                    let input = try usage.map { try $0.get("input_tokens") } ?? nil
                    self.timingCell.setInputTokens(input.flatMap(STProvidersBase.tokens))
                case "message_delta":
                    let output = try ev.get("usage").map { try $0.get("output_tokens") } ?? nil
                    self.timingCell.setOutputTokens(output.flatMap(STProvidersBase.tokens))
                case "error":
                    let kind = try ev.get("error").map { try $0.get("type") ?? .str("unknown") } ?? .str("unknown")
                    throw ProviderError("Anthropic error: \(kind.pyStr)")
                case "message_stop":
                    self.timingCell.markDone()
                    return
                default:
                    break
                }
            }
            throw ProviderError("Anthropic stream ended before message_stop")
        }
    }
}
