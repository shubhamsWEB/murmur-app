import Foundation

/// Murmur Agent's conversation as text and back, for running it in Murmur's own engine instead of Ollama: the same
/// prompt Ollama's `qwen3.5` renderer writes from a chat request (messages, tools, `think: false`), and the same reading
/// of the model's answer as Ollama's `qwen3.5` parser (text, and tool calls in Qwen 3.5's XML form with their arguments
/// typed by the tool's schema). Murmur Agent was measured through Ollama, so matching it is what keeps it as accurate.
/// Tests/LlamaRuntimeTests/Reference/AgentChat holds what Ollama's own Go code makes of real Murmur requests.
///
/// Requests and replies are Ollama's JSON shapes:
///   message  {"role": "system"|"user"|"assistant"|"tool", "content": …, "tool_calls": [{"function": {"name", "arguments"}}]}
///   tool     {"type": "function", "function": {"name", "description", "parameters": {"type", "required", "properties"}}}
/// Object keys Ollama would keep in the order they arrived in come out sorted here (Murmur's requests come from Swift
/// dictionaries, which have no order), so the same request always makes the same prompt and its start can be reused.
public enum AgentChat {
    static let imStart = "<|im_start|>"
    static let imEnd = "<|im_end|>"
    static let toolOpen = "<tool_call>"
    static let toolClose = "</tool_call>"

    static let toolPostamble = """

        </tools>

        If you choose to call a function ONLY reply in the following format with NO suffix:

        <tool_call>
        <function=example_function_name>
        <parameter=example_parameter_1>
        value_1
        </parameter>
        <parameter=example_parameter_2>
        This is the value for the second parameter
        that can span
        multiple lines
        </parameter>
        </function>
        </tool_call>

        <IMPORTANT>
        Reminder:
        - Function calls MUST follow the specified format: an inner <function=...></function> block must be nested within <tool_call></tool_call> XML tags
        - Required parameters MUST be specified
        - You may provide optional reasoning for your function call in natural language BEFORE the function call, but NOT after
        - If there is no function call available, answer the question like normal with your current knowledge and do not tell the user about function calls
        </IMPORTANT>
        """

    /// The prompt in pieces that join into the whole, each starting at a turn (`<|im_start|>`), and the points in it
    /// worth saving the model's state at (UTF-8 byte offsets into the whole text).
    public struct Prompt: Equatable {
        public let pieces: [String]
        public let marks: [Mark]
        public var text: String { pieces.joined() }
    }

    /// Where a prompt's start stays the same from one request to another.
    public enum Mark: Equatable {
        /// After the tools (the same for every request with the same tool sets).
        case tools(Int)
        /// After the part of the instructions the caller said stays the same (before the time and the front app).
        case stable(Int)
        /// After the history (before the answer starts): the next step of the same command starts with this.
        case history(Int)

        public var offset: Int {
            switch self {
            case .tools(let at), .stable(let at), .history(let at): return at
            }
        }
    }

    /// Ollama's `qwen3.5` renderer (`model/renderers/qwen35.go`), with thinking as asked (Murmur always asks for none).
    /// `stableSystem`: how many characters at the start of the system message are the same from one request to the
    /// next (Murmur's rules, before the context it adds), for `Mark.stable`.
    public static func render(messages: [[String: Any]], tools: [[String: Any]], think: Bool = false,
                              stableSystem: Int? = nil) -> Prompt {
        var pieces: [String] = []
        var marks: [Mark] = []
        let first = messages.first
        let systemFirst = (first?["role"] as? String) == "system"
        if !tools.isEmpty {
            var head = imStart + "system\n# Tools\n\nYou have access to the following functions:\n\n<tools>"
            for tool in tools {
                head += "\n" + spaced(goJSON(toolObject(tool), escapeHTML: true))
            }
            head += toolPostamble
            marks.append(.tools(head.utf8.count))
            if systemFirst {
                let system = trimmed(first?["content"])
                if !system.isEmpty {
                    head += "\n\n"
                    marks += stableMark(system, stableSystem, from: head.utf8.count, raw: first?["content"])
                    head += system
                }
            }
            pieces.append(head + imEnd + "\n")
        } else if systemFirst {
            let start = imStart + "system\n"
            let system = trimmed(first?["content"])
            marks += stableMark(system, stableSystem, from: start.utf8.count, raw: first?["content"])
            pieces.append(start + system + imEnd + "\n")
        }

        // The last request from the user that isn't only tool results (Ollama's lastQueryIndex); with thinking off it
        // only matters for history's think blocks, which aren't written then.
        var lastQuery = messages.count - 1
        for index in stride(from: messages.count - 1, through: 0, by: -1)
        where (messages[index]["role"] as? String) == "user" {
            let content = trimmed(messages[index]["content"])
            if !(content.hasPrefix("<tool_response>") && content.hasSuffix("</tool_response>")) {
                lastQuery = index
                break
            }
        }

        var current = ""
        for (index, message) in messages.enumerated() {
            let role = message["role"] as? String ?? ""
            var content = trimmed(message["content"])
            let last = index == messages.count - 1
            let prefill = last && role == "assistant"
            if role == "user" || (role == "system" && index != 0) {
                current += imStart + role + "\n" + content + imEnd + "\n"
            } else if role == "assistant" {
                let thinkBlock = think && index > lastQuery
                var reasoning = ""
                if thinkBlock {
                    (reasoning, content) = splitReasoning(content, thinking: message["thinking"] as? String ?? "")
                }
                current += thinkBlock
                    ? imStart + role + "\n<think>\n" + reasoning + "\n</think>\n\n" + content
                    : imStart + role + "\n" + content
                let calls = message["tool_calls"] as? [[String: Any]] ?? []
                for (number, call) in calls.enumerated() {
                    let function = call["function"] as? [String: Any] ?? call
                    if number == 0 {
                        if !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { current += "\n\n" }
                    } else {
                        current += "\n"
                    }
                    current += "<tool_call>\n<function=" + (function["name"] as? String ?? "") + ">\n"
                    for (name, value) in arguments(function["arguments"]) {
                        current += "<parameter=" + name + ">\n" + argumentText(value) + "\n</parameter>\n"
                    }
                    current += "</function>\n</tool_call>"
                }
                if !prefill { current += imEnd + "\n" }
            } else if role == "tool" {
                let previous = index > 0 ? messages[index - 1]["role"] as? String : nil
                if index == 0 || previous != "tool" { current += imStart + "user" }
                current += "\n<tool_response>\n" + content + "\n</tool_response>"
                let next = last ? nil : messages[index + 1]["role"] as? String
                if last || next != "tool" { current += imEnd + "\n" }
            }
            // One piece per finished turn (a run of tool results is one turn).
            if current.hasSuffix(imEnd + "\n") || prefill {
                pieces.append(current)
                current = ""
            }
            if last && !prefill {
                if !current.isEmpty { pieces.append(current); current = "" }
                marks.append(.history(pieces.reduce(0) { $0 + $1.utf8.count }))
                pieces.append(imStart + "assistant\n" + (think ? "<think>\n" : "<think>\n\n</think>\n\n"))
            }
        }
        if !current.isEmpty { pieces.append(current) }
        return Prompt(pieces: pieces, marks: marks)
    }

    /// The end of the system message's unchanging start, as an offset into the prompt (`from` is where the trimmed
    /// system message starts). Leading whitespace the trim removed is allowed for.
    static func stableMark(_ system: String, _ stable: Int?, from start: Int, raw: Any?) -> [Mark] {
        guard let stable, stable > 0, let raw = raw as? String else { return [] }
        let lead = raw.prefix { $0.isWhitespace || $0.isNewline }.count
        let kept = min(max(0, stable - lead), system.count)
        guard kept > 0 else { return [] }
        return [.stable(start + system.prefix(kept).utf8.count)]
    }

    // MARK: Reading the answer

    public struct Reply {
        public var content: String
        public var calls: [(name: String, arguments: [(String, Any)])]

        /// Ollama's reply message: {"role": "assistant", "content": …, "tool_calls": [{"function": {"name", "arguments"}}]}.
        public var message: [String: Any] {
            var out: [String: Any] = ["role": "assistant", "content": content]
            if !calls.isEmpty {
                out["tool_calls"] = calls.enumerated().map { index, call in
                    ["function": ["index": index, "name": call.name,
                                  "arguments": Dictionary(call.arguments, uniquingKeysWith: { _, new in new })]]
                }
            }
            return out
        }
    }

    public struct ParseError: Error, CustomStringConvertible {
        public let description: String
    }

    /// Ollama's `qwen3.5` parser with thinking off (`model/parsers/qwen35.go` and `qwen3coder.go`): the text around tool
    /// calls is the content; each `<tool_call>` holds one `<function=…>` with `<parameter=…>` values, typed by the tool's
    /// schema. A call that can't be read is an error, as in Ollama (Murmur then asks again, sampling a little).
    public static func parse(_ output: String, tools: [[String: Any]]) throws -> Reply {
        var content = ""
        var calls: [(name: String, arguments: [(String, Any)])] = []
        var rest = Substring(output)
        while let open = rest.range(of: toolOpen) {
            content += String(rest[..<open.lowerBound]).trimmingTrailingWhitespace()
            let after = rest[open.upperBound...]
            guard let close = after.range(of: toolClose) else {
                // Never closed: Ollama gives it back as text.
                content += toolOpen + after
                rest = ""
                break
            }
            calls.append(try call(String(after[..<close.lowerBound]), tools: tools))
            rest = after[close.upperBound...].drop(while: { $0.isWhitespace })
        }
        content += rest
        return Reply(content: content, calls: calls)
    }

    /// One call's body: `<function=name>` then `<parameter=key>\nvalue\n</parameter>`s, then `</function>`.
    static func call(_ raw: String, tools: [[String: Any]]) throws -> (name: String, arguments: [(String, Any)]) {
        guard let start = raw.range(of: "<function="),
              let nameEnd = raw[start.upperBound...].firstIndex(of: ">") else {
            throw ParseError(description: "tool call: expected element type <function>")
        }
        let name = String(raw[start.upperBound..<nameEnd])
        guard !name.isEmpty else { throw ParseError(description: "tool call: a function without a name") }
        let types = parameterTypes(of: name, in: tools)
        var arguments: [(String, Any)] = []
        var body = raw[raw.index(after: nameEnd)...]
        var closed = false
        while true {
            let parameter = body.range(of: "<parameter=")
            let functionEnd = body.range(of: "</function>")
            if let functionEnd, parameter == nil || functionEnd.lowerBound < parameter!.lowerBound {
                closed = true
                break
            }
            guard let parameter else { break }
            guard let keyEnd = body[parameter.upperBound...].firstIndex(of: ">") else {
                throw ParseError(description: "tool call: a parameter's name isn't closed")
            }
            let key = String(body[parameter.upperBound..<keyEnd])
            let valueStart = body.index(after: keyEnd)
            guard let valueEnd = body[valueStart...].range(of: "</parameter>") else {
                throw ParseError(description: "tool call: parameter \(key) isn't closed (unexpected EOF)")
            }
            var value = String(body[valueStart..<valueEnd.lowerBound])
            if value.hasPrefix("\n") { value.removeFirst() }
            if value.hasSuffix("\n") { value.removeLast() }
            arguments.append((key, typed(value, types[key] ?? [])))
            body = body[valueEnd.upperBound...]
        }
        guard closed else { throw ParseError(description: "tool call: <function> isn't closed (unexpected EOF)") }
        return (name, arguments)
    }

    /// The declared types of each of a tool's parameters (an `anyOf`'s, all of them).
    static func parameterTypes(of tool: String, in tools: [[String: Any]]) -> [String: [String]] {
        guard let function = tools.lazy.compactMap({ $0["function"] as? [String: Any] })
                .first(where: { $0["name"] as? String == tool }),
              let properties = (function["parameters"] as? [String: Any])?["properties"] as? [String: Any] else {
            return [:]
        }
        var out: [String: [String]] = [:]
        for (key, value) in properties {
            guard let property = value as? [String: Any] else { continue }
            if let anyOf = property["anyOf"] as? [[String: Any]], !anyOf.isEmpty {
                out[key] = anyOf.flatMap(typeList)
            } else {
                out[key] = typeList(property)
            }
        }
        return out
    }

    static func typeList(_ property: [String: Any]) -> [String] {
        if let one = property["type"] as? String { return [one] }
        return property["type"] as? [String] ?? []
    }

    /// Ollama's `parseTypedToolValue`: null first, then boolean, integer, number, array, object, else the text.
    static func typed(_ raw: String, _ types: [String]) -> Any {
        if raw.lowercased() == "null" { return NSNull() }
        if types.isEmpty { return raw }
        let set = Set(types)
        if set.contains("boolean") {
            switch raw.lowercased() {
            case "true": return true
            case "false": return false
            default: if types.count == 1 { return false }
            }
        }
        if set.contains("integer") {
            if let value = Int64(raw) { return value }
            if types.count == 1 { return raw }
        }
        if set.contains("number") {
            if let value = goFloat(raw) {
                if value == value.rounded(.towardZero), abs(value) < 9.2e18 { return Int64(value) }
                return value
            }
            if types.count == 1 { return raw }
        }
        if set.contains("array") {
            if let value = try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: [.fragmentsAllowed]),
               value is [Any] { return value }
            if types.count == 1 { return raw }
        }
        if set.contains("object") {
            if let value = try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: [.fragmentsAllowed]),
               value is [String: Any] { return value }
            if types.count == 1 { return raw }
        }
        return raw
    }

    /// strconv.ParseFloat's grammar for the numbers a model writes ("inf" and "nan" are rare enough to leave out).
    static func goFloat(_ raw: String) -> Double? {
        guard !raw.isEmpty, raw.range(of: #"^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$"#, options: .regularExpression) != nil
        else { return nil }
        return Double(raw)
    }

    // MARK: Pieces of the prompt

    static func trimmed(_ value: Any?) -> String {
        (value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The reasoning before `</think>` and the text after it (Ollama's splitQwen35ReasoningContent).
    static func splitReasoning(_ content: String, thinking: String) -> (String, String) {
        if !thinking.isEmpty { return (thinking.trimmingCharacters(in: .whitespacesAndNewlines), content) }
        guard let close = content.range(of: "</think>") else { return ("", content) }
        let before = content[..<close.lowerBound]
        let reasoning = before.range(of: "<think>", options: .backwards).map { before[$0.upperBound...] } ?? before
        let after = String(content[close.upperBound...].drop(while: { $0 == "\n" }))
        return (reasoning.trimmingCharacters(in: .whitespacesAndNewlines), after)
    }

    /// A call's arguments, sorted by name (Ollama keeps the order they came in; Murmur's have none).
    static func arguments(_ value: Any?) -> [(String, Any)] {
        if let object = value as? [String: Any] { return object.sorted { $0.key < $1.key }.map { ($0.key, $0.value) } }
        if let text = value as? String,
           let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] {
            return arguments(object)
        }
        return []
    }

    /// Ollama's formatToolCallArgument: text as it is, lists and objects as JSON, anything else as Go's `%v` prints
    /// it (a number arrives as a float64: 5 → "5", 0.5 → "0.5", 2000000 → "2e+06").
    static func argumentText(_ value: Any) -> String {
        if value is NSNull { return "null" }
        if let text = value as? String { return text }
        if value is [Any] || value is [String: Any] { return goJSON(value, escapeHTML: true) }
        if let flag = boolValue(value) { return flag ? "true" : "false" }
        if let number = doubleValue(value) { return goFormat(number, json: false) }
        return "\(value)"
    }

    // MARK: JSON as Go writes it

    /// A tool as Ollama's api.Tool marshals: type, function {name, description, parameters {type, $defs, items,
    /// required, properties}}, each property {anyOf, type, items, description, enum, properties, required}, then any
    /// other schema keys, sorted.
    static func toolObject(_ tool: [String: Any]) -> OrderedJSON {
        var out: [(String, Any)] = [("type", tool["type"] as? String ?? "function")]
        if let items = tool["items"] { out.append(("items", items)) }
        let function = tool["function"] as? [String: Any] ?? [:]
        var functionOut: [(String, Any)] = [("name", function["name"] as? String ?? "")]
        if let description = function["description"] as? String, !description.isEmpty {
            functionOut.append(("description", description))
        }
        functionOut.append(("parameters", parametersObject(function["parameters"] as? [String: Any] ?? [:])))
        out.append(("function", OrderedJSON(functionOut)))
        return OrderedJSON(out)
    }

    static func parametersObject(_ parameters: [String: Any]) -> OrderedJSON {
        let known = ["type", "$defs", "items", "required", "properties"]
        var out: [(String, Any)] = [("type", parameters["type"] as? String ?? "")]
        if let defs = parameters["$defs"] { out.append(("$defs", defs)) }
        if let items = parameters["items"] { out.append(("items", items)) }
        if let required = parameters["required"] as? [Any], !required.isEmpty { out.append(("required", required)) }
        if let properties = parameters["properties"] as? [String: Any] {
            out.append(("properties", propertiesObject(properties)))
        } else {
            out.append(("properties", NSNull()))
        }
        return OrderedJSON(out + extras(parameters, known: known))
    }

    static func propertiesObject(_ properties: [String: Any]) -> OrderedJSON {
        OrderedJSON(properties.sorted { $0.key < $1.key }.map { key, value in
            (key, (value as? [String: Any]).map(propertyObject) ?? value)
        })
    }

    static func propertyObject(_ property: [String: Any]) -> OrderedJSON {
        let known = ["anyOf", "type", "items", "description", "enum", "properties", "required"]
        var out: [(String, Any)] = []
        if let anyOf = property["anyOf"] as? [[String: Any]], !anyOf.isEmpty { out.append(("anyOf", anyOf.map(propertyObject))) }
        if let one = property["type"] as? String, !one.isEmpty {
            out.append(("type", one))
        } else if let many = property["type"] as? [String], !many.isEmpty {
            out.append(("type", many.count == 1 ? many[0] as Any : many as Any))
        }
        if let items = property["items"] { out.append(("items", items)) }
        if let description = property["description"] as? String, !description.isEmpty {
            out.append(("description", description))
        }
        if let values = property["enum"] as? [Any], !values.isEmpty { out.append(("enum", values)) }
        if let properties = property["properties"] as? [String: Any] { out.append(("properties", propertiesObject(properties))) }
        if let required = property["required"] as? [Any], !required.isEmpty { out.append(("required", required)) }
        return OrderedJSON(out + extras(property, known: known))
    }

    /// Schema keys Ollama doesn't model, kept after the ones it does, sorted (its marshalWithExtra).
    static func extras(_ object: [String: Any], known: [String]) -> [(String, Any)] {
        let lowered = Set(known.map { $0.lowercased() })
        return object.filter { !lowered.contains($0.key.lowercased()) }.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    /// An object whose keys keep the order given.
    struct OrderedJSON {
        let pairs: [(String, Any)]
        init(_ pairs: [(String, Any)]) { self.pairs = pairs }
    }

    /// Compact JSON as Go's encoding/json writes it: objects of plain dictionaries sorted by key, `<`, `>` and `&`
    /// written as <, > and & (json.Marshal's HTML escaping), U+2028 and U+2029 always escaped, and
    /// everything else unescaped (non-ASCII text stays as it is).
    static func goJSON(_ value: Any, escapeHTML: Bool) -> String {
        var out = ""
        writeJSON(value, into: &out, escapeHTML: escapeHTML)
        return out
    }

    private static func writeJSON(_ value: Any, into out: inout String, escapeHTML: Bool) {
        switch value {
        case let ordered as OrderedJSON:
            out += "{"
            for (index, pair) in ordered.pairs.enumerated() {
                if index > 0 { out += "," }
                writeString(pair.0, into: &out, escapeHTML: escapeHTML)
                out += ":"
                writeJSON(pair.1, into: &out, escapeHTML: escapeHTML)
            }
            out += "}"
        case let object as [String: Any]:
            writeJSON(OrderedJSON(object.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }), into: &out,
                      escapeHTML: escapeHTML)
        case let list as [Any]:
            out += "["
            for (index, item) in list.enumerated() {
                if index > 0 { out += "," }
                writeJSON(item, into: &out, escapeHTML: escapeHTML)
            }
            out += "]"
        case let text as String:
            writeString(text, into: &out, escapeHTML: escapeHTML)
        case is NSNull:
            out += "null"
        default:
            out += goScalar(value)
        }
    }

    private static func writeString(_ text: String, into out: inout String, escapeHTML: Bool) {
        out += "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "<" where escapeHTML: out += "\\u003c"
            case ">" where escapeHTML: out += "\\u003e"
            case "&" where escapeHTML: out += "\\u0026"
            case "\u{2028}": out += "\\u2028"
            case "\u{2029}": out += "\\u2029"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
    }

    /// A number or boolean in JSON, as encoding/json writes a float64.
    static func goScalar(_ value: Any) -> String {
        if let flag = boolValue(value) { return flag ? "true" : "false" }
        if let number = doubleValue(value) { return goFormat(number, json: true) }
        return "\(value)"
    }

    /// A real true/false (JSON's, or Swift's Bool), never a number: NSNumber bridges 1 to Bool too.
    static func boolValue(_ value: Any) -> Bool? {
        if let number = value as? NSNumber, type(of: value) != Bool.self {
            #if canImport(Darwin)
            guard CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            #else
            guard String(cString: number.objCType) == "c" else { return nil }
            #endif
            return number.boolValue
        }
        return value as? Bool
    }

    static func doubleValue(_ value: Any) -> Double? {
        switch value {
        case let int as Int: return Double(int)
        case let int as Int64: return Double(int)
        case let double as Double: return double
        case let number as NSNumber: return number.doubleValue
        default: return nil
        }
    }

    /// strconv's shortest digits, as Go prints a float64: with an exponent below 1e-4 or from 1e6 on for `%v` (which
    /// is %g), below 1e-6 or from 1e21 on for JSON.
    static func goFormat(_ value: Double, json: Bool) -> String {
        if value.isNaN || value.isInfinite { return json ? "null" : (value.isNaN ? "NaN" : (value > 0 ? "+Inf" : "-Inf")) }
        if value == 0 { return value.sign == .minus && !json ? "-0" : "0" }
        let (digits, exponent) = shortestDigits(abs(value))   // value = 0.d1d2… × 10^exponent
        let sign = value < 0 ? "-" : ""
        let x = exponent - 1                                    // as d1.d2… × 10^x
        let useExponent = json ? (abs(value) < 1e-6 || abs(value) >= 1e21) : (x < -4 || x >= 6)
        if useExponent {
            var mantissa = String(digits.first!)
            if digits.count > 1 { mantissa += "." + digits.dropFirst() }
            // %g writes at least two exponent digits (1e+06); encoding/json cleans e-07 to e-7.
            let e = abs(x) < 10 && !json ? "0\(abs(x))" : "\(abs(x))"
            return sign + mantissa + "e" + (x < 0 ? "-" : "+") + e
        }
        if exponent <= 0 { return sign + "0." + String(repeating: "0", count: -exponent) + digits }
        if exponent >= digits.count { return sign + digits + String(repeating: "0", count: exponent - digits.count) }
        let cut = digits.index(digits.startIndex, offsetBy: exponent)
        return sign + digits[..<cut] + "." + digits[cut...]
    }

    /// The shortest digits Swift prints for `value` (> 0), and where the point goes: 0.5 → ("5", 0), 1250 → ("125", 4).
    static func shortestDigits(_ value: Double) -> (String, Int) {
        let text = "\(value)"                                    // "0.5", "1250.0", "1.25e-07", "2e+21"
        var mantissa = text
        var exponent = 0
        if let e = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            mantissa = String(text[..<e])
            exponent = Int(text[text.index(after: e)...]) ?? 0
        }
        let parts = mantissa.split(separator: ".", omittingEmptySubsequences: false)
        let whole = String(parts[0]), fraction = parts.count > 1 ? String(parts[1]) : ""
        var digits = whole + fraction
        var point = whole.count + exponent
        while digits.hasPrefix("0"), digits.count > 1 { digits.removeFirst(); point -= 1 }
        while digits.hasSuffix("0"), digits.count > 1 { digits.removeLast() }
        return (digits, point)
    }

    /// Ollama's AddJSONSpaces: Python's separators (", " and ": ") outside strings.
    static func spaced(_ json: String) -> String {
        var out = ""
        out.reserveCapacity(json.utf8.count + json.utf8.count / 8)
        var inString = false, escaped = false
        for character in json {
            if inString {
                out.append(character)
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { inString = false }
                continue
            }
            switch character {
            case "\"": inString = true; out.append(character)
            case ",": out += ", "
            case ":": out += ": "
            default: out.append(character)
            }
        }
        return out
    }
}

extension String {
    func trimmingTrailingWhitespace() -> String {
        var end = endIndex
        while end > startIndex, self[index(before: end)].isWhitespace { end = index(before: end) }
        return String(self[..<end])
    }
}
