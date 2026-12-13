import Foundation
import Testing
@testable import LlamaRuntime

/// Murmur Agent in Murmur's engine has to see exactly the prompt Ollama writes, and read its answers exactly as Ollama
/// does: that is how the model was measured. Reference/AgentChat holds cases made from Murmur's real rules and tools
/// and what Ollama's own qwen3.5 renderer and parser made of them (Go, ollama/ollama model/renderers and parsers).
@Suite struct AgentChatTests {
    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Reference/AgentChat")

    static func json(_ name: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent(name)))
    }

    @Test func promptsMatchOllama() throws {
        let cases = try Self.json("render_cases.json") as! [[String: Any]]
        let golden = try Self.json("render_golden.json") as! [String: String]
        #expect(cases.count == golden.count)
        for item in cases {
            let id = item["id"] as! String
            let prompt = AgentChat.render(messages: item["messages"] as! [[String: Any]],
                                          tools: item["tools"] as! [[String: Any]])
            let expected = golden[id]!
            #expect(prompt.text == expected, "\(id): \(firstDifference(prompt.text, expected))")
            // Every piece but the first starts a turn.
            for piece in prompt.pieces.dropFirst() { #expect(piece.hasPrefix("<|im_start|>"), "\(id)") }
        }
    }

    @Test func repliesReadAsOllamaReadsThem() throws {
        let cases = try Self.json("parse_cases.json") as! [String: Any]
        let tools = cases["tools"] as! [[String: Any]]
        let outputs = cases["outputs"] as! [String]
        let golden = try Self.json("parse_golden.json") as! [[String: Any]]
        for (index, output) in outputs.enumerated() {
            let expected = golden[index]
            if expected["error"] != nil {
                #expect(throws: AgentChat.ParseError.self, "case \(index)") { try AgentChat.parse(output, tools: tools) }
                continue
            }
            let reply = try AgentChat.parse(output, tools: tools)
            #expect(reply.content == expected["content"] as! String, "case \(index)")
            let calls = expected["calls"] as? [[String: Any]] ?? []
            #expect(reply.calls.count == calls.count, "case \(index)")
            for (got, want) in zip(reply.calls, calls) {
                let function = want["function"] as! [String: Any]
                #expect(got.name == function["name"] as! String, "case \(index)")
                let wanted = function["arguments"] as! [String: Any]
                #expect(got.arguments.map(\.0).sorted() == wanted.keys.sorted(), "case \(index)")
                for (key, value) in got.arguments {
                    #expect(same(value, wanted[key]!), "case \(index) \(key): \(value) vs \(wanted[key]!)")
                }
            }
        }
    }

    @Test func goNumbers() {
        #expect(AgentChat.argumentText(5.0) == "5")
        #expect(AgentChat.argumentText(30) == "30")
        #expect(AgentChat.argumentText(0.25) == "0.25")
        #expect(AgentChat.argumentText(2_000_000.0) == "2e+06")
        #expect(AgentChat.argumentText(123_456.0) == "123456")
        #expect(AgentChat.argumentText(0.00001) == "1e-05")
        #expect(AgentChat.argumentText(-1.5) == "-1.5")
        #expect(AgentChat.argumentText(true) == "true")
        #expect(AgentChat.goScalar(1e21) == "1e+21")
        #expect(AgentChat.goScalar(0.0000001) == "1e-7")
        #expect(AgentChat.goScalar(1_000_000.0) == "1000000")
    }

    @Test func piecesSplitAtTurns() {
        let prompt = AgentChat.render(messages: [["role": "system", "content": "S"], ["role": "user", "content": "q"],
                                                 ["role": "assistant", "content": "",
                                                  "tool_calls": [["function": ["name": "a", "arguments": [:]]]]],
                                                 ["role": "tool", "content": "r1"], ["role": "tool", "content": "r2"]],
                                      tools: [])
        #expect(prompt.pieces.count == 5)   // system, user, assistant, both results, where the answer starts
        #expect(prompt.pieces[3].contains("r1") && prompt.pieces[3].contains("r2"))
        #expect(prompt.pieces.last == "<|im_start|>assistant\n<think>\n\n</think>\n\n")
        // The history ends where the answer's turn starts.
        #expect(prompt.marks == [.history(prompt.text.utf8.count - prompt.pieces.last!.utf8.count)])
    }

    @Test func marksFallOnTheToolsAndTheRules() {
        let rules = "Rules that stay.", context = "Now: Thursday."
        let messages: [[String: Any]] = [["role": "system", "content": "  " + rules + "\n\n" + context],
                                         ["role": "user", "content": "q"]]
        let tools: [[String: Any]] = [["type": "function", "function": ["name": "a", "parameters": ["type": "object"]]]]
        let prompt = AgentChat.render(messages: messages, tools: tools, stableSystem: 2 + rules.count)
        let bytes = Array(prompt.text.utf8)
        guard prompt.marks.count == 3, case .tools(let toolsEnd) = prompt.marks[0],
              case .stable(let stableEnd) = prompt.marks[1] else {
            Issue.record("marks: \(prompt.marks)")
            return
        }
        #expect(String(decoding: bytes[..<toolsEnd], as: UTF8.self).hasSuffix("</IMPORTANT>"))
        #expect(String(decoding: bytes[..<stableEnd], as: UTF8.self).hasSuffix("\n\n" + rules))
    }

    @Test func choiceGrammarIsValidGBNF() {
        let grammar = LlamaAgent.choiceGrammar(field: "kind", options: ["command", "dictation \"quoted\""])
        #expect(grammar.contains(#"( "\"command\"" | "\"dictation \\\"quoted\\\"\"" )"#))
        #expect(grammar.hasPrefix(#"root ::= "{" ws "\"kind\"" ws ":" ws"#))
    }

    func same(_ a: Any, _ b: Any) -> Bool {
        if a is NSNull || b is NSNull { return a is NSNull && b is NSNull }
        if let x = a as? String, let y = b as? String { return x == y }
        if let x = AgentChat.boolValue(a), let y = AgentChat.boolValue(b) { return x == y }
        if AgentChat.boolValue(a) != nil || AgentChat.boolValue(b) != nil { return false }
        if let x = AgentChat.doubleValue(a), let y = AgentChat.doubleValue(b) { return x == y }
        return "\(a)" == "\(b)"
    }

    func firstDifference(_ a: String, _ b: String) -> String {
        let x = Array(a), y = Array(b)
        let index = zip(x, y).prefix { $0 == $1 }.count
        let start = max(0, index - 40)
        return "at \(index): …\(String(x[start..<min(x.count, index + 40)]))… vs …\(String(y[start..<min(y.count, index + 40)]))…"
    }
}
