import Foundation

/// The kinds of action Murmur asks about before doing, each of which can be always allowed (Settings lists them, to
/// take back). Paying, buying and transferring money always ask, whatever is allowed.
public enum Permission: String, CaseIterable, Sendable {
    case clicks, scripts, commands, messages, quitting, shortcuts, coding

    /// In the panel's "Always allow …" button and on the Settings page.
    public var display: String {
        switch self {
        case .clicks: return "Clicks that send, post or delete"
        case .scripts: return "Scripts that change things in apps"
        case .commands: return "Terminal commands that change things"
        case .messages: return "Sending messages"
        case .quitting: return "Quitting apps"
        case .shortcuts: return "Running Shortcuts"
        case .coding: return "Claude Code and Codex"
        }
    }

    /// Short, for the button: "Always Allow Clicks".
    public var short: String {
        switch self {
        case .clicks: return "Clicks"
        case .scripts: return "Scripts"
        case .commands: return "Commands"
        case .messages: return "Messages"
        case .quitting: return "Quitting"
        case .shortcuts: return "Shortcuts"
        case .coding: return "Coding Agents"
        }
    }

    /// Allowed for good: Murmur goes ahead without asking. (The coding agents keep their old setting.)
    public var alwaysAllowed: Bool {
        get {
            self == .coding ? AssistantCLI.autoApprove : UserDefaults.standard.bool(forKey: "permissions.always.\(rawValue)")
        }
        nonmutating set {
            if self == .coding { AssistantCLI.autoApprove = newValue; return }
            UserDefaults.standard.set(newValue, forKey: "permissions.always.\(rawValue)")
        }
    }
}

/// Which of Murmur's actions stop to ask. By default only paying or buying, deleting, and account or security
/// changes ask: sending messages, posting, clicks, typing, quitting apps, scripts, Shortcuts and changes inside apps go
/// ahead. `defaults write com.copico.Murmur agentConfirmPolicy all` brings back asking about every kind above.
public enum ConfirmPolicy {
    /// Ask about every kind of action (`Permission`), as before.
    public static var asksAboutEverything: Bool {
        UserDefaults.standard.string(forKey: "agentConfirmPolicy") == "all"
    }

    /// Payments, deletions and account or security changes: these always ask under the default policy.
    public static let pattern = #"(?i)\b(pay|pays|paying|paid|payment|payments|purchase|purchases|buy|buying|checkout|"#
        + #"check out|place (?:the |my |your )?order|order now|subscribe|transfer|send money|wire|upi|withdraw|donate|"#
        + #"credit card|debit card|card number|cvv|bank|delete|deletes|deleting|remove|removes|erase|trash|bin|"#
        + #"uninstall|wipe|discard|destroy|reset|factory|deactivate|close (?:my |your |the )?account|password|passcode|"#
        + #"passkey|two-factor|2fa|security|sign out of all|revoke|authori[sz]e|grant access|permission|permissions|"#
        + #"api key|rm|rmdir|shred)\b"#

    /// A Live session is on: nothing asks until it ends (Esc twice stops it), but what `asksInLive` names.
    nonisolated(unsafe) public static var live = false

    /// What still asks in a Live session: paying or buying, deleting, and changes to an account. Fewer words than
    /// `pattern` (no "remove", "reset", "destroy", "permission", "authorize", "bank" or "security" on their own), so a session that never
    /// asked before asks only where it matters. The same words as the brain's `STConfirmPolicy.livePattern`.
    public static let livePattern = #"(?i)\b(pay|pays|paying|paid|payment|payments|purchase|purchases|buy|buying|checkout|"#
        + #"check out|place (?:the |my |your )?order|order now|subscribe|transfer|send money|wire|upi|withdraw|donate|"#
        + #"card number|cvv|delete|deletes|deleting|erase|trash|bin|discard|rm|rmdir|shred|uninstall|wipe|factory|deactivate|"#
        + #"close (?:my |your |the )?account|password|passcode|passkey|two-factor|2fa|sign out of all|revoke|"#
        + #"api key)\b"#

    /// In Live, paying, deleting and account changes ask first (Settings; on unless turned off). A Live session acts
    /// on what it hears, and a microphone hears more than its owner.
    public static var liveAsksBeforeRisky: Bool {
        UserDefaults.standard.object(forKey: "liveAsksBeforeRisky") as? Bool ?? true
    }

    /// Whether an action described by `text` still asks during a Live session.
    public static func asksInLive(_ text: String) -> Bool {
        liveAsksBeforeRisky && text.range(of: livePattern, options: .regularExpression) != nil
    }

    /// Whether an action described by `text` stops to ask.
    public static func asks(_ text: String) -> Bool {
        if live { return asksInLive(text) }
        return asksAboutEverything || text.range(of: pattern, options: .regularExpression) != nil
    }
}

/// The answer to "Go ahead?".
public enum Approval: Sendable {
    /// No.
    case no
    /// Just this once.
    case once
    /// Everything this task does from here, without asking again.
    case task
    /// This kind of action, from now on (`Permission.alwaysAllowed`).
    case always
}
