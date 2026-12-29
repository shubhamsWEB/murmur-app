import XCTest
@testable import AgentKit

/// Each Claude model gets only settings it takes: one it refuses fails the whole request.
final class ClaudeModelTests: XCTestCase {
    func testThinkingSetting() {
        let expected: [(String, String?)] = [
            ("claude-haiku-5-5", "disabled"), ("claude-sonnet-5", "disabled"), ("claude-sonnet-5-20260601", "disabled"),
            ("claude-opus-4-8", "disabled"), ("claude-sonnet-5-5", "between_tools"), ("claude-sonnet-5-6", nil),
            ("claude-sonnet-5-6-20261215", nil), ("claude-opus-5-6", nil), ("claude-something-9", nil),
        ]
        for (model, off) in expected {
            XCTAssertEqual(ClaudeModel.noThinking(model), off, model)
            let body = ClaudeModel.base(model: model, system: "sys", maxTokens: 64)
            XCTAssertEqual((body["thinking"] as? [String: String])?["type"], off, model)
            XCTAssertEqual(body["max_tokens"] as? Int, off == nil ? 64 + 4096 : 64, "\(model): room to think")
            XCTAssertEqual(ClaudeModel.takesForcedTool(model), off == "disabled", model)
        }
    }

    /// A model newer than the list that refuses a setting: asked again without it. Any other refusal stands.
    func testARefusedSettingIsLeftOut() {
        let body: [String: Any] = ["thinking": ["type": "disabled"], "max_tokens": 64, "output_config": ["effort": "low"],
                                   "tool_choice": ["type": "tool", "name": "answer"]]
        let calm = ClaudeModel.without(#""thinking.type.disabled" is not supported for this model."#, in: body)
        XCTAssertNil(calm?["thinking"])
        XCTAssertEqual(calm?["max_tokens"] as? Int, 64 + 4096)
        let free = ClaudeModel.without(#"tool_choice: type "tool" and "any" are not supported for this model."#, in: body)
        XCTAssertEqual(free?["tool_choice"] as? [String: String], ["type": "auto"])
        XCTAssertNil(ClaudeModel.without("tool_choice is wrong", in: free ?? [:]), "never the same request twice")
        XCTAssertNil(ClaudeModel.without("output_config.effort is not supported", in: body)?["output_config"])
        XCTAssertNil(ClaudeModel.without("Your credit balance is too low", in: body))
    }

    func testQuickChoicesHaveAModelThatCanMakeThem() {
        XCTAssertTrue(ClaudeModel.takesForcedTool(AnthropicRouter.defaultModel))
    }

    /// A big task's stronger model is used for that task, and the chosen one again after it.
    func testTaskModel() {
        defer { AnthropicRouter.taskModel = nil }
        AnthropicRouter.taskModel = "claude-sonnet-5-5"
        XCTAssertEqual(AnthropicRouter().base(system: "", maxTokens: 10)["model"] as? String, "claude-sonnet-5-5")
        AnthropicRouter.taskModel = nil
        XCTAssertEqual(AnthropicRouter().base(system: "", maxTokens: 10)["model"] as? String, AnthropicRouter.model)
    }
}
