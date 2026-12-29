import Foundation
import Testing
@testable import AgentKit

/// Which AI runs commands, in and out of Live (29 Dec: with Murmur Cloud used up and Claude and a Sarvam key set, Live
/// kept answering "allowance used up").
struct CommandChoiceTests {
    private func ready(_ choices: RouterChoice...) -> (RouterChoice) -> Bool { { choices.contains($0) } }

    @Test func liveFollowsTheAIForCommands() {
        #expect(CommandChoice.live(own: nil, commands: .anthropic, ready: ready(.anthropic, .sarvam, .cloud), cloudIsOut: false) == .anthropic)
        #expect(CommandChoice.live(own: nil, commands: .sarvam, ready: ready(.anthropic, .sarvam, .cloud), cloudIsOut: false) == .sarvam)
        #expect(CommandChoice.live(own: nil, commands: .cloud, ready: ready(.anthropic, .cloud), cloudIsOut: false) == .cloud)
    }

    @Test func aChoiceMadeForLiveWins() {
        #expect(CommandChoice.live(own: .openai, commands: .anthropic, ready: ready(.openai, .anthropic, .cloud), cloudIsOut: false) == .openai)
        #expect(CommandChoice.live(own: .cloud, commands: .anthropic, ready: ready(.anthropic, .cloud), cloudIsOut: false) == .cloud)
    }

    /// What was seen on 29 Dec: Live's own choice still said Murmur Cloud.
    @Test func murmurCloudUsedUpNeverStandsInTheWayOfYourOwnKeys() {
        for mine in [nil, .cloud] as [RouterChoice?] {
            #expect(CommandChoice.live(own: mine, commands: .anthropic, ready: ready(.anthropic, .sarvam, .cloud), cloudIsOut: true) == .anthropic)
            #expect(CommandChoice.live(own: mine, commands: .cloud, ready: ready(.sarvam, .cloud), cloudIsOut: true) == .sarvam)
        }
        #expect(CommandChoice.commands(chosen: .cloud, ready: ready(.openai, .cloud), cloudIsOut: true) == .openai)
        #expect(CommandChoice.commands(chosen: .cloud, ready: ready(.openai, .cloud), cloudIsOut: false) == .cloud)
        #expect(CommandChoice.commands(chosen: .local, ready: ready(.openai), cloudIsOut: true) == .local, "this Mac's model is a choice too")
    }

    @Test func aChoiceWithoutAKeyGoesToOneWithBeforeMurmurCloud() {
        #expect(CommandChoice.live(own: .openai, commands: .anthropic, ready: ready(.anthropic, .cloud), cloudIsOut: false) == .anthropic)
        #expect(CommandChoice.live(own: .openai, commands: .local, ready: ready(.sarvam, .cloud), cloudIsOut: false) == .sarvam)
    }

    @Test func withNothingUsableTheRefusalSaysWhatToDo() {
        #expect(CommandChoice.live(own: nil, commands: .cloud, ready: ready(.cloud), cloudIsOut: true) == .cloud)
        #expect(CommandChoice.live(own: nil, commands: .local, ready: ready(), cloudIsOut: false) == .sarvam)
        #expect(CommandChoice.commands(chosen: .cloud, ready: ready(.cloud), cloudIsOut: true) == .cloud)
    }
}
