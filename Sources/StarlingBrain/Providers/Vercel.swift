// Port of starling/providers/vercel.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// Vercel AI Gateway: one key (AI_GATEWAY_API_KEY), models from many labs.
//
// Spec `vercel:<provider/model>`, e.g. `vercel:google/gemini-3.1-flash-lite`. The gateway speaks OpenAI Chat
// Completions at https://ai-gateway.vercel.sh/v1, so frames travel as `image_url` parts. There is no default model
// yet: the spec must name one.
//
// Starling drives models with command lines (the brain grammar). When the brain passes tools, they are sent as OpenAI
// function tools, and a streamed tool call comes back as one command line (`click 120 340`), so it goes through the
// same parser and safety gate as text.

import Foundation

public enum STProvidersVercel {
    public static let baseUrl = "https://ai-gateway.vercel.sh/v1"
    public static let keyEnv = "AI_GATEWAY_API_KEY"
    /// Tool arguments that already hold a whole command line.
    static let lineArgs = ["line", "command"]

    static func _arg(_ value: PyValue) -> String {
        switch value {
        case .bool(let b): return b ? "true" : "false"
        case .float(let f) where f.isFinite && f.rounded(.towardZero) == f:
            return f == 0 ? "0" : STPy.cFormat("%.0f", f)
        case .float(let f): return STProvidersPyjson.floatRepr(f)
        case .int(let i): return String(i)
        case .bigInt(let s): return s
        default: return STCommands.quote(value.pyStr)
        }
    }

    /// The keys of the tool's declared `properties`, in order (`list(spec.parameters.get("properties") or {})`).
    static func declared(_ spec: ToolSpec?) -> [PyValue] {
        guard let spec, let props = spec.parameters["properties"] else { return [] }
        return (try? pyOr(STProvidersPyjson.from(props), .dict(PyValueDict())).iter()) ?? []
    }

    /// One command line for a function call: the verb, then its arguments in the order the tool declares them
    /// (numbers bare, text quoted).
    public static func toolCallLine(_ rawName: String, _ arguments: String, _ tools: [ToolSpec] = []) -> String {
        let name = STPy.strip(rawName)
        var args = PyValueDict()
        if !STPy.strip(arguments).isEmpty, case .dict(let d)? = try? STProvidersPyjson.loads(arguments) { args = d }
        for key in lineArgs {
            if case .str(let line)? = args[key], args.count == 1 { return STPy.strip(line) }
        }
        let spec = tools.first { STPy.eq($0.name, name) }
        var order = declared(spec)
        for k in args.keys where !order.contains(where: { $0.string.map { STPy.eq($0, k) } ?? false }) {
            order.append(.str(k))
        }
        var parts = [name]
        for k in order {
            guard let key = k.string, let v = args[key], v != .none else { continue }
            parts.append(_arg(v))
        }
        return parts.joined(separator: " ")
    }

    /// `slot += fn.get(field) or ""`, with Python's TypeError for a value that is no str.
    static func append(_ slot: inout String, _ value: PyValue) throws {
        switch value {
        case .str(let s): slot += s
        case let v where !v.truthy: break
        default: throw PyException("TypeError", "can only concatenate str (not \"\(value.typeName)\") to str")
        }
    }

    /// `create(model, config)`; throws the ValueError of a bad base URL.
    public static func create(_ model: String, _ config: Config) throws -> VercelProvider {
        let base = try config.baseUrl("vercel")
        return VercelProvider(model, apiKey: STProvidersBase.apiKey(config, "vercel"), baseUrl: base.isEmpty ? baseUrl : base)
    }
}

public final class VercelProvider: OpenAICompatibleProvider, @unchecked Sendable {
    override public class var defaultVendor: String { "vercel" }

    public init(_ model: String, apiKey: String?, baseUrl: String) {
        super.init(model, apiKey: apiKey, baseUrl: baseUrl)
    }

    override public func headers() throws -> [(String, String)] {
        if !hasKey { throw ProviderError("no Vercel AI Gateway key (set \(STProvidersVercel.keyEnv))") }
        return try super.headers()
    }

    public func request(_ messages: [Message], _ images: [Frame], _ tools: [ToolSpec], _ maxTokens: Int) -> PyValueDict {
        var p = payload(messages, images, maxTokens)
        if !tools.isEmpty {
            p["tools"] = .list(tools.map { t in
                let params: PyValue = t.parameters.isEmpty
                    ? ["type": "object", "properties": .dict(PyValueDict())] : STProvidersPyjson.from(.object(t.parameters))
                return ["type": "function", "function": ["name": .str(t.name), "description": .str(t.description),
                                                         "parameters": params]]
            })
            p["tool_choice"] = "auto"
        }
        return p
    }

    override public func stream(_ messages: [Message], images: [Frame], tools: [ToolSpec], maxTokens: Int)
        -> AsyncThrowingStream<StreamChunk, Error>
    {
        STProvidersBase.generator { yield in
            if self.baseUrl.isEmpty { throw ProviderError("no base URL for vercel") }
            self.timingCell.reset()
            var calls: [Int: (name: String, arguments: String)] = [:]  // index -> name, arguments
            let events = STProvidersHTTP.sseJson("\(self.baseUrl)/chat/completions", headers: try self.headers(),
                                                 payload: .dict(self.request(messages, images, tools, maxTokens)),
                                                 timing: self.timingCell, baseUrl: self.baseUrl)
            for try await ev in events {
                try STProvidersOpenAICompatible.chatEvent(.dict(ev), vendor: "vercel", timing: self.timingCell,
                                                          yield: yield)
                { delta in
                    for tc in try pyOr(try delta.get("tool_calls"), .list([])).iter() {
                        let index = try tc.get("index").map(STProvidersPyjson.int) ?? calls.count
                        var slot = calls[index] ?? (name: "", arguments: "")
                        let fn = pyOr(try tc.get("function"), .dict(PyValueDict()))
                        try STProvidersVercel.append(&slot.name, try fn.get("name") ?? .none)
                        try STProvidersVercel.append(&slot.arguments, try fn.get("arguments") ?? .none)
                        calls[index] = slot
                    }
                }
            }
            try Task.checkCancellation()
            for index in calls.keys.sorted() {
                let call = calls[index]!
                if !call.name.isEmpty {
                    self.timingCell.markToken()
                    yield("\n" + STProvidersVercel.toolCallLine(call.name, call.arguments, tools) + "\n")
                }
            }
            self.timingCell.markDone()
        }
    }
}
