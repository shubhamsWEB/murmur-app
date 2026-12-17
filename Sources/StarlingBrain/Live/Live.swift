// Port of starling/live/__init__.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): live mode, one always-on realtime session (voice + screen) that acts through
// Starling line commands. See the Live mode section of Starling's README.

import Foundation
import StarlingCore

/// Module-level names of starling/live/__init__.py.
public enum STLive {
    public static let defaultLive = "gemini-live:gemini-4-live"
    public static let liveVendors: [(String, String)] = [
        ("gemini-live", "gemini"), ("gemini", "gemini"), ("openai-realtime", "openai"), ("realtime", "openai"),
        ("openai", "openai"), ("qwen", "qwen"), ("qwen-omni", "qwen"), ("dashscope", "qwen"), ("fake", "fake"),
    ]

    /// `make_backend(spec, config, **kw)` with the vendor's key and base URL looked up by `key` and `baseUrl` (the
    /// config's: `makeBackend(_:_:silenceMs:)`). Throws the Python's exception (ValueError for an unknown provider,
    /// ProviderError for a missing key).
    public static func makeBackend(_ spec: String?, key: (String) -> String?, baseUrl: (String) throws -> String,
                                   silenceMs: Int? = nil) throws -> LiveBackend
    {
        let (vendor, model) = STConfig.splitSpec((spec ?? "").isEmpty ? defaultLive : spec!)
        guard let module = liveVendors.first(where: { $0.0 == vendor })?.1 else {
            let known = liveVendors.map(\.0).sorted().joined(separator: ", ")
            throw PyException("ValueError", "unknown live provider \(STPy.repr(vendor)); known: \(known)")
        }
        let silence = silenceMs ?? 300
        switch module {
        case "fake": return STLiveFake.create(model, silenceMs: silence)
        case "gemini":
            return try STLiveGemini.create(model, apiKey: key("gemini"), baseUrl: try baseUrl("gemini"), silenceMs: silence)
        case "openai":
            return try OpenAIRealtimeBackend.create(model, apiKey: key("openai"), baseUrl: try baseUrl("openai"),
                                                    silenceMs: silence)
        default:
            return try STLiveQwen.create(model, apiKey: key("dashscope"), baseUrl: try baseUrl("dashscope"),
                                         silenceMs: silence)
        }
    }

    /// `make_backend(spec, config, **kw)`: keys from the environment the config names, then the app's key lookup.
    public static func makeBackend(_ spec: String?, _ config: Config, silenceMs: Int? = nil) throws -> LiveBackend {
        try makeBackend(spec, key: { STProvidersBase.apiKey(config, $0) }, baseUrl: { try config.baseUrl($0) },
                        silenceMs: silenceMs)
    }
}
