// Port of starling/providers/__init__.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// Provider registry: "vendor:model" -> Provider instance.
//
// The Python imports each adapter module lazily and calls its `create(model, config)`; here each module is a case.
// The embedding app may add vendor names of its own for an adapter module (`STProviders.registerVendor`), next to
// Python's table, which stays as it is. Murmur's own vendors are built in beside it (`STProvidersSarvam.vendors`:
// `sarvam:<model>` and `murmur-cloud:<model>`).

import Foundation

public enum STProviders {
    /// vendor alias -> module name inside starling.providers
    public static let vendors: [(String, String)] = [
        ("openai", "openai_responses"),
        ("openai-responses", "openai_responses"),
        ("openai-realtime", "openai_realtime"),
        ("realtime", "openai_realtime"),
        ("anthropic", "anthropic"),
        ("claude", "anthropic"),
        ("gemini", "gemini"),
        ("google", "gemini"),
        ("gemini-live", "gemini_live"),
        ("gemini-computer-use", "gemini_computer_use"),
        ("openrouter", "openrouter"),
        ("deepseek", "deepseek"),
        ("vercel", "vercel"),
        ("openai-compatible", "openai_compatible"),
        ("ollama", "openai_compatible"),
        ("lmstudio", "openai_compatible"),
        ("vllm", "openai_compatible"),
        ("chatgpt", "chatgpt"),
        ("codex", "chatgpt"),
        ("fake", "fake"),
    ]

    private static let lock = NSLock()
    nonisolated(unsafe) private static var appVendors: [(String, String)] = []

    /// Add a vendor name of the app's own for one of the adapter modules (e.g. "murmur-cloud" ->
    /// "openai_compatible"). A name already in `vendors` or `STProvidersSarvam.vendors` is left as it is.
    public static func registerVendor(_ alias: String, _ module: String) {
        let a = STPy.lower(STPy.strip(alias))
        if a.isEmpty || (vendors + STProvidersSarvam.vendors).contains(where: { $0.0 == a }) { return }
        lock.lock()
        appVendors.removeAll { $0.0 == a }
        appVendors.append((a, module))
        lock.unlock()
    }

    /// Remove a name `registerVendor` added.
    public static func unregisterVendor(_ alias: String) {
        let a = STPy.lower(STPy.strip(alias))
        lock.lock()
        appVendors.removeAll { $0.0 == a }
        lock.unlock()
    }

    /// `VENDORS.get(vendor)`, then Murmur's, then the app's names.
    public static func vendorModule(_ vendor: String) -> String? {
        if let m = (vendors + STProvidersSarvam.vendors).first(where: { $0.0 == vendor })?.1 { return m }
        lock.lock()
        defer { lock.unlock() }
        return appVendors.first { $0.0 == vendor }?.1
    }

    /// Every known vendor name, sorted.
    public static func knownVendors() -> [String] {
        lock.lock()
        let app = appVendors.map(\.0)
        lock.unlock()
        return (vendors.map(\.0) + STProvidersSarvam.vendors.map(\.0) + app).sorted { Array($0.unicodeScalars.map(\.value)).lexicographicallyPrecedes($1.unicodeScalars.map(\.value)) }
    }

    /// `get_provider(spec, config)`; throws `STPyValueError` (Python's ValueError).
    public static func getProvider(_ spec: String, _ config: Config? = nil) throws -> Provider {
        let config = config ?? Config()
        let (vendor, model) = STConfig.splitSpec(spec)
        guard let modName = vendorModule(vendor) else {
            throw STPyValueError("unknown provider vendor \(STPy.repr(vendor)); known: \(knownVendors().joined(separator: ", "))")
        }
        // chatgpt: = Codex's default model; sarvam: = sarvam-105b
        if model.isEmpty && !["fake", "chatgpt", "codex", "sarvam", "murmur-cloud"].contains(vendor) {
            throw STPyValueError("provider spec \(STPy.repr(spec)) needs a model, e.g. \(vendor):<model>")
        }
        switch modName {
        case "anthropic": return try STProvidersAnthropic.create(model, config)
        case "gemini": return try STProvidersGemini.create(model, config)
        case "openai_responses": return try STProvidersOpenAIResponses.create(model, config)
        case "openai_compatible": return try STProvidersOpenAICompatible.create(model, config, vendor: vendor)
        case "openrouter": return try STProvidersOpenRouter.create(model, config)
        case "deepseek": return try STProvidersDeepSeek.create(model, config)
        case "vercel": return try STProvidersVercel.create(model, config)
        case "fake": return try STProvidersFake.create(model, config)
        case "sarvam": return try STProvidersSarvam.create(model, config, vendor: vendor)
        case "openai_realtime": return try STProvidersOpenAIRealtime.create(model, config)
        case "gemini_computer_use": return try STProvidersGeminiComputerUse.create(model, config)
        case "chatgpt": return try STProvidersChatGPT.create(model, config)
        case "gemini_live": return try GeminiLiveProvider.create(model, config)
        default:
            throw STPyValueError("provider \(STPy.repr(vendor)) is not available in this build (starling.providers.\(modName))")
        }
    }
}
