import Foundation

/// A minimal client for Ollama's chat API with tool calling (http://127.0.0.1:11434/api/chat), local only.
public struct OllamaClient: Sendable {
    public struct ToolCall: Sendable {
        public let name: String
        public let arguments: [String: JSONValue]
    }

    public struct Reply: Sendable {
        public let content: String
        public let toolCalls: [ToolCall]
    }

    public enum OllamaError: LocalizedError {
        case notRunning
        case modelMissing(String)
        case bad(String)

        public var errorDescription: String? {
            switch self {
            case .notRunning:
                // Not there at all is a different fix from not open.
                return OllamaProbe.isInstalled ? "Ollama isn't running. Open the Ollama app, then try again."
                    : CommandAgent.needsModel
            case .modelMissing(let model): return "The model \(model) isn't installed. Run: ollama pull \(model)"
            case .bad(let detail): return "Ollama returned an error: \(detail)"
            }
        }
    }

    public let base = URL(string: "http://127.0.0.1:11434")!
    public var model: String

    /// The context the model gets, in tokens. Ollama's own default is 4,096 on Macs with up to about 32 GB, and it
    /// silently cuts a longer prompt from the start: Murmur's instructions and tools alone are longer than that, so
    /// the model lost its instructions. Every call sends the same size (a different one makes Ollama reload the
    /// model): 16K, or 8K on an 8 GB Mac.
    public static let contextWindow: Int = ProcessInfo.processInfo.physicalMemory <= 9 * 1_073_741_824 ? 8192 : 16384

    /// Options for every call: the context size, plus `extra`.
    static func options(_ extra: [String: Any] = [:]) -> [String: Any] {
        var options: [String: Any] = ["num_ctx": contextWindow]
        for (key, value) in extra { options[key] = value }
        return options
    }

    public init(model: String) {
        self.model = model
    }

    /// One chat turn. `messages` are Ollama message objects; `tools` are function definitions.
    /// `maxTokens`: a cap on the answer (a small local model can ramble on for thousands of words).
    public func chat(messages: [[String: Any]], tools: [[String: Any]], maxTokens: Int? = nil) async throws -> Reply {
        // Ollama rejects the whole reply when the model writes a tool call it can't read ("expected element type
        // <function> but have <parameter>"). At temperature 0 asking again gives the same reply, so the retries
        // sample a little (0.4, then 0.7): a different wording of the same step, nearly always well formed.
        var attempt = 0
        while true {
            do {
                return try await chatOnce(messages: messages, tools: tools, maxTokens: maxTokens,
                                          temperature: [0, 0.4, 0.7][attempt])
            } catch OllamaError.bad(let message) where attempt < 2 && Self.isMalformedToolCall(message) {
                attempt += 1
            }
        }
    }

    /// Ollama's error for a tool call it couldn't parse from the model's text.
    static func isMalformedToolCall(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("element type") || lower.contains("tool call") || lower.contains("parse")
    }

    /// Whether this model is answered by Murmur's built-in engine: Murmur Agent once downloaded, and any local model
    /// when Ollama isn't on this Mac (a command then still has a model).
    var builtIn: Bool {
        BuiltInAgent.installed && (BuiltInAgent.serves(model) || !OllamaProbe.isInstalled)
    }

    private func chatOnce(messages: [[String: Any]], tools: [[String: Any]], maxTokens: Int?,
                          temperature: Double) async throws -> Reply {
        if builtIn {
            do {
                let message = try await BuiltInAgent.chat(messages: messages, tools: tools, maxTokens: maxTokens,
                                                          temperature: temperature, timeout: 180)
                return Self.reply(from: message)
            } catch let problem as BuiltInAgent.Problem {
                // A call the model wrote that can't be read: as Ollama's error, so it's asked again sampling a little.
                if case .failed(let why) = problem { throw OllamaError.bad(why) }
                // The engine isn't answering (an old copy of Murmur's helpers): Ollama, if it's there.
                guard OllamaProbe.isInstalled else { throw problem }
            }
        }
        return try await ollamaChat(messages: messages, tools: tools, maxTokens: maxTokens, temperature: temperature)
    }

    /// Ollama's reply message, read into a `Reply` (the built-in engine answers in the same shape).
    static func reply(from message: [String: Any]) -> Reply {
        let content = message["content"] as? String ?? ""
        var calls: [ToolCall] = []
        for call in message["tool_calls"] as? [[String: Any]] ?? [] {
            guard let function = call["function"] as? [String: Any], let name = function["name"] as? String else {
                continue
            }
            var arguments: [String: JSONValue] = [:]
            if let raw = function["arguments"] as? [String: Any] {
                for (key, value) in raw { arguments[key] = JSONValue(value) }
            } else if let text = function["arguments"] as? String,
                      let raw = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] {
                for (key, value) in raw { arguments[key] = JSONValue(value) }
            }
            calls.append(ToolCall(name: name, arguments: arguments))
        }
        return Reply(content: content, toolCalls: calls)
    }

    private func ollamaChat(messages: [[String: Any]], tools: [[String: Any]], maxTokens: Int?,
                            temperature: Double) async throws -> Reply {
        var request = URLRequest(url: base.appendingPathComponent("api/chat"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 120   // a long task's later steps carry a lot of page text: give them time
        let body: [String: Any] = [
            "model": model,
            "messages": messages,
            "tools": tools,
            "stream": false,
            "think": false,                 // a router needs a decision, not a chain of thought
            "keep_alive": "30m",            // stay loaded between commands
            "options": Self.options(maxTokens.map { ["temperature": temperature, "num_predict": $0] }
                                    ?? ["temperature": temperature]),
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw OllamaError.notRunning
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 {
            let message = json["error"] as? String ?? "HTTP \(status)"
            if status == 404 || message.contains("not found") { throw OllamaError.modelMissing(model) }
            throw OllamaError.bad(message)
        }
        return Self.reply(from: json["message"] as? [String: Any] ?? [:])
    }

    /// One short completion constrained to a JSON schema (for quick decisions). Nil on any failure or timeout.
    public func decide(system: String, user: String, schema: [String: Any], timeout: TimeInterval) async
        -> [String: Any]? {
        // One field with a list of answers (every decision Murmur asks for): the built-in engine, when it serves.
        if builtIn, let properties = schema["properties"] as? [String: Any], properties.count == 1,
           let (field, spec) = properties.first, let options = (spec as? [String: Any])?["enum"] as? [String] {
            guard let choice = await BuiltInAgent.decide(system: system, user: user, field: field, options: options,
                                                         timeout: timeout) else { return nil }
            return [field: choice]
        }
        var request = URLRequest(url: base.appendingPathComponent("api/chat"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = timeout
        let body: [String: Any] = [
            "model": model,
            "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
            "format": schema,
            "stream": false,
            "think": false,
            "keep_alive": "30m",
            "options": Self.options(["temperature": 0, "num_predict": 24]),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        request.httpBody = data
        guard let (reply, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any],
              let message = json["message"] as? [String: Any],
              let content = message["content"] as? String,
              let object = (try? JSONSerialization.jsonObject(with: Data(content.utf8))) as? [String: Any]
        else { return nil }
        return object
    }

    /// Loads the model into memory ahead of the first command, so it answers fast.
    public func warmUp() async {
        if builtIn {
            BuiltInAgent.warm()
            return
        }
        var request = URLRequest(url: base.appendingPathComponent("api/generate"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 60
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["model": model, "keep_alive": "30m",
                                                                         "options": Self.options()])
        _ = try? await URLSession.shared.data(for: request)
    }

    /// Whether Ollama answers at all (for the menu's status line).
    public func isRunning() async -> Bool {
        var request = URLRequest(url: base.appendingPathComponent("api/tags"))
        request.timeoutInterval = 2
        return (try? await URLSession.shared.data(for: request)) != nil
    }
}

/// A JSON value from a tool call's arguments.
public enum JSONValue: Sendable, CustomStringConvertible {
    case string(String)
    case number(Double)
    case bool(Bool)
    case other(String)

    init(_ value: Any) {
        if let s = value as? String {
            self = .string(s)
        } else if let n = value as? NSNumber {
            // JSONSerialization gives NSNumber for both; only a real JSON true/false is a CFBoolean.
            self = CFGetTypeID(n) == CFBooleanGetTypeID() ? .bool(n.boolValue) : .number(n.doubleValue)
        } else if JSONSerialization.isValidJSONObject(value),
                  let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
            // An object or a list (use_app's arguments): as JSON, so it can be read back.
            self = .other(String(decoding: data, as: UTF8.self))
        } else {
            self = .other(String(describing: value))
        }
    }

    public var description: String {
        switch self {
        case .string(let s): return s
        case .number(let n): return n == n.rounded() ? String(Int(n)) : String(n)
        case .bool(let b): return b ? "true" : "false"
        case .other(let s): return s
        }
    }

    public var number: Double? {
        switch self {
        case .number(let n): return n
        case .string(let s): return Double(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }
}
