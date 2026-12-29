import Foundation

/// What the tour can show working right now, and the order of its stops for that. On a fresh install the speech model
/// may still be downloading, or not be chosen yet, and there may be no model for commands: the tour never asks you to
/// try something that can't work. It shows what's missing first (with Murmur Cloud, which needs no download, right
/// after), and keeps the stops you do by voice for the end, or for the moment they can work.
public enum TourPlan {
    /// Whether Murmur can hear you.
    public enum Speech: Equatable, Sendable {
        case ready
        /// The microphone or Accessibility isn't allowed: the talk key can't do anything.
        case permission
        /// No language picked, so nothing to download yet.
        case choose
        /// On its way: how much of it is here (nil: getting ready).
        case coming(Double?)
        case failed
    }

    /// Whether there's a model for the commands that need one ("summarise this"). "Open Slack" never does.
    public enum Commands: Equatable, Sendable {
        /// Still looking (Ollama takes a moment to answer): nothing is said about it.
        case unknown
        case ready
        case missing
        case coming(Double?)
        case failed
    }

    public static let needs = "needs", murmurCloud = "murmurCloud"
    /// The stops done by voice, in their order.
    public static let spoken = ["talk", "ask"]

    static func complete(_ speech: Speech, _ commands: Commands) -> Bool {
        speech == .ready && (commands == .ready || commands == .unknown)
    }

    /// The stops' order as the tour sets off: with everything here, no "what I need"; with something missing, that
    /// first, and Murmur Cloud next unless it's in use already. The first and last stops stay where they are.
    public static func setOff(_ stops: [String], speech: Speech, commands: Commands, cloudInUse: Bool) -> [String] {
        guard !complete(speech, commands) else { return stops.filter { $0 != needs } }
        guard !cloudInUse, stops.contains(murmurCloud), let at = stops.firstIndex(of: needs) else { return stops }
        var order = stops.filter { $0 != murmurCloud }
        order.insert(murmurCloud, at: at + 1)
        return order
    }

    /// The order after the stop at `index`: the stops done by voice, when they're next and Murmur can't hear yet, go to
    /// just before the goodbye. Once there they stay, and wait or are skipped.
    public static func onward(_ stops: [String], from index: Int, speech: Speech) -> [String] {
        guard speech != .ready, stops.indices.contains(index + 1), spoken.contains(stops[index + 1]) else { return stops }
        let ahead = stops[(index + 1)...]
        let moving = ahead.filter { spoken.contains($0) }
        let rest = ahead.dropLast().filter { !spoken.contains($0) }
        return Array(stops[...index]) + rest + moving + [stops[stops.count - 1]]
    }

    /// What the bird says at "what I need".
    public static func needsScript(speech: Speech, commands: Commands, cloudNext: Bool) -> String {
        let later = "Carry on with the tour, and we'll come back to try it when it's ready. "
        let hearing: String = switch speech {
        case .ready: "I can hear you already. "
        case .permission: "First, I need your permission to use the microphone, and to type for you. You can allow both from here. "
        case .choose: "First, pick the language you'll speak. I download it once, and then it works offline. " + later
        case .coming: "I'm still getting ready to hear you. Your language is on its way. " + later
        case .failed: "The part of me that hears you didn't load. You can try again right here. "
        }
        let thinking: String = switch commands {
        case .unknown, .ready: ""
        case .missing, .failed: "Simple commands, like open Notes, work without a model. Longer ones, like summarise this, need one. "
        case .coming: "The model for longer commands is on its way too. "
        }
        return hearing + thinking + (cloudNext ? "Or skip the downloads, with Murmur Cloud. That's next." : "")
    }
}
