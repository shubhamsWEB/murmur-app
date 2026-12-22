// Murmur's Live mode on the ported brain (StarlingBrain's `live/`): the realtime voice models Murmur offers, the brain's
// config for them, and how a Live session's end reads to the user. Live mode streams the microphone to the model and
// acts while the user talks (the brain's LiveAgent: act, draw, find, check, delegate); Esc twice stops it.
//
// This file uses StarlingBrain and Foundation only, so it builds and is tested on Linux with the brain. The Mac half
// (the client, the microphone, the screen and the input) is MacLiveAgent.swift.

import Foundation
import StarlingBrain

/// How Murmur receives commands. There is one command brain: the ported planner.
/// Live is its realtime voice interaction mode, not a second command brain.
public enum CommandEngine: String, CaseIterable, Sendable {
    /// Murmur's single agent brain: every spoken command runs on the ported planner.
    case newBrain
    /// Live mode: the command key starts an always-on realtime voice session that acts while you talk.
    case live

    public var display: String {
        switch self {
        case .newBrain: return "Agent"
        case .live: return "Live mode (realtime voice)"
        }
    }

    /// `murmur` and `useNewAgentBrain = false` were choices in old builds. They deliberately migrate to the one
    /// supported brain, rather than reviving a separate agent path after an update or a downgrade.
    public static func stored(_ defaults: UserDefaults = .standard) -> CommandEngine {
        if let raw = defaults.string(forKey: "commandEngine"), let e = CommandEngine(rawValue: raw) { return e }
        return .newBrain
    }

    /// Keep the old flag true so rolling back to an older app does not restore its retired agent path.
    public static func store(_ e: CommandEngine, _ defaults: UserDefaults = .standard) {
        defaults.set(e.rawValue, forKey: "commandEngine")
        defaults.set(true, forKey: "useNewAgentBrain")
    }
}

/// Live mode's realtime models. Murmur Cloud is never one: Live streams the microphone and the screen to the model.
/// Sarvam is Live built from parts (SarvamLive.swift): its realtime speech-to-text and the new agent brain on
/// Sarvam-105B, which reads the screen's element list; no screenshot goes to it.
public enum LiveModel: String, CaseIterable, Sendable {
    case openai
    case gemini
    case qwen
    case sarvam

    public var display: String {
        switch self {
        case .openai: return "OpenAI Realtime"
        case .gemini: return "Gemini Live"
        case .qwen: return "Qwen Omni"
        case .sarvam: return "Sarvam (Hindi and English)"
        }
    }

    /// Whether this model runs as the brain's live session (a realtime model that sees the screen). Sarvam runs as
    /// SarvamLive instead.
    public var isRealtime: Bool { self != .sarvam }

    /// The brain's live provider spec (each backend's default model: gpt-realtime-2.1, gemini-4-live, Qwen's).
    public var spec: String {
        switch self {
        case .openai: return "openai-realtime"
        case .gemini: return "gemini-live"
        case .qwen: return "qwen"
        case .sarvam: return "sarvam"
        }
    }

    /// The vendor the live backend asks the key of, and Murmur's key account for it (Keychain on the Mac, the
    /// Credential Manager on Windows). OpenAI's is the key Murmur already keeps for commands.
    public var keyVendor: String {
        switch self {
        case .openai: return "openai"
        case .gemini: return "gemini"
        case .qwen: return "dashscope"
        case .sarvam: return "sarvam"
        }
    }

    /// Where the key comes from, for the key prompt.
    public var keySource: String {
        switch self {
        case .openai: return "platform.openai.com"
        case .gemini: return "aistudio.google.com"
        case .qwen: return "Alibaba Cloud Model Studio (DashScope)"
        case .sarvam: return "dashboard.sarvam.ai"
        }
    }

    /// The model stored under `liveModel` (default Gemini Live, the brain's default).
    public static func stored(_ defaults: UserDefaults = .standard) -> LiveModel {
        defaults.string(forKey: "liveModel").flatMap(LiveModel.init(rawValue:)) ?? .gemini
    }
}

public enum LiveMode {
    /// The brain's config for Live mode: keys from Murmur only (`environment` is empty), the offline checker for the
    /// safety gate's risk questions, and the live provider. The pixel grounder is Gemini's computer-use model only with
    /// Gemini Live (the same key and vendor); with the others targets come from the screen's elements and the live
    /// model, so no third provider sees the screen.
    /// `helperModel`: with OpenAI Realtime, the OpenAI model Murmur's commands use (its key, the same company)
    /// finds what Live means on the screen: it picks from the screen's elements and points at the screenshot when
    /// they don't name it. Without it Live finds only elements whose names match the words.
    /// How soon OpenAI Realtime takes your turn as finished: "low" waits longest, "medium" (default), "high" soonest.
    public static var turnEagerness: String {
        let saved = UserDefaults.standard.string(forKey: "liveTurnEagerness") ?? ""
        return ["low", "medium", "high", "auto"].contains(saved) ? saved : "medium"
    }

    public static func config(_ model: LiveModel, helperModel: String? = nil) -> Config {
        ScreenAgentBrain.murmurBrain()  // called Murmur in its prompts and messages
        // Hindi spoken with English is written in English letters (Hinglish), as Murmur's dictation writes it, never
        // in Urdu or Devanagari script; English stays English.
        STLiveOpenAI.transcriptionPrompt = "The speaker talks to their Mac in English or in Hinglish (Hindi mixed "
            + "with English). Write Hindi words in English letters, for example: open Chrome karo, WhatsApp kholo."
        // The full transcription model: the mini one wrote Hinglish in Urdu script ("اوپن کروم" for "open Chrome").
        STLiveOpenAI.transcriptionModel = "gpt-4o-transcribe"
        // The end of your turn by meaning, not by a 300 ms pause: Hindi and English mixed has pauses mid-sentence,
        // and each one sent half a request, which the model acted on, then the rest.
        STLiveOpenAI.turnDetection = ["type": "semantic_vad", "eagerness": .str(turnEagerness), "create_response": true,
                                      "interrupt_response": true]
        let cfg = Config()
        cfg.maxTurns = ScreenAgentBrain.maxTurns
        cfg.maxSeconds = ScreenAgentBrain.maxSeconds
        cfg.liveSilenceMs = 700  // Gemini and Qwen end a turn on silence: long enough for a pause mid-sentence
        cfg.confirmPolicy = ScreenAgentBrain.confirmPolicy
        cfg.environment = { [:] }
        cfg.dataDir = ScreenAgentBrain.dataDir
        cfg.keyEnvs[model.keyVendor] = []
        cfg.liveProvider = model.spec
        cfg.decider = "local"
        if model != .gemini { cfg.grounder = "" }
        if model == .openai, let helper = helperModel, !helper.isEmpty {
            cfg.grounder = "openai:\(helper)"
            cfg.liveChooser = "structured:openai:\(helper)"
        }
        return cfg
    }

    /// What to tell the user when a Live session ends (`live.state` with `on: false`). Nil: the user ended it (Esc
    /// twice, the command key, a stop), which needs no message.
    /// A step as the bar at the top shows it: "click 639 361" is "Clicking", "type \"Chrome\"" is "Typing “Chrome”".
    public static func describe(_ line: String) -> String {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        guard let verb = parts.first?.lowercased() else { return "" }
        var rest = parts.count > 1 ? parts[1] : ""
        if rest.hasPrefix("\""), rest.hasSuffix("\""), rest.count >= 2 { rest = String(rest.dropFirst().dropLast()) }
        rest = rest.replacingOccurrences(of: "\\n", with: " ⏎").trimmingCharacters(in: .whitespaces)
        if rest.count > 40 { rest = String(rest.prefix(39)) + "…" }
        switch verb {
        case "click", "double_click", "right_click", "tap", "el_click", "press_el":
            if let name = quoted(rest) { return "Clicking “\(name)”" }
            return "Clicking"
        case "move", "hover": return "Moving the pointer"
        case "drag": return "Dragging"
        case "type": return rest.isEmpty ? "Typing" : "Typing “\(rest)”"
        case "press", "key", "keys": return rest.isEmpty ? "Pressing keys" : "Pressing \(rest)"
        case "scroll", "el_scroll": return "Scrolling"
        case "open", "open_app": return rest.isEmpty ? "Opening" : "Opening \(rest)"
        case "wait": return "Waiting"
        default: return verb.replacingOccurrences(of: "_", with: " ").capitalized + (rest.isEmpty ? "" : " \(rest)")
        }
    }

    /// The first quoted name in a step's arguments (`@"Send" 3 4` → Send), for naming what a step touched.
    static func quoted(_ text: String) -> String? {
        guard let open = text.firstIndex(of: "\""), let close = text[text.index(after: open)...].firstIndex(of: "\"") else { return nil }
        let name = text[text.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : String(name.prefix(40))
    }

    /// A step that failed, in words: "Clicking “Send” didn't work" (never "click 963 330").
    public static func failed(_ line: String) -> String {
        "\(describe(line)) didn't work"
    }

    public static func endMessage(error: String?, model: LiveModel) -> String? {
        guard let error, !error.isEmpty else { return nil }
        if error == "live session closed" { return "\(model.display) ended the session." }
        let lower = error.lowercased()
        if lower.contains("api key") || lower.contains("api_key") {
            return "Live mode needs a \(model.display) key: add it in Murmur's settings (Commands → Live mode)."
        }
        // The brain names the error's type first ("ConnectionError: …"): the words after it are what to show.
        var words = error
        if let r = words.range(of: #"^[A-Za-z]*(Error|Exception|Closed): "#, options: .regularExpression) {
            words.removeSubrange(r)
        }
        return "Live mode stopped: \(words)"
    }
}
