import Foundation

/// The models each cloud provider offers for commands, read from the provider itself so Settings always lists the
/// latest ones: Murmur Cloud's own list (GET /models, the models its allowance is priced for), and with the user's key,
/// Sarvam's Token Factory, Anthropic and OpenAI (each one's GET /models). The last list read is kept, so Settings opens
/// with it at once and works offline.
public enum ModelCatalog {
    public enum Source: String, CaseIterable, Sendable {
        case cloud, sarvam, anthropic, openai
    }

    public struct Option: Codable, Hashable, Sendable, Identifiable {
        public let id: String
        public let name: String
        /// A few words on what it's good at (Murmur Cloud's list only).
        public var note: String = ""
        public init(id: String, name: String, note: String = "") {
            self.id = id
            self.name = name
            self.note = note
        }
    }

    /// Murmur Cloud's default, and the default with a Sarvam key: GLM 5.3 Flash was the most careful of Sarvam's
    /// models on Murmur's own command prompt (18 Dec 2026), where Sarvam 105B marked the wrong element.
    public static let cloudDefault = "glm5.3-flash"

    /// Murmur Cloud's list before it has been read: what it serves today.
    static let cloudFallback = [
        Option(id: "glm5.3-flash", name: "GLM 5.3 Flash", note: "Careful and quick. The default."),
        Option(id: "gemma4", name: "Gemma 4 31B", note: "Fast, by Google."),
        Option(id: "deepseekv4.1-flash-1214", name: "DeepSeek V4.1 Flash", note: "Writes the fullest answers."),
        Option(id: "glm5.3", name: "GLM 5.3", note: "The big one, for long and tricky tasks."),
        Option(id: "sarvam-105b", name: "Sarvam 105B", note: "Sarvam's own, strongest in Indian languages."),
    ]

    // MARK: The kept lists

    private static func key(_ source: Source) -> String { "modelList.\(source.rawValue)" }

    /// The list last read for `source` (Murmur Cloud's built-in one until then; empty for the others).
    public static func cached(_ source: Source) -> [Option] {
        if let data = UserDefaults.standard.data(forKey: key(source)),
           let list = try? JSONDecoder().decode([Option].self, from: data), !list.isEmpty {
            return list
        }
        return source == .cloud ? cloudFallback : []
    }

    static func keep(_ list: [Option], for source: Source) {
        guard !list.isEmpty, let data = try? JSONEncoder().encode(list) else { return }
        UserDefaults.standard.set(data, forKey: key(source))
    }

    /// The choices to show: the list, with the current model added when the list doesn't have it (a model chosen
    /// before, or typed with `defaults write`), so a choice is never silently changed.
    public static func choices(_ source: Source, current: String) -> [Option] {
        let list = cached(source)
        if current.isEmpty || list.contains(where: { $0.id == current }) { return list }
        return [Option(id: current, name: current)] + list
    }

    // MARK: Reading the lists

    public enum Failure: Error, LocalizedError {
        case noKey(String)
        case refused(String, Int)
        case unreadable(String)
        public var errorDescription: String? {
            switch self {
            case .noKey(let who): return "Add a \(who) key first."
            case .refused(let who, let status): return "\(who) refused the list (HTTP \(status)). Check the key."
            case .unreadable(let who): return "\(who)'s list couldn't be read."
            }
        }
    }

    /// Reads `source`'s list now, keeps it and returns it.
    @discardableResult
    public static func refresh(_ source: Source) async throws -> [Option] {
        let (request, who) = try request(for: source)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw Failure.refused(who, status) }
        let list: [Option]
        switch source {
        case .cloud: list = parseCloud(data)
        case .sarvam: list = parseSarvam(data)
        case .anthropic: list = parseAnthropic(data)
        case .openai: list = parseOpenAI(data)
        }
        guard !list.isEmpty else { throw Failure.unreadable(who) }
        keep(list, for: source)
        return list
    }

    static func request(for source: Source) throws -> (URLRequest, String) {
        var request: URLRequest
        let who: String
        switch source {
        case .cloud:
            who = ChatCompletions.cloudName
            request = URLRequest(url: MurmurCloud.base.appendingPathComponent("models"))
        case .sarvam:
            who = "Sarvam"
            guard let key = Keychain.get("sarvam") else { throw Failure.noKey(who) }
            request = URLRequest(url: URL(string: "https://api.sarvam.ai/v2/models")!)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        case .anthropic:
            who = "Anthropic"
            guard let key = Keychain.get("anthropic") else { throw Failure.noKey(who) }
            request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=100")!)
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            if let workspace = AnthropicWorkspace.id { request.setValue(workspace, forHTTPHeaderField: "anthropic-workspace-id") }
        case .openai:
            who = "OpenAI"
            guard let key = Keychain.get("openai") else { throw Failure.noKey(who) }
            request = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = 15
        return (request, who)
    }

    private static func object(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    /// Murmur Cloud: `{default, models: [{id, name, note}]}`, in its order (the default first).
    static func parseCloud(_ data: Data) -> [Option] {
        (object(data)["models"] as? [[String: Any]] ?? []).compactMap { m in
            guard let id = m["id"] as? String, !id.isEmpty else { return nil }
            return Option(id: id, name: m["name"] as? String ?? id, note: m["note"] as? String ?? "")
        }
    }

    /// Sarvam: `{models: [{id, display_name, type, supports_tools, access}]}`. Commands need a chat model that takes
    /// tools and that any key can use (Provisioned Throughput ones are enabled per organisation).
    static func parseSarvam(_ data: Data) -> [Option] {
        (object(data)["models"] as? [[String: Any]] ?? []).compactMap { m in
            guard let id = m["id"] as? String, (m["type"] as? String ?? "chat") == "chat",
                  m["supports_tools"] as? Bool ?? false, (m["access"] as? String ?? "standard") == "standard"
            else { return nil }
            return Option(id: id, name: m["display_name"] as? String ?? id)
        }
    }

    /// Anthropic: `{data: [{id, display_name, created_at}]}`, newest first already.
    static func parseAnthropic(_ data: Data) -> [Option] {
        (object(data)["data"] as? [[String: Any]] ?? []).compactMap { m in
            guard let id = m["id"] as? String, id.hasPrefix("claude") else { return nil }
            return Option(id: id, name: m["display_name"] as? String ?? id)
        }
    }

    /// Words in an OpenAI model's name that mean it isn't a chat model commands can use.
    static let openAINotChat = ["audio", "realtime", "tts", "transcribe", "image", "search", "embedding", "moderation",
                                "instruct", "codex", "dall-e", "whisper", "babbage", "davinci", "computer-use", "sora"]

    /// OpenAI: `{data: [{id, created}]}`: the GPT and o-series chat models, newest first.
    static func parseOpenAI(_ data: Data) -> [Option] {
        let models = (object(data)["data"] as? [[String: Any]] ?? []).compactMap { m -> (String, Double)? in
            guard let id = m["id"] as? String else { return nil }
            let lower = id.lowercased()
            let family = lower.hasPrefix("gpt-") || lower.hasPrefix("chatgpt-")
                || (lower.hasPrefix("o") && lower.dropFirst().first?.isNumber == true)
            guard family, !openAINotChat.contains(where: lower.contains) else { return nil }
            return (id, (m["created"] as? NSNumber)?.doubleValue ?? 0)
        }
        return models.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }.map { Option(id: $0.0, name: $0.0) }
    }
}
