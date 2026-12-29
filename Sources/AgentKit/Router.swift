import Foundation

/// Which model picks the actions for a command (and decides command vs dictation).
public enum RouterChoice: String, CaseIterable, Sendable {
    case local
    case anthropic
    case openai
    /// Sarvam's Token Factory (api.sarvam.ai/v2): Sarvam 105B and open-weight models hosted in India, OpenAI-style.
    /// The same Sarvam key also does speech-to-text, when Sarvam is the speech model.
    case sarvam
    /// Murmur Cloud (MurmurCloud): Sarvam 105B on Murmur's free plan, signed in with an email code instead of a key.
    /// For commands, dictation cleanup and meeting notes; never the memory reader (`allowedForPrivateWork`).
    case cloud

    public static let key = "routerProvider"

    /// The choices meetings, memory and the like may use: everything but Murmur Cloud, whose promise is that your
    /// data stays on your Mac.
    public static var forPrivateWork: [RouterChoice] { allCases.filter(\.allowedForPrivateWork) }
    public var allowedForPrivateWork: Bool { self != .cloud }

    /// Meeting notes may use every choice, Murmur Cloud included (its model is the fast default, GLM, unless another
    /// was picked in Murmur Cloud's own setting). The memory reader still never does (`forPrivateWork`).
    public static var forMeetings: [RouterChoice] { Array(allCases) }
    /// Meetings follow commands, Murmur Cloud included (without a sign-in `Routers.router` hands them the Mac's model).
    public static var currentForMeetings: RouterChoice { current }

    /// The choice for meetings and the like when they follow commands: commands on Murmur Cloud means the model on
    /// this Mac for them.
    public static var currentForPrivateWork: RouterChoice { current.allowedForPrivateWork ? current : .local }

    public static var current: RouterChoice {
        get { UserDefaults.standard.string(forKey: key).flatMap(RouterChoice.init) ?? .local }
        set {
            // Another AI for commands is for Live too, until Live is given one of its own again.
            if newValue != current { CommandChoice.liveOwn = nil }
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }

    public var display: String {
        switch self {
        case .local: return "Local (Ollama)"
        case .anthropic: return "Claude (\(AnthropicRouter.model))"
        case .openai: return "OpenAI (\(OpenAIRouter.model))"
        case .sarvam: return "Sarvam (\(ChatCompletions.sarvam.model))"
        case .cloud: return "Murmur Cloud (free, \(ChatCompletions.cloud.model))"
        }
    }

    /// The provider's name, as messages say it.
    public var provider: String {
        switch self {
        case .local: return "Ollama"
        case .anthropic: return "Anthropic"
        case .openai: return "OpenAI"
        case .sarvam: return "Sarvam"
        case .cloud: return "Murmur Cloud"
        }
    }

    /// The model commands use with this provider.
    public var model: String {
        switch self {
        case .local: return ""
        case .anthropic: return AnthropicRouter.model
        case .openai: return OpenAIRouter.model
        case .sarvam: return ChatCompletions.sarvam.model
        case .cloud: return ChatCompletions.cloud.model
        }
    }

    /// The Keychain account for this provider's API key (nil for local).
    public var keyAccount: String? {
        switch self {
        case .local: return nil
        case .anthropic: return "anthropic"
        case .openai: return "openai"
        case .sarvam: return "sarvam"
        case .cloud: return MurmurCloud.tokenAccount
        }
    }

    /// A key saved (for Murmur Cloud: signed in).
    public var hasKey: Bool { keyAccount.flatMap(Keychain.get).map { !$0.isEmpty } ?? false }
}

/// A conversation turn, independent of any provider's wire format.
public enum RouterTurn: Sendable {
    case user(String)
    case assistant(text: String, calls: [RouterCall])
    case toolResult(callID: String, name: String, content: String)
}

public struct RouterCall: Sendable {
    public let id: String
    public let name: String
    public let arguments: [String: JSONValue]

    public init(id: String, name: String, arguments: [String: JSONValue]) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }
}

public struct RouterReply: Sendable {
    public let text: String
    public let calls: [RouterCall]
}

public struct ToolSpec: @unchecked Sendable {
    public let name: String
    public let description: String
    /// JSON Schema for the arguments.
    public let parameters: [String: Any]

    public init(name: String, description: String, parameters: [String: Any]) {
        self.name = name
        self.description = description
        self.parameters = parameters
    }
}

public enum RouterError: LocalizedError {
    case noKey(String)
    case http(String, Int, String)
    case unreachable(String)

    public var errorDescription: String? {
        switch self {
        case .noKey(let provider) where provider == ChatCompletions.cloudName:
            return "Sign in to Murmur Cloud in Commands & AI, or choose another model for commands."
        case .noKey(let provider): return "No \(provider) API key. Add one under Commands & Assistants."
        case .http(let provider, let code, let detail):
            // Keep the provider's own words: "workspace", "model", "organization" say what's actually wrong.
            let why = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            // Murmur Cloud's refusals arrive already in the app's words (MurmurCloud.Problem): as they are.
            if provider == ChatCompletions.cloudName {
                return why.isEmpty ? MurmurCloud.Problem.from(status: code, code: nil, message: nil).message : why
            }
            if let advice = KeyCheck.advice(provider, code, why) { return advice }
            if code == 401 || code == 403 {
                return "\(provider) rejected the API key (\(code))" + (why.isEmpty ? "." : ": \(why.prefix(160))")
            }
            if code == 429 { return "\(provider) says you're over your rate limit or quota (429)." }
            return "\(provider) returned \(code): \(detail.prefix(120))"
        case .unreachable(let provider) where provider == ChatCompletions.cloudName:
            return MurmurCloud.Problem.unreachable.message
        case .unreachable(let provider): return "Couldn't reach \(provider)."
        }
    }
}

/// A model that can call tools.
public protocol Router: Sendable {
    var name: String { get }
    func chat(system: String, turns: [RouterTurn], tools: [ToolSpec]) async throws -> RouterReply
    /// Picks one of `options` (a forced single tool call / JSON schema). Nil on failure or timeout.
    func choose(system: String, user: String, field: String, options: [String], timeout: TimeInterval) async -> String?
}

/// The last error a cloud router hit, so the app can say what's wrong (a rejected key, no network).
public enum RouterDiagnostics {
    private static let lock = NSLock()
    private static var _lastError: String?

    public static var lastError: String? {
        get { lock.lock(); defer { lock.unlock() }; return _lastError }
        set { lock.lock(); _lastError = newValue; lock.unlock() }
    }

    private static var _lastCause: String?

    /// Why the last request got no answer, for the log ("timed out", "connection lost"): what's shown says less.
    public static var lastCause: String? {
        get { lock.lock(); defer { lock.unlock() }; return _lastCause }
        set { lock.lock(); _lastCause = newValue; lock.unlock() }
    }

    /// True for errors that mean the API key is wrong (401/403).
    public static func isKeyProblem(_ error: String?) -> Bool {
        guard let error else { return false }
        return error.contains("rejected the API key") || error.contains("401") || error.contains("403")
            || AnthropicWorkspace.isNeeded(error)
            || error.contains("No ") && error.contains("API key")
    }
}

/// Organization-wide Anthropic keys aren't tied to one workspace: every request has to name it
/// (`anthropic-workspace-id`). Not a secret, so it's kept in defaults.
public enum AnthropicWorkspace {
    private static let key = "anthropicWorkspaceID"

    public static var id: String? {
        get {
            let value = UserDefaults.standard.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }
        set { UserDefaults.standard.set(newValue ?? "", forKey: key) }
    }

    /// Anthropic said this key needs a workspace ID.
    public static func isNeeded(_ message: String?) -> Bool {
        message?.lowercased().contains("workspace-id") == true || message?.contains("not scoped to a workspace") == true
    }
}

public enum Routers {
    /// The router for the AI commands run on now. Cloud choices without a key fall back to local.
    /// A cloud model whose key was just rejected isn't asked again (every command would wait for the same 401) until
    /// a new key is saved.
    public static func current(localModel: String) -> Router {
        router(for: CommandChoice.forCommands, localModel: localModel)
    }

    /// The router for one choice (meeting notes can use another AI than commands). Cloud choices without a key, or
    /// whose key was just rejected, fall back to local.
    public static func router(for choice: RouterChoice, localModel: String) -> Router {
        let rejected = RouterDiagnostics.isKeyProblem(RouterDiagnostics.lastError)
        switch choice {
        case .anthropic where RouterChoice.anthropic.hasKey && !rejected: return AnthropicRouter()
        case .openai where RouterChoice.openai.hasKey && !rejected: return OpenAIRouter()
        case .sarvam where RouterChoice.sarvam.hasKey && !rejected: return OpenAIRouter(.sarvam)
        case .cloud where RouterChoice.cloud.hasKey: return OpenAIRouter(.cloud)
        default: return OllamaRouter(model: localModel)
        }
    }
}

// MARK: - Shared HTTP

enum HTTP {
    static func postJSON(_ url: URL, headers: [String: String], body: [String: Any], timeout: TimeInterval,
                         provider: String) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            RouterDiagnostics.lastCause = "\(error.localizedDescription) (\((error as NSError).code))"
            throw RouterError.unreachable(provider)
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            RouterDiagnostics.lastCause = "answered \(code)"
            let error = json["error"] as? [String: Any]
            // Murmur Cloud: its refusal in the app's words (a sign-in that stopped working ends here).
            if provider == ChatCompletions.cloudName {
                let problem = MurmurCloud.noted(MurmurCloud.problem(in: data, status: code))
                throw RouterError.http(provider, code, problem.message)
            }
            let detail = (error?["message"] as? String) ?? (json["error"] as? String)
                ?? String(decoding: data.prefix(300), as: UTF8.self)
            throw RouterError.http(provider, code, detail)
        }
        return json
    }

    static func arguments(_ raw: Any?) -> [String: JSONValue] {
        var object = raw as? [String: Any]
        if object == nil, let text = raw as? String {
            object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
        }
        var out: [String: JSONValue] = [:]
        for (key, value) in object ?? [:] { out[key] = JSONValue(value) }
        return out
    }

    static func jsonString(_ arguments: [String: JSONValue]) -> String {
        let plain = arguments.mapValues { value -> Any in
            switch value {
            case .string(let s): return s
            case .number(let n): return n
            case .bool(let b): return b
            case .other(let s): return s
            }
        }
        let data = (try? JSONSerialization.data(withJSONObject: plain)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// The screenshots still sent as images in a conversation: the latest two.
    static func keptScreenshots(_ turns: [RouterTurn]) -> Set<String> {
        var all: [String] = []
        for turn in turns {
            if case .toolResult(_, _, let content) = turn { all += VisionText.split(content).ids }
        }
        return VisionText.kept(all)
    }

    static func plain(_ arguments: [String: JSONValue]) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(jsonString(arguments).utf8))) as? [String: Any] ?? [:]
    }
}

// MARK: - Anthropic (Claude Haiku 5.5 by default)

public struct AnthropicRouter: Router {
    /// `defaults write com.copico.Murmur anthropicModel <id>` to use another model.
    public static var model: String { UserDefaults.standard.string(forKey: "anthropicModel") ?? defaultModel }
    public static let defaultModel = "claude-haiku-5-5"
    /// The model for the task running now (a stronger one for a big task); nil: the one chosen.
    nonisolated(unsafe) public static var taskModel: String?
    public var name: String { "Claude" }
    let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!

    public init() {}

    func headers() throws -> [String: String] {
        guard let key = Keychain.get("anthropic") else { throw RouterError.noKey("Anthropic") }
        var headers = ["x-api-key": key, "anthropic-version": "2023-06-01"]
        if let workspace = AnthropicWorkspace.id { headers["anthropic-workspace-id"] = workspace }
        return headers
    }

    private func messages(_ turns: [RouterTurn]) -> [[String: Any]] {
        var out: [[String: Any]] = []
        let kept = HTTP.keptScreenshots(turns)
        for turn in turns {
            switch turn {
            case .user(let text):
                out.append(["role": "user", "content": text])
            case .assistant(let text, let calls):
                var blocks: [[String: Any]] = []
                if !text.isEmpty { blocks.append(["type": "text", "text": text]) }
                for call in calls {
                    blocks.append(["type": "tool_use", "id": call.id, "name": call.name,
                                   "input": HTTP.plain(call.arguments)])
                }
                out.append(["role": "assistant", "content": blocks])
            case .toolResult(let id, _, let content):
                // A screenshot in the result goes in as an image (the latest two; older ones are only mentioned).
                let (text, shots) = VisionText.split(content)
                var parts: [[String: Any]] = [["type": "text", "text": text.isEmpty ? "(screenshot)" : text]]
                for shot in shots {
                    if kept.contains(shot), let jpeg = ScreenshotStore.shared.get(shot) {
                        parts.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg",
                                                                  "data": jpeg.base64EncodedString()]])
                    } else {
                        parts.append(["type": "text", "text": "(an older screenshot, left out)"])
                    }
                }
                let block: [String: Any] = ["type": "tool_result", "tool_use_id": id,
                                            "content": shots.isEmpty ? content as Any : parts as Any]
                // Consecutive results belong in one user message.
                if var last = out.last, last["role"] as? String == "user", var blocks = last["content"] as? [[String: Any]],
                   blocks.first?["type"] as? String == "tool_result" {
                    blocks.append(block)
                    last["content"] = blocks
                    out[out.count - 1] = last
                } else {
                    out.append(["role": "user", "content": [block]])
                }
            }
        }
        return out
    }

    func base(system: String, maxTokens: Int) -> [String: Any] {
        // Fastest settings: no thinking first where the model allows that, low effort.
        ClaudeModel.base(model: Self.taskModel ?? Self.model, system: system, maxTokens: maxTokens)
    }

    /// Sends a request. A setting this model turns out not to take is left out and it's asked again; a stronger model
    /// this key can't use gives way to the one chosen in Settings.
    private func post(_ first: [String: Any], timeout: TimeInterval) async throws -> [String: Any] {
        var body = first
        var left = 3
        while true {
            do {
                return try await HTTP.postJSON(endpoint, headers: try headers(), body: body, timeout: timeout,
                                               provider: "Anthropic")
            } catch RouterError.http(let provider, let code, let detail) {
                left -= 1
                if left > 0, code == 400, let next = ClaudeModel.without(detail, in: body) {
                    body = next
                    continue
                }
                if left > 0, [403, 404].contains(code), let task = Self.taskModel, body["model"] as? String == task,
                   task != Self.model {
                    Self.taskModel = nil
                    var again = ClaudeModel.base(model: Self.model, system: "", maxTokens: 8192)
                    for (key, value) in body where !["model", "thinking", "max_tokens"].contains(key) { again[key] = value }
                    body = again
                    continue
                }
                throw RouterError.http(provider, code, detail)
            }
        }
    }

    public func chat(system: String, turns: [RouterTurn], tools: [ToolSpec]) async throws -> RouterReply {
        // Room for a whole report in one answer: cut off at 2,048 it ended mid-sentence. Only what's written is paid for.
        var body = base(system: system, maxTokens: 8192)
        body["messages"] = messages(turns)
        if !tools.isEmpty {
            body["tools"] = tools.map { tool -> [String: Any] in
                ["name": tool.name, "description": tool.description, "input_schema": tool.parameters]
            }
        }
        let json = try await post(body, timeout: 120)
        var text = ""
        var calls: [RouterCall] = []
        for block in json["content"] as? [[String: Any]] ?? [] {
            switch block["type"] as? String {
            case "text": text += block["text"] as? String ?? ""
            case "tool_use":
                calls.append(RouterCall(id: block["id"] as? String ?? UUID().uuidString,
                                        name: block["name"] as? String ?? "", arguments: HTTP.arguments(block["input"])))
            default: break
            }
        }
        return RouterReply(text: text, calls: calls)
    }

    public func choose(system: String, user: String, field: String, options: [String],
                       timeout: TimeInterval) async -> String? {
        // One word, wanted at once. A model that can't be made to answer with a tool leaves it to Haiku, which can.
        let chosen = Self.taskModel ?? Self.model
        var body = ClaudeModel.base(model: ClaudeModel.takesForcedTool(chosen) ? chosen : Self.defaultModel,
                                    system: system, maxTokens: 64)
        body["messages"] = [["role": "user", "content": user]]
        let schema: [String: Any] = ["type": "object", "properties": [field: ["type": "string", "enum": options]],
                                     "required": [field]]
        let answerTool: [String: Any] = ["name": "answer", "description": "Give the answer", "input_schema": schema]
        body["tools"] = [answerTool]
        body["tool_choice"] = ["type": "tool", "name": "answer"]
        let json: [String: Any]
        do {
            json = try await post(body, timeout: timeout)
            RouterDiagnostics.lastError = nil
        } catch {
            RouterDiagnostics.lastError = error.localizedDescription
            return nil
        }
        for block in json["content"] as? [[String: Any]] ?? [] where block["type"] as? String == "tool_use" {
            return (block["input"] as? [String: Any])?[field] as? String
        }
        return nil
    }
}

// MARK: - OpenAI (GPT-6 Luna by default)

/// A provider that speaks OpenAI's Chat Completions: OpenAI itself, and Sarvam's Token Factory (the same API in
/// front of the models it hosts). What differs is where to send it, the key, the model, and how to turn reasoning down.
public struct ChatCompletions: Sendable {
    public let name: String
    public let keyAccount: String
    public let endpoint: URL
    /// The UserDefaults key holding the model picked, and the model when none is.
    public let modelKey: String
    public let defaultModel: String
    /// Sent with every request.
    public let extraHeaders: [String: String]
    /// How to ask for no (or little) reasoning, best first: a router picks tools fast with reasoning off, as Claude
    /// runs here with thinking off. A model that refuses one is asked with the next, and that's remembered for it.
    let reasoningSteps: [Reasoning]
    /// True when the user has no say in the model (Murmur Cloud's is picked by the router): the setting is ignored.
    var fixedModel: Bool = false

    /// One way of asking for little reasoning, as request fields.
    enum Reasoning: Sendable {
        /// OpenAI's `reasoning_effort`.
        case effort(String)
        /// Nothing about reasoning (the model's own default).
        case unsaid

        var fields: [String: Any] {
            switch self {
            case .effort(let level): return ["reasoning_effort": level]
            case .unsaid: return [:]
            }
        }
    }

    public var model: String { fixedModel ? defaultModel : (UserDefaults.standard.string(forKey: modelKey) ?? defaultModel) }

    public static let openai = ChatCompletions(
        name: "OpenAI", keyAccount: "openai", endpoint: URL(string: "https://api.openai.com/v1/chat/completions")!,
        modelKey: "openaiModel", defaultModel: "gpt-6-luna", extraHeaders: [:],
        // GPT-5.4 and later refuse tools alongside reasoning on Chat Completions and reason by default ("set
        // reasoning_effort to 'none'"); an older model that doesn't take "none" is asked without it.
        reasoningSteps: [.effort("none"), .unsaid])

    public static let sarvam = ChatCompletions(
        name: "Sarvam", keyAccount: "sarvam", endpoint: URL(string: "https://api.sarvam.ai/v2/chat/completions")!,
        modelKey: "sarvamModel", defaultModel: ModelCatalog.cloudDefault, extraHeaders: [:],
        // Sarvam 105B and DeepSeek turn reasoning off with "none"; GLM 5.3 Flash can't (it always thinks) but takes
        // "low" (left to itself it thinks at "high", far slower); Gemma takes neither.
        reasoningSteps: [.effort("none"), .effort("low"), .unsaid])

    /// Murmur Cloud's name, as errors carry it.
    public static let cloudName = "Murmur Cloud"

    /// Sarvam's Token Factory through Murmur Cloud: the sign-in token in place of a key (its own model setting, as
    /// Murmur Cloud passes on only the models its allowance was priced for, listed at /models). The header tells it
    /// the model was chosen here: without it, Sarvam 105B means an app from before there was a choice.
    /// The model for the task running now (the router's pick for its size); nil: Murmur Cloud's default.
    nonisolated(unsafe) public static var cloudTaskModel: String?

    /// Murmur Cloud on `model` (nil: the default), for a router of its own (a split task's planner and workers).
    public static func cloud(model: String?) -> ChatCompletions {
        let saved = cloudTaskModel
        cloudTaskModel = model
        defer { cloudTaskModel = saved }
        return cloud
    }

    public static var cloud: ChatCompletions {
        ChatCompletions(name: cloudName, keyAccount: MurmurCloud.tokenAccount,
                        endpoint: MurmurCloud.sarvam("/v2/chat/completions"), modelKey: "murmurCloudModel",
                        defaultModel: cloudTaskModel ?? ModelCatalog.cloudDefault, extraHeaders: ["x-murmur-model": "chosen"],
                        reasoningSteps: [.effort("none"), .effort("low"), .unsaid], fixedModel: true)
    }

    /// The reasoning step each model settled on (by provider and model), for this launch.
    nonisolated(unsafe) static var settled: [String: Int] = [:]
    private static let settledLock = NSLock()

    func step(for model: String) -> Int { Self.settledLock.withLock { Self.settled["\(name)|\(model)"] ?? 0 } }
    func settle(_ model: String, at step: Int) { Self.settledLock.withLock { Self.settled["\(name)|\(model)"] = step } }
}

public struct OpenAIRouter: Router {
    /// `defaults write com.copico.Murmur openaiModel <id>` to use another model.
    public static var model: String { ChatCompletions.openai.model }
    public let provider: ChatCompletions
    public var name: String { provider.name }
    private var endpoint: URL { provider.endpoint }

    public init(_ provider: ChatCompletions = .openai) { self.provider = provider }

    func headers() throws -> [String: String] {
        guard let key = Keychain.get(provider.keyAccount) else { throw RouterError.noKey(provider.name) }
        return provider.extraHeaders.merging(["Authorization": "Bearer \(key)"]) { _, own in own }
    }

    /// Posts with as little reasoning as the model takes: the remembered step, or the next when it refuses one.
    private func post(_ body: [String: Any], timeout: TimeInterval) async throws -> [String: Any] {
        let model = body["model"] as? String ?? provider.model
        var step = provider.step(for: model)
        while true {
            var request = body
            for (key, value) in provider.reasoningSteps[min(step, provider.reasoningSteps.count - 1)].fields {
                request[key] = value
            }
            do {
                let json = try await HTTP.postJSON(endpoint, headers: try headers(), body: request, timeout: timeout,
                                                   provider: provider.name)
                provider.settle(model, at: step)
                return json
            } catch RouterError.http(_, 400, let detail)
                        where step + 1 < provider.reasoningSteps.count && detail.localizedCaseInsensitiveContains("reason") {
                step += 1
            }
        }
    }

    private func messages(system: String, _ turns: [RouterTurn]) -> [[String: Any]] {
        var out: [[String: Any]] = [["role": "system", "content": system]]
        let kept = HTTP.keptScreenshots(turns)
        // Tool messages can't carry images: a screenshot goes in a user message right after the step's results.
        var pending: [String] = []
        func flush() {
            let images = pending.compactMap { ScreenshotStore.shared.get($0) }
            pending = []
            guard !images.isEmpty else { return }
            var parts: [[String: Any]] = [["type": "text", "text": "The screenshot from the step above:"]]
            for jpeg in images {
                parts.append(["type": "image_url",
                              "image_url": ["url": "data:image/jpeg;base64," + jpeg.base64EncodedString()]])
            }
            out.append(["role": "user", "content": parts])
        }
        for turn in turns {
            if case .toolResult = turn {} else { flush() }
            switch turn {
            case .user(let text):
                out.append(["role": "user", "content": text])
            case .assistant(let text, let calls):
                var message: [String: Any] = ["role": "assistant", "content": text]
                if !calls.isEmpty {
                    message["tool_calls"] = calls.map { call -> [String: Any] in
                        let function: [String: Any] = ["name": call.name, "arguments": HTTP.jsonString(call.arguments)]
                        return ["id": call.id, "type": "function", "function": function]
                    }
                }
                out.append(message)
            case .toolResult(let id, _, let content):
                let (text, shots) = VisionText.split(content)
                out.append(["role": "tool", "tool_call_id": id, "content": shots.isEmpty ? content
                            : text + (shots.contains(where: kept.contains) ? "\n(Screenshot below.)" : "\n(An older screenshot, left out.)")])
                pending += shots.filter(kept.contains)
            }
        }
        flush()
        return out
    }

    private func toolList(_ tools: [ToolSpec]) -> [[String: Any]] {
        tools.map { tool -> [String: Any] in
            let function: [String: Any] = ["name": tool.name, "description": tool.description,
                                           "parameters": tool.parameters]
            return ["type": "function", "function": function]
        }
    }

    public func chat(system: String, turns: [RouterTurn], tools: [ToolSpec]) async throws -> RouterReply {
        var body: [String: Any] = ["model": provider.model, "messages": messages(system: system, turns)]
        if !tools.isEmpty {
            body["tools"] = toolList(tools)   // an empty list is an error; none means plain text
        }
        let json = try await post(body, timeout: 60)
        let message = ((json["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]) ?? [:]
        let calls = (message["tool_calls"] as? [[String: Any]] ?? []).compactMap { call -> RouterCall? in
            guard let function = call["function"] as? [String: Any], let name = function["name"] as? String else {
                return nil
            }
            return RouterCall(id: call["id"] as? String ?? UUID().uuidString, name: name,
                              arguments: HTTP.arguments(function["arguments"]))
        }
        return RouterReply(text: message["content"] as? String ?? "", calls: calls)
    }

    public func choose(system: String, user: String, field: String, options: [String],
                       timeout: TimeInterval) async -> String? {
        let schema: [String: Any] = ["type": "object", "properties": [field: ["type": "string", "enum": options]],
                                     "required": [field]]
        let tool = ToolSpec(name: "answer", description: "Give the answer", parameters: schema)
        let body: [String: Any] = [
            "model": provider.model,
            "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
            "tools": toolList([tool]),
            "tool_choice": ["type": "function", "function": ["name": "answer"]] as [String: Any],
        ]
        let json: [String: Any]
        do {
            json = try await post(body, timeout: timeout)
            RouterDiagnostics.lastError = nil
        } catch {
            RouterDiagnostics.lastError = error.localizedDescription
            return nil
        }
        guard let message = (json["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any],
              let call = (message["tool_calls"] as? [[String: Any]])?.first,
              let function = call["function"] as? [String: Any] else { return nil }
        return HTTP.arguments(function["arguments"])[field]?.description
    }
}

extension OpenAIRouter {
    /// One question about one picture, answered in words: how Murmur Cloud's vision model looks at a screenshot
    /// (`CloudVision`). The picture goes in this one request and nowhere else in the conversation.
    public func see(_ prompt: String, jpeg: Data, maxTokens: Int) async throws -> String {
        let parts: [[String: Any]] = [
            ["type": "text", "text": prompt],
            ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + jpeg.base64EncodedString()]],
        ]
        let message: [String: Any] = ["role": "user", "content": parts]
        let body: [String: Any] = ["model": provider.model, "messages": [message], "max_tokens": maxTokens, "temperature": 0]
        let json = try await post(body, timeout: 30)
        let reply = ((json["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]) ?? [:]
        return reply["content"] as? String ?? ""
    }
}

// MARK: - Ollama (local)

public struct OllamaRouter: Router {
    public let model: String
    public var name: String { "Local model" }

    public init(model: String) {
        self.model = model
    }

    private func messages(system: String, _ turns: [RouterTurn]) -> [[String: Any]] {
        var out: [[String: Any]] = [["role": "system", "content": system]]
        for turn in turns {
            switch turn {
            case .user(let text):
                out.append(["role": "user", "content": text])
            case .assistant(let text, let calls):
                let list = calls.map { call -> [String: Any] in
                    let function: [String: Any] = ["name": call.name, "arguments": HTTP.plain(call.arguments)]
                    return ["function": function]
                }
                out.append(["role": "assistant", "content": text, "tool_calls": list])
            case .toolResult(_, let name, let content):
                // This model doesn't see images: the screenshot's description is already in the text.
                out.append(["role": "tool", "tool_name": name, "content": VisionText.split(content).text])
            }
        }
        return out
    }

    public func chat(system: String, turns: [RouterTurn], tools: [ToolSpec]) async throws -> RouterReply {
        let list = tools.map { tool -> [String: Any] in
            let function: [String: Any] = ["name": tool.name, "description": tool.description,
                                           "parameters": tool.parameters]
            return ["type": "function", "function": function]
        }
        // Plain text (no tools) is writing for you: capped, so a summary can't run to pages.
        let client = OllamaClient(model: model)
        var history = messages(system: system, turns)
        var reply = try await client.chat(messages: history, tools: list, maxTokens: tools.isEmpty ? 700 : nil)
        var text = ModelOutput.answer(reply.content)
        // Only reasoning came back (the model ignored "think": false and ran out of room mid-thought): ask once
        // more with Qwen's own switch and more room, so the answer gets written.
        if text.isEmpty, reply.toolCalls.isEmpty, ModelOutput.hadReasoning(reply.content),
           let last = history.indices.last, history[last]["role"] as? String == "user" {
            history[last]["content"] = "\(history[last]["content"] as? String ?? "")\n\n/no_think Reply with the answer only."
            reply = try await client.chat(messages: history, tools: list, maxTokens: tools.isEmpty ? 1500 : nil)
            text = ModelOutput.answer(reply.content)
        }
        let calls = reply.toolCalls.enumerated().map { index, call in
            RouterCall(id: "call_\(index)", name: call.name, arguments: Self.withoutReasoning(call.arguments))
        }
        return RouterReply(text: text, calls: calls)
    }

    /// Text a tool call carries (a reply, a summary to paste) never includes the model's reasoning either.
    static func withoutReasoning(_ arguments: [String: JSONValue]) -> [String: JSONValue] {
        arguments.mapValues { value in
            guard case .string(let text) = value, ModelOutput.hadReasoning(text) else { return value }
            return .string(ModelOutput.answer(text))
        }
    }

    public func choose(system: String, user: String, field: String, options: [String],
                       timeout: TimeInterval) async -> String? {
        let schema: [String: Any] = ["type": "object", "properties": [field: ["type": "string", "enum": options]],
                                     "required": [field]]
        let answer = await OllamaClient(model: model).decide(system: system, user: user, schema: schema,
                                                            timeout: timeout)
        return answer?[field] as? String
    }
}


/// Checks an API key before you rely on it: the shape first, then one cheap call to the provider (listing models).
public enum KeyCheck {
    /// What looks wrong with a key's shape, or nil.
    public static func shapeProblem(_ choice: RouterChoice, _ key: String) -> String? {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        switch choice {
        case .openai where !key.hasPrefix("sk-"):
            return "OpenAI keys start with “sk-” (project keys with “sk-proj-”). This one starts with “\(key.prefix(6))…”, so part of it may be missing."
        case .anthropic where !key.hasPrefix("sk-ant-"):
            return "Anthropic keys start with “sk-ant-”. This one starts with “\(key.prefix(6))…”, so part of it may be missing."
        default:
            return key.count < 20 ? "That key looks too short." : nil
        }
    }

    /// What to do about a provider's refusal, in plain words, when it's one of the usual ones; else nil.
    public static func advice(_ provider: String, _ code: Int, _ detail: String) -> String? {
        let lower = detail.lowercased()
        if provider == "OpenAI", lower.contains("missing scopes") || lower.contains("insufficient permissions") {
            return "OpenAI rejected the API key (\(code)): it's a restricted key that isn't allowed to make chat "
                + "requests. At platform.openai.com → API keys, edit the key and set Permissions to All (or "
                + "Restricted with Model capabilities → Write), then try again."
        }
        if code == 404 || lower.contains("does not exist") || lower.contains("model_not_found")
            || lower.contains("not_found_error") && lower.contains("model") {
            let model = RouterChoice.allCases.first { $0.provider == provider }?.model ?? AnthropicRouter.model
            return "\(provider) can't use the model “\(model)” with this key (\(code)). Choose another model under "
                + "Commands & AI → API keys."
        }
        if code == 429, lower.contains("quota") || lower.contains("billing") || lower.contains("credit") {
            return "\(provider) says the account has no API credit left (\(code)). API use is billed separately from "
                + "a ChatGPT or Claude subscription: add credit in the \(provider) console."
        }
        return nil
    }

    /// Asks the provider whether the saved key works, with a one-token request to the same model and endpoint
    /// commands use (listing models passes for keys that still can't chat). Nil when it works, else what's wrong.
    public static func verify(_ choice: RouterChoice) async -> String? {
        if choice == .cloud {
            guard MurmurCloud.isSignedIn else { return "Not signed in to Murmur Cloud." }
            do {
                _ = try await MurmurCloud.refresh()
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        guard let account = choice.keyAccount, let key = Keychain.get(account) else { return "No key saved." }
        var request: URLRequest
        let body: [String: Any]
        switch choice {
        case .openai:
            request = URLRequest(url: URL(string: "https://api.openai.com/v1/chat/completions")!)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            body = ["model": OpenAIRouter.model, "max_completion_tokens": 16,
                    "messages": [["role": "user", "content": "Reply with OK."]]]
        case .sarvam:
            let sarvam = ChatCompletions.sarvam
            request = URLRequest(url: sarvam.endpoint)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            body = ["model": sarvam.model, "max_tokens": 64, "reasoning_effort": "none",
                    "messages": [["role": "user", "content": "Reply with OK."]]]
        case .anthropic:
            request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            if let workspace = AnthropicWorkspace.id {
                request.setValue(workspace, forHTTPHeaderField: "anthropic-workspace-id")
            }
            body = ["model": AnthropicRouter.model, "max_tokens": 1,
                    "messages": [["role": "user", "content": "Reply with OK."]]]
        case .local, .cloud:
            return nil
        }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 20
        let provider = choice.provider
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let code = (response as? HTTPURLResponse)?.statusCode else {
            return "Couldn't reach \(provider) to check the key. Check your internet connection."
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let detail = ((json?["error"] as? [String: Any])?["message"] as? String) ?? ""
        if code == 200 {
            RouterDiagnostics.lastError = nil
            return nil
        }
        if AnthropicWorkspace.isNeeded(detail) {
            RouterDiagnostics.lastError = detail
            return "This Anthropic key belongs to your whole organization, so Murmur also needs the ID of the "
                + "workspace to use. Find it in the Anthropic Console under Settings → Workspaces."
        }
        RouterDiagnostics.lastError = RouterError.http(provider, code, detail).localizedDescription
        if let advice = advice(provider, code, detail) { return advice }
        switch code {
        case 401:
            return "\(provider) rejected this key (401)" + (detail.isEmpty ? "." : ": \(detail.prefix(200))")
                + " Copy the whole key again from your \(provider) account."
        case 403:
            return "\(provider) refused this key (403)" + (detail.isEmpty ? "." : ": \(detail.prefix(200))")
                + " Check the key's project or workspace permissions in your \(provider) console."
        case 400:
            // Signed in fine; the request itself was refused (a model's parameter rules): commands may still work.
            RouterDiagnostics.lastError = nil
            return nil
        default:
            return "\(provider) answered \(code) when checking the key"
                + (detail.isEmpty ? "" : ": \(detail.prefix(200))") + ". It may still work; try a command."
        }
    }
}
