// Port of starling/providers/deepseek.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// DeepSeek Chat Completions (OpenAI format), streamed.
//
// `deepseek:deepseek-flash` always names the newest Flash model, which reads images. `deepseek-v4-pro` is text only,
// so it cannot plan from the screen.

import Foundation

public final class DeepSeekProvider: OpenAICompatibleProvider, @unchecked Sendable {
    override public class var defaultVendor: String { "deepseek" }

    public init(_ model: String, apiKey: String?, baseUrl: String) {
        super.init(model, apiKey: apiKey, baseUrl: baseUrl)
        // Asked for pixels, deepseek-flash often misses vertically; on the 0-1000 grid it lands on the target.
        coordinateSpaceValue = STCommands.NORM1000
    }

    override public func headers() throws -> [(String, String)] {
        if !hasKey { throw ProviderError("no DeepSeek API key (set DEEPSEEK_API_KEY)") }
        return try super.headers()
    }

    override public func payload(_ messages: [Message], _ images: [Frame], _ maxTokens: Int) -> PyValueDict {
        var p = super.payload(messages, images, maxTokens)
        // Thinking is on by default at high effort. It would delay the first command and can use up max_tokens before
        // any command is written.
        p["thinking"] = ["type": "disabled"]
        return p
    }
}

public enum STProvidersDeepSeek {
    /// `create(model, config)`; throws the ValueError of a bad base URL.
    public static func create(_ model: String, _ config: Config) throws -> DeepSeekProvider {
        DeepSeekProvider(model, apiKey: STProvidersBase.apiKey(config, "deepseek"), baseUrl: try config.baseUrl("deepseek"))
    }
}
