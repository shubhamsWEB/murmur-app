import Foundation

/// What a Claude model takes in a request. They differ: sent the wrong setting, one refuses the whole request (400), so
/// nothing that asks it works at all. (29 Dec 2026: "thinking off" was sent to all of them, and Sonnet 5.5 and 5.6
/// refuse it.) Any model Murmur doesn't know is asked the way the newest ones are, which every current one takes.
enum ClaudeModel {
    /// How this model is asked not to think first; nil when it always thinks (nothing is sent, and low effort keeps
    /// it short).
    static func noThinking(_ model: String) -> String? {
        if model.hasPrefix("claude-sonnet-5-5") { return "between_tools" }
        let takesOff = ["claude-haiku-5-5", "claude-haiku-4", "claude-sonnet-4", "claude-opus-4", "claude-3"]
        if takesOff.contains(where: { model.hasPrefix($0) }) { return "disabled" }
        // Sonnet 5 and Opus 5 themselves (also with a date after), not 5.5 or 5.6.
        for name in ["claude-sonnet-5", "claude-opus-5"] {
            guard model.hasPrefix(name) else { continue }
            let rest = model.dropFirst(name.count)
            if rest.isEmpty || (rest.count == 9 && rest.first == "-" && rest.dropFirst().allSatisfy(\.isNumber)) {
                return "disabled"
            }
        }
        return nil
    }

    /// Whether it can be made to answer with one given tool (`tool_choice`), as a quick choice between options needs.
    /// The models that can't have their thinking turned off refuse that too.
    static func takesForcedTool(_ model: String) -> Bool { noThinking(model) == "disabled" }

    /// The start of a request: the model, as little thinking as it allows, and low effort. What it thinks counts
    /// toward `maxTokens`, so a model that always thinks gets room for that on top.
    static func base(model: String, system: String, maxTokens: Int) -> [String: Any] {
        var body: [String: Any] = ["model": model, "system": system, "output_config": ["effort": "low"]]
        if let off = noThinking(model) {
            body["thinking"] = ["type": off]
            body["max_tokens"] = maxTokens
        } else {
            body["max_tokens"] = maxTokens + 4096
        }
        return body
    }

    /// A refused request made again with what the refusal was about taken out, or nil when the refusal is about
    /// something else (a key, the credit, the text). For models newer than the list above: each new one has dropped a
    /// setting the one before took, and a dropped setting must cost one request, not every task.
    static func without(_ detail: String, in body: [String: Any]) -> [String: Any]? {
        let words = detail.lowercased()
        var next = body
        if words.contains("thinking"), next.removeValue(forKey: "thinking") != nil {
            next["max_tokens"] = (body["max_tokens"] as? Int ?? 0) + 4096
            return next
        }
        if words.contains("tool_choice"), next["tool_choice"] != nil {
            next["tool_choice"] = ["type": "auto"]
            return next["tool_choice"] as? [String: String] == body["tool_choice"] as? [String: String] ? nil : next
        }
        if words.contains("effort") || words.contains("output_config"), next.removeValue(forKey: "output_config") != nil {
            return next
        }
        return nil
    }
}
