// Port of starling/providers/openai_compatible.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// OpenAI-compatible Chat Completions streaming: Ollama, LM Studio, vLLM, any server that speaks /v1/chat/completions.
// OpenRouter, DeepSeek and Vercel subclass this.
//
// Murmur Cloud is one of these servers: an `OpenAICompatibleProvider` with its base URL and its token as the key, sent
// as `authorization: Bearer <token>` (or the spec `murmur-cloud:<model>` after `STProviders.registerVendor`).

import Foundation

public enum STProvidersOpenAICompatible {
    public static let ollamaPort = 11434

    /// Thinking off on Ollama. /v1/chat/completions reads `reasoning_effort` ("none" turns thinking off; GPT-OSS maps
    /// it to "low"); the native /api/chat reads `think`. Ollama ignores fields it does not know, so both are sent.
    public static let ollamaThinkOff: PyValueDict = ["reasoning_effort": "none", "think": false]

    public static func buildPayload(_ model: String, _ messages: [Message], _ images: [Frame], _ maxTokens: Int)
        -> PyValueDict
    {
        var out: [(String, PyValue)] = messages.map { ($0.role, .str($0.content)) }
        if !images.isEmpty {
            if out.last?.0 != "user" { out.append(("user", .str(""))) }
            let text = out[out.count - 1].1.string ?? ""
            var parts: [PyValue] = images.map { ["type": "image_url", "image_url": ["url": .str($0.dataUrl())]] }
            if !text.isEmpty { parts.append(["type": "text", "text": .str(text)]) }
            out[out.count - 1].1 = .list(parts)
        }
        return [
            "model": .str(model), "messages": .list(out.map { ["role": .str($0.0), "content": $0.1] }), "stream": true,
            "max_tokens": .int(maxTokens), "temperature": 0.2, "stream_options": ["include_usage": true],
        ]
    }

    /// The `ollama:` spec, or any compatible spec at Ollama's port on this Mac.
    public static func isOllama(_ vendor: String, _ baseUrl: String) -> Bool {
        if vendor == "ollama" { return true }
        guard let parts = try? STPy.urlsplit(baseUrl), let port = try? parts.port() else { return false }
        return port == ollamaPort && STConfig._isLoopback(parts.hostname)
    }

    /// `redact_provider_text(msg)[:200]` for whatever the server put in `error.message`; Python's errors for a value
    /// that is no str.
    static func redactedMessage(_ msg: PyValue) throws -> String {
        switch msg {
        case .str(let s): return STPy.slice(STRedact.redactProviderText(s), 0, 200)
        case .list(let l) where l.isEmpty: return "[]"
        case .list: throw PyException("TypeError", "expected string or bytes-like object, got 'list'")
        case .dict: throw PyException("TypeError", "unhashable type: 'slice'")
        default: throw PyException("TypeError", "'\(msg.typeName)' object is not subscriptable")
        }
    }

    /// One Chat Completions event: an error ends the stream; each choice's `delta.content` is yielded; `usage` fills
    /// the token counts. `deltaHook` sees each delta (Vercel collects tool calls there).
    static func chatEvent(_ ev: PyValue, vendor: String, timing: TimingCell, yield: ProviderYield,
                          deltaHook: (PyValue) throws -> Void = { _ in }) throws
    {
        if ev.has("error") {
            let err = try ev.get("error") ?? .none
            let msg: PyValue
            if case .dict = err { msg = try err.get("message") ?? .str("") } else { msg = .str(err.pyStr) }
            throw ProviderError("\(vendor) error: \(try redactedMessage(msg))")
        }
        for choice in try pyOr(try ev.get("choices"), .list([])).iter() {
            let delta = pyOr(try choice.get("delta"), .dict(PyValueDict()))
            let text = try delta.get("content") ?? .none
            if text.truthy {
                timing.markToken()
                yield(text.pyStr)
            }
            try deltaHook(delta)
        }
        if let usage = try ev.get("usage"), usage.truthy {
            let input = try usage.get("prompt_tokens").flatMap(STProvidersBase.tokens)
            let output = try usage.get("completion_tokens").flatMap(STProvidersBase.tokens)
            timing.setTokens(input: input, output: output)
        }
    }

    /// `create(model, config, vendor="openai-compatible")`; throws the ValueError of a bad base URL.
    public static func create(_ model: String, _ config: Config, vendor: String = "openai-compatible") throws
        -> OpenAICompatibleProvider
    {
        let keyVendor = config.keyEnvs[vendor] != nil ? vendor : "openai-compatible"
        let baseUrl = try config.baseUrl(vendor)
        let thinkOff = isOllama(vendor, baseUrl) && !config.ollamaThink(model)
        return OpenAICompatibleProvider(model, apiKey: STProvidersBase.apiKey(config, keyVendor), baseUrl: baseUrl,
                                        vendor: vendor, thinkOff: thinkOff, reasoningEffort: config.reasoningEffort)
    }
}

open class OpenAICompatibleProvider: Provider, @unchecked Sendable {
    /// The class attribute `vendor` of each subclass.
    open class var defaultVendor: String { "openai-compatible" }

    public let vendor: String
    /// Ollama thinking models spend seconds thinking before the first command line; off unless config keeps it on.
    public let thinkOff: Bool
    /// Config reasoning_effort, only from create(): OpenRouter, DeepSeek and Vercel never send it.
    public let reasoningEffort: String
    public let model: String
    public let name: String
    let key: String?
    public let baseUrl: String
    public let timingCell = TimingCell()
    public var coordinateSpaceValue: String

    public init(_ model: String, apiKey: String?, baseUrl: String, vendor: String? = nil, thinkOff: Bool = false,
                reasoningEffort: String = "")
    {
        let v = (vendor?.isEmpty == false ? vendor! : Self.defaultVendor)
        self.vendor = v
        self.thinkOff = thinkOff
        self.reasoningEffort = STPy.strip(reasoningEffort)
        self.model = model
        self.name = "\(v):\(model)"
        self.key = apiKey
        self.baseUrl = baseUrl
        self.coordinateSpaceValue = STCommands.modelSpace(model)
    }

    public var hasKey: Bool { !(key ?? "").isEmpty }
    /// Open for Murmur's text-only Sarvam adapter.
    open var supportsImages: Bool { true }
    public var supportsAudioIn: Bool { false }
    public var coordinateSpace: String? { coordinateSpaceValue }
    public var timing: StreamTiming? { timingCell.timing }

    open func headers() throws -> [(String, String)] {
        var h = [("content-type", "application/json")]
        if let key, !key.isEmpty { h.append(("authorization", "Bearer \(key)")) }
        return h
    }

    open func payload(_ messages: [Message], _ images: [Frame], _ maxTokens: Int) -> PyValueDict {
        var p = STProvidersOpenAICompatible.buildPayload(model, messages, images, maxTokens)
        if thinkOff {
            for (k, v) in STProvidersOpenAICompatible.ollamaThinkOff.items { p[k] = v }
        } else if !reasoningEffort.isEmpty {
            p["reasoning_effort"] = .str(reasoningEffort)
        }
        return p
    }

    open func stream(_ messages: [Message], images: [Frame], tools: [ToolSpec], maxTokens: Int)
        -> AsyncThrowingStream<StreamChunk, Error>
    {
        STProvidersBase.generator { yield in
            if self.baseUrl.isEmpty { throw ProviderError("no base URL for \(self.vendor)") }
            self.timingCell.reset()
            let events = STProvidersHTTP.sseJson("\(self.baseUrl)/chat/completions", headers: try self.headers(),
                                                 payload: .dict(self.payload(messages, images, maxTokens)),
                                                 timing: self.timingCell, baseUrl: self.baseUrl)
            for try await ev in events {
                try STProvidersOpenAICompatible.chatEvent(.dict(ev), vendor: self.vendor, timing: self.timingCell,
                                                          yield: yield)
            }
            try Task.checkCancellation()
            self.timingCell.markDone()
        }
    }
}
