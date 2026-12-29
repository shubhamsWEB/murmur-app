import Foundation

/// Which AI runs a command now: decided here, for typed and spoken commands and for Live, each time one starts.
///
/// 29 Dec: Murmur Cloud's allowance was used up, so Claude was picked for commands and a Sarvam key added, and every
/// task in Live still ended with "allowance used up". Live kept a choice of its own that still said Murmur Cloud, read
/// it once when it started, and fell back to Murmur Cloud whenever its choice couldn't be used.
public enum CommandChoice {
    /// Where Live's own choice is saved. Nothing there: Live follows "AI for commands".
    static let liveKey = "sarvamLiveCommandModel"
    private static let followsKey = "liveFollowsCommands"

    /// Your own keys, in the order they stand in for Murmur Cloud.
    static let own: [RouterChoice] = [.anthropic, .openai, .sarvam]

    /// Live's choice, picked in Settings; nil: the same as commands.
    public static var liveOwn: RouterChoice? {
        get {
            let defaults = UserDefaults.standard
            let saved = defaults.string(forKey: liveKey).flatMap(RouterChoice.init)
            // Once, for a choice from before Live followed commands: Murmur Cloud left behind there after commands
            // moved to a key of your own.
            if !defaults.bool(forKey: followsKey) {
                defaults.set(true, forKey: followsKey)
                if saved == .cloud, own.contains(RouterChoice.current), RouterChoice.current.hasKey {
                    defaults.removeObject(forKey: liveKey)
                    return nil
                }
            }
            return saved == .local ? nil : saved
        }
        set {
            UserDefaults.standard.set(true, forKey: followsKey)
            if let newValue { UserDefaults.standard.set(newValue.rawValue, forKey: liveKey) }
            else { UserDefaults.standard.removeObject(forKey: liveKey) }
        }
    }

    /// The AI commands run on now: the one chosen, or a key of your own while Murmur Cloud has none of its allowance left.
    public static var forCommands: RouterChoice {
        commands(chosen: RouterChoice.current, ready: \.hasKey, cloudIsOut: MurmurCloud.isOut)
    }

    /// The AI Live's commands run on now.
    public static var forLive: RouterChoice {
        live(own: liveOwn, commands: RouterChoice.current, ready: \.hasKey, cloudIsOut: MurmurCloud.isOut)
    }

    /// The key of your own that takes over from Murmur Cloud; nil without one.
    public static var insteadOfCloud: RouterChoice? { own.first(where: \.hasKey) }

    static func commands(chosen: RouterChoice, ready: (RouterChoice) -> Bool, cloudIsOut: Bool) -> RouterChoice {
        chosen == .cloud && cloudIsOut ? own.first(where: ready) ?? chosen : chosen
    }

    /// Live's own choice, then the commands', then a key of yours, then Murmur Cloud: the first that can be used. (Live
    /// needs more than the model on this Mac.) With nothing usable, the one whose refusal says what to do.
    static func live(own mine: RouterChoice?, commands: RouterChoice, ready: (RouterChoice) -> Bool, cloudIsOut: Bool) -> RouterChoice {
        let order = [mine, commands].compactMap { $0 } + own + [.cloud]
        return order.first { $0 != .local && ready($0) && !($0 == .cloud && cloudIsOut) } ?? (ready(.cloud) ? .cloud : .sarvam)
    }
}
