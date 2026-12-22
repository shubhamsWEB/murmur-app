// Sarvam's models as a planner and decider: `sarvam:<model>` (Sarvam's own API with the user's key) and
// `murmur-cloud:<model>` (the same request through Murmur Cloud, with the sign-in token in place of a key).
//
// The request is the one Murmur's command router already sends (`ChatCompletions.sarvam` and `.cloud` in
// Sources/AgentKit/Router.swift): OpenAI's Chat Completions at `<base>/chat/completions`, `authorization: Bearer <key
// or token>`, with reasoning off (`reasoning_effort: "none"`). A model that refuses that with a 400 about reasoning is
// asked again without it, and that is remembered for the model while the app runs. The body is otherwise the
// OpenAI-compatible adapter's (`max_tokens`, `temperature`, `stream_options.include_usage`).
//
// Sarvam's models read text only ("OpenAI's models look at pictures; Sarvam's text models don't"). So no screenshot is
// ever sent: frames the brain hands over are left out and the last user message says so; the model works from the
// text, which is the element table (the app's accessibility elements with their positions) when the client sends
// one. `supportsImages` is false, and a decider over it is `textOnly`, so the safety gate keeps its offline floor.

import Foundation

public enum STProvidersSarvam {
    /// Sarvam's API (`https://api.sarvam.ai/v2/chat/completions`).
    public static let sarvamBaseUrl = "https://api.sarvam.ai/v2"
    /// Murmur Cloud's pass-through to Sarvam. Another server: `STARLING_MURMUR_CLOUD_BASE_URL` or
    /// `config.baseUrls["murmur-cloud"]`, ending in `/sarvam/v2`.
    public static let murmurCloudBaseUrl = "https://cloud.usemurmur.live/sarvam/v2"
    /// The model when the spec names none (`sarvam:`), as in Murmur.
    public static let defaultModel = "sarvam-105b"

    /// Murmur's vendor names next to the Python's table: vendor -> adapter module.
    public static let vendors: [(String, String)] = [("sarvam", "sarvam"), ("murmur-cloud", "sarvam")]

    /// Added to the last user message when frames were left out.
    public static let textOnlyNote = "(No screenshot is attached: this model reads text only. Work from the text "
        + "above, such as the listed elements and their @ positions.)"

    /// The environment variables read for the key, in order, before the app's own (the Keychain account of the same
    /// name as the vendor: "sarvam", "murmur-cloud").
    public static func keyEnvs(_ vendor: String) -> [String] {
        vendor == "murmur-cloud" ? ["MURMUR_CLOUD_TOKEN"] : ["SARVAM_API_KEY"]
    }

    public static func defaultBaseUrl(_ vendor: String) -> String {
        vendor == "murmur-cloud" ? murmurCloudBaseUrl : sarvamBaseUrl
    }

    /// Ways of asking for little reasoning, best first: the configured effort, then "low" (GLM 5.3 Flash always
    /// thinks and refuses "none"; left to itself it thinks at "high", far slower), then nothing about reasoning.
    static let steps = 3
    private static let lock = NSLock()
    nonisolated(unsafe) private static var settled: [String: Int] = [:]

    static func step(_ key: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return min(settled[key] ?? 0, steps - 1)
    }

    static func settle(_ key: String, _ step: Int) {
        lock.lock()
        settled[key] = step
        lock.unlock()
    }

    /// Forget every settled step (tests).
    public static func resetSettled() {
        lock.lock()
        settled = [:]
        lock.unlock()
    }

    /// A 400 that turns down the reasoning field.
    public static func refusesReasoning(_ error: Error) -> Bool {
        guard let e = error as? ProviderError else { return false }
        return e.message.hasPrefix("HTTP 400 ") && e.message.lowercased().contains("reason")
    }

    /// The key for `vendor`: the config's own environment variables for it when it names some, else `keyEnvs`, else
    /// the app's key (Murmur's Keychain).
    public static func key(_ config: Config, _ vendor: String) -> String? {
        if config.keyEnvs[vendor] != nil { return STProvidersBase.apiKey(config, vendor) }
        let env = config.environment()
        for name in keyEnvs(vendor) {
            STRedact.rememberEnv(name)  // its value is scrubbed from provider errors
            if let v = env[name], !v.isEmpty { return v }
        }
        return STProvidersBase.appKey(vendor)
    }

    /// `create(model, config, vendor)`; throws the ValueError of a bad base URL.
    public static func create(_ model: String, _ config: Config, vendor: String) throws -> SarvamProvider {
        let configured = try config.baseUrl(vendor)
        return SarvamProvider(vendor: vendor, model: model, apiKey: key(config, vendor),
                              baseUrl: configured.isEmpty ? defaultBaseUrl(vendor) : configured,
                              effort: config.reasoningEffort)
    }
}

public final class SarvamProvider: OpenAICompatibleProvider, @unchecked Sendable {
    /// The reasoning effort asked for first: config `reasoning_effort`, else "none".
    public let effort: String

    /// `vendor` is "sarvam" or "murmur-cloud"; an empty `model` is sarvam-105b and an empty `effort` "none".
    public init(vendor: String, model: String, apiKey: String?, baseUrl: String, effort: String = "") {
        let e = STPy.strip(effort)
        self.effort = e.isEmpty ? "none" : e
        let m = STPy.strip(model).isEmpty ? STProvidersSarvam.defaultModel : model
        super.init(m, apiKey: apiKey, baseUrl: baseUrl, vendor: vendor)
    }

    override public var supportsImages: Bool { false }

    var settledKey: String { "\(vendor)|\(model)" }

    /// The reasoning step this model settled on (0 until a refusal).
    public var step: Int { STProvidersSarvam.step(settledKey) }

    override public func headers() throws -> [(String, String)] {
        if !hasKey {
            throw ProviderError(vendor == "murmur-cloud"
                ? "not signed in to Murmur Cloud (sign in in Murmur's settings)"
                : "no Sarvam API key (add it in Murmur's settings or set SARVAM_API_KEY)")
        }
        // Murmur Cloud keeps the model the user chose (without this it treats Sarvam 105B as an old app's default).
        return try super.headers() + (vendor == "murmur-cloud" ? [("x-murmur-model", "chosen")] : [])
    }

    /// The messages as sent: with frames left out, the last user message says so.
    public func messages(_ messages: [Message], droppedFrames: Bool) -> [Message] {
        var out = messages
        guard droppedFrames else { return out }
        let note = STProvidersSarvam.textOnlyNote
        if let i = out.lastIndex(where: { $0.role == "user" }) {
            out[i].content = out[i].content.isEmpty ? note : out[i].content + "\n\n" + note
        } else {
            out.append(Message(role: "user", content: note))
        }
        return out
    }

    /// The request body at reasoning `step`; never an image.
    public func payload(_ messages: [Message], _ maxTokens: Int, step: Int) -> PyValueDict {
        var p = super.payload(messages, [], maxTokens)
        if step == 0 { p["reasoning_effort"] = .str(effort) }
        if step == 1 { p["reasoning_effort"] = .str("low") }
        return p
    }

    override public func payload(_ messages: [Message], _ images: [Frame], _ maxTokens: Int) -> PyValueDict {
        payload(self.messages(messages, droppedFrames: !images.isEmpty), maxTokens, step: step)
    }

    override public func stream(_ messages: [Message], images: [Frame], tools: [ToolSpec], maxTokens: Int)
        -> AsyncThrowingStream<StreamChunk, Error>
    {
        STProvidersBase.generator { yield in
            if self.baseUrl.isEmpty { throw ProviderError("no base URL for \(self.vendor)") }
            let sent = self.messages(messages, droppedFrames: !images.isEmpty)
            var step = self.step
            while true {
                self.timingCell.reset()
                let events = STProvidersHTTP.sseJson(
                    "\(self.baseUrl)/chat/completions", headers: try self.headers(),
                    payload: .dict(self.payload(sent, maxTokens, step: step)), timing: self.timingCell,
                    baseUrl: self.baseUrl)
                var seen = 0
                do {
                    for try await ev in events {
                        seen += 1
                        try STProvidersOpenAICompatible.chatEvent(.dict(ev), vendor: self.vendor,
                                                                  timing: self.timingCell, yield: yield)
                    }
                } catch where seen == 0 && step + 1 < STProvidersSarvam.steps
                    && STProvidersSarvam.refusesReasoning(error)
                {
                    step += 1
                    continue
                }
                try Task.checkCancellation()
                STProvidersSarvam.settle(self.settledKey, step)
                self.timingCell.markDone()
                return
            }
        }
    }
}
