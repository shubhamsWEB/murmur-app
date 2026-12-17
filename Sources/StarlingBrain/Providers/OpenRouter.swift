// Port of starling/providers/openrouter.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// OpenRouter: one key, most models. Any model id OpenRouter lists works, e.g. openrouter:google/gemini-3.1-flash-lite
// or openrouter:qwen/qwen2.5-vl-72b-instruct.

import Foundation

public final class OpenRouterProvider: OpenAICompatibleProvider, @unchecked Sendable {
    override public class var defaultVendor: String { "openrouter" }

    public init(_ model: String, apiKey: String?, baseUrl: String) {
        super.init(model, apiKey: apiKey, baseUrl: baseUrl)
    }

    override public func headers() throws -> [(String, String)] {
        if !hasKey { throw ProviderError("no OpenRouter API key (set OPENROUTER_API_KEY)") }
        var h = try super.headers()
        h.append(("x-title", "Starling"))
        return h
    }

    override public func payload(_ messages: [Message], _ images: [Frame], _ maxTokens: Int) -> PyValueDict {
        var p = super.payload(messages, images, maxTokens)
        // Keep latency low: no reasoning tokens unless the model requires them.
        p["reasoning"] = ["enabled": false]
        p["usage"] = ["include": true]
        return p
    }
}

public enum STProvidersOpenRouter {
    public static let defaultBaseUrl = "https://openrouter.ai/api/v1"

    /// Public model list (no key needed): the `data` list of `GET {baseUrl}/models`.
    public static func listModels(_ baseUrl: String = defaultBaseUrl) async throws -> STPyJSON {
        let resp = try await STProvidersHTTP.client(baseUrl).get("\(baseUrl)/models")
        try resp.raiseForStatus()
        let data = try resp.jsonValue()
        return STProvidersPyjson.toPyJSON(try data.get("data") ?? .list([]))
    }

    /// `create(model, config)`; throws the ValueError of a bad base URL.
    public static func create(_ model: String, _ config: Config) throws -> OpenRouterProvider {
        OpenRouterProvider(model, apiKey: STProvidersBase.apiKey(config, "openrouter"),
                           baseUrl: try config.baseUrl("openrouter"))
    }
}
