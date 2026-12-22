import Foundation
import Testing
@testable import AgentKit

/// The model lists Settings offers, read from each provider's own GET /models.
struct ModelCatalogTests {
    @Test func sarvamListsChatModelsThatTakeToolsAndAnyKeyCanUse() {
        let json = #"{"models":[{"id":"glm5.3-flash","display_name":"GLM 5.3 Flash","type":"chat","supports_tools":true,"access":"standard"},{"id":"clef","type":"decision","supports_tools":false,"access":"standard"},{"id":"embeddinggemma-2","type":"embedding","supports_tools":false},{"id":"kimi-k3.1-pro","display_name":"Kimi","type":"chat","supports_tools":true,"access":"provisioned"},{"id":"sarvam-105b","display_name":"Sarvam 105B","type":"chat","supports_tools":true,"access":"standard"}]}"#
        let list = ModelCatalog.parseSarvam(Data(json.utf8))
        #expect(list.map(\.id) == ["glm5.3-flash", "sarvam-105b"])
        #expect(list.first?.name == "GLM 5.3 Flash")
    }

    @Test func anthropicKeepsItsOrderAndNames() {
        let json = #"{"data":[{"id":"claude-opus-5-5","display_name":"Claude Opus 5.5","created_at":"2026-11-01T00:00:00Z"},{"id":"claude-haiku-5-5","display_name":"Claude Haiku 5.5"}],"has_more":false}"#
        #expect(ModelCatalog.parseAnthropic(Data(json.utf8)).map(\.name) == ["Claude Opus 5.5", "Claude Haiku 5.5"])
    }

    @Test func openAIListsChatModelsNewestFirst() {
        let json = #"{"data":[{"id":"gpt-4o","created":1},{"id":"gpt-6-luna","created":30},{"id":"o5-mini","created":20},{"id":"gpt-6-luna-realtime","created":31},{"id":"text-embedding-3-large","created":5},{"id":"whisper-1","created":2},{"id":"gpt-image-2","created":40},{"id":"omni-moderation-latest","created":9},{"id":"chatgpt-5o-latest","created":25}]}"#
        #expect(ModelCatalog.parseOpenAI(Data(json.utf8)).map(\.id) == ["gpt-6-luna", "chatgpt-5o-latest", "o5-mini", "gpt-4o"])
    }

    @Test func murmurCloudListsWhatItServes() {
        let json = #"{"default":"glm5.3-flash","models":[{"id":"glm5.3-flash","name":"GLM 5.3 Flash","note":"Careful"},{"id":"gemma4","name":"Gemma 4 31B","note":"Fast"}]}"#
        let list = ModelCatalog.parseCloud(Data(json.utf8))
        #expect(list.map(\.id) == ["glm5.3-flash", "gemma4"])
        #expect(list.first?.note == "Careful")
        #expect(ModelCatalog.cloudDefault == "glm5.3-flash")
    }

    @Test func aChoiceTheListDoesntHaveIsKept() {
        #expect(ModelCatalog.choices(.anthropic, current: "claude-made-up").first?.id == "claude-made-up")
        #expect(!ModelCatalog.choices(.cloud, current: "gemma4").map(\.id).contains("claude-made-up"))
    }
}
