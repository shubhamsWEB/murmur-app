import Foundation

/// Murmur's own settings by voice: "don't speak from now on", "turn on grammar fixing", "bolna band karo". What each is
/// called, what it can be, and which sentences plainly ask to change one. (The app reads and writes them: `Host`.)
public struct OwnSetting: Sendable {
    public struct Choice: Sendable {
        public let value: String, title: String, words: [String]
    }

    public let id: String
    /// As Settings names it.
    public let title: String
    /// Other ways to call it, in lowercase without "the" or "your".
    public let words: [String]
    /// What it can be besides on and off. Empty: a switch.
    public let choices: [Choice]
    /// Values that let something go ahead unasked, send something out, or keep something new: Murmur asks once more.
    public let asks: [String: String]

    init(_ id: String, _ title: String, _ words: [String], choices: [Choice] = [], asks: [String: String] = [:]) {
        self.id = id
        self.title = title
        self.words = words
        self.choices = choices
        self.asks = asks
    }

    /// How a value reads in a sentence.
    public func name(of value: String) -> String { choices.first { $0.value == value }?.title ?? value }
}

public enum OwnSettings {
    /// What the app gives: a setting's value now (nil: there's no such thing here), and changing it (nil: done, else why
    /// not).
    public struct Host {
        public var read: @MainActor (_ id: String) -> String?
        public var write: @MainActor (_ id: String, _ value: String) async -> String?
        /// Say the last answer aloud, or the next one when there's `more` to do: false when there's none.
        public var sayOnce: @MainActor (_ more: Bool) -> Bool

        public init(read: @escaping @MainActor (String) -> String?, write: @escaping @MainActor (String, String) async -> String?,
                    sayOnce: @escaping @MainActor (Bool) -> Bool) {
            self.read = read
            self.write = write
            self.sayOnce = sayOnce
        }
    }

    /// The one that `Request.setting` names for "read the answer out", which changes nothing.
    public static let once = "once"

    public static let all: [OwnSetting] = [
        OwnSetting("speak", "Speak answers", ["speak", "speaking", "speech", "voice", "talking", "talking back", "speak option", "reading answers",
                                              "spoken answers", "reading answers out", "reading answers aloud", "voice answers", "bolna"]),
        OwnSetting("pace", "Speaking pace", ["speaking speed", "talking speed", "voice speed", "speech speed", "pace"], choices: [
            .init(value: "0.85", title: "slower", words: ["slow", "slower", "slowly", "dheere"]),
            .init(value: "1.0", title: "normal", words: ["normal", "normally", "regular", "default"]),
            .init(value: "1.2", title: "faster", words: ["fast", "faster", "quick", "quicker", "quickly", "jaldi", "tez"])]),
        OwnSetting("live", "Live mode", ["live"]),
        OwnSetting("selective", "Listen selectively", ["selective listening", "listening selectively"],
                   asks: ["off": "Live will act on everything it hears: a film, a call, other people in the room."]),
        OwnSetting("voices", "Know my voice", ["knowing my voice", "voice recognition", "recognising my voice", "recognizing my voice"]),
        OwnSetting("echo", "Take the Mac's own sound out", ["taking mac's own sound out", "echo cancellation", "echo cancelling"]),
        OwnSetting("liveAsks", "Ask before payments and deletions in Live", ["asking before payments", "asking before payments and deletions",
                                                                             "ask before payments", "ask before payments and deletions"],
                   asks: ["off": "In Live, Murmur will pay, buy, delete and change accounts as it's asked, without checking with you."]),
        OwnSetting("macMic", "Use the Mac's microphone over AirPods", ["mac microphone over airpods", "mac's microphone over airpods"]),
        OwnSetting("button", "Murmur button on screen", ["murmur button", "on screen button", "floating button"]),
        OwnSetting("offerMeetings", "Offer meeting notes", ["offering meeting notes", "meeting notes offer", "meeting notes"]),
        OwnSetting("hidden", "Hide from screen sharing", ["hiding from screen sharing", "hide from screen share", "screen sharing protection"],
                   asks: ["off": "Others will see Murmur's answers and meeting notes when you share your screen."]),
        OwnSetting("fit", "Fit to the sentence", ["fitting to sentence", "fit to sentence"]),
        OwnSetting("cleanup", "Tidy up what you say", ["ai cleanup", "cleanup", "clean up", "ai clean up", "tidying up", "tidy up", "dictation cleanup"]),
        OwnSetting("grammar", "Fix grammar", ["grammar", "grammar fix", "grammar fixing", "grammar correction", "fixing grammar"]),
        OwnSetting("clear", "Clear voice", ["noise removal", "noise cancellation", "noise reduction"]),
        OwnSetting("quiet", "Quiet voice", ["whisper mode", "quiet mode"]),
        OwnSetting("level", "Set the microphone level", ["microphone level", "mic level", "setting microphone level"]),
        OwnSetting("firstWord", "Catch your first word", ["catching first word", "catch first word", "catching my first word", "catch my first word"]),
        OwnSetting("screenWords", "Words on screen", ["screen words", "listening for words on screen"]),
        OwnSetting("tapToWrite", "Tap to write", ["tapping to write", "write on tap"]),
        OwnSetting("detect", "Tell commands from dictation", ["telling commands from dictation", "command detection", "detecting commands"]),
        OwnSetting("riskyOnly", "Ask only before something risky", ["asking only before something risky"],
                   asks: ["on": "Murmur will click, type, run commands and send what you asked for without asking about each."]),
        OwnSetting("pause", "Pause indexing", ["indexing pause"]),
        OwnSetting("battery", "Index on battery", ["indexing on battery", "battery indexing"]),
        OwnSetting("hours", "Index only at set hours", ["indexing only at set hours", "index hours", "indexing hours"]),
        OwnSetting("login", "Open Murmur when you log in", ["open at login", "opening at login", "start at login", "launch at login", "auto start", "autostart"]),
        OwnSetting("updates", "Check for updates by itself", ["automatic updates", "auto update", "auto updates", "automatic update checks", "update checks"]),
        OwnSetting("history", "Keep a history", ["dictation history", "history", "keeping history", "keeping a history"],
                   asks: ["off": "What's in it now is deleted from this Mac as well."]),
        OwnSetting("recordings", "Keep recordings", ["keeping recordings", "recordings"],
                   asks: ["on": "Every recording, and what was heard, is saved in Documents › Murmur Recordings on this Mac."]),
        OwnSetting("commands", "Remember commands", ["remembering commands", "command memory", "command history"]),
        OwnSetting("mistakes", "Learn from mistakes", ["learning from mistakes", "self improvement"]),
        OwnSetting("screenMemory", "Remember what I work on", ["screen memory", "remembering what i work on"],
                   asks: ["on": "Murmur will read the windows you work in, and keep what it learns on this Mac."]),
        OwnSetting("pictures", "Look at windows, not only read them", ["looking at windows", "pictures of windows"]),
        OwnSetting("sent", "Keep what you send", ["keeping what i send", "keep what i send"]),
        OwnSetting("brief", "Morning brief and evening wrap-up", ["morning brief", "evening wrap up", "wrap up", "daily brief", "brief", "briefs"]),
        OwnSetting("aiApps", "Share memory with AI apps", ["sharing memory with ai apps", "memory sharing"],
                   asks: ["on": "Claude, Cursor and other AI apps on this Mac will be able to ask Murmur what it remembers."]),
        OwnSetting("look", "See the screen with each command", ["seeing screen with each command", "seeing my screen", "looking at my screen"],
                   asks: ["on": "The text of the window you're in goes to your commands' AI with every command."]),
        OwnSetting("codingStarts", "Start coding agents without asking", ["starting coding agents without asking"],
                   asks: ["on": "Claude Code or Codex will open and start building without a question first."]),
        OwnSetting("meetingSound", "Keep each meeting's sound", ["keeping meeting sound", "meeting recordings", "meeting sound", "meeting audio"],
                   asks: ["on": "The sound of every meeting is kept on this Mac."]),
        OwnSetting("cloudCommands", "Murmur Cloud for commands", ["murmur cloud commands", "using murmur cloud for commands"],
                   asks: ["on": "Your commands, with what's on screen when they need it, will go to Murmur Cloud."]),
        OwnSetting("cloudDictation", "Murmur Cloud for dictation", ["murmur cloud dictation", "using murmur cloud for dictation"],
                   asks: ["on": "What you dictate will be turned into text through Murmur Cloud."]),
    ]

    /// The names of them all, for a model.
    public static var names: String { all.map(\.title).joined(separator: "; ") }

    // MARK: What was asked

    public struct Request: Equatable, Sendable {
        /// A setting's id, or `once`.
        public let setting: String
        /// "on", "off" or a choice's value.
        public let value: String
        /// What else was asked in the same breath: "start speaking and tell me the weather".
        public let rest: String?
        /// Only Murmur can be meant, also where the words could have been dictated into a text box.
        public let plain: Bool
    }

    /// The change a sentence asks for, when it asks for nothing else first. `last`: the setting changed a moment ago,
    /// for "turn it back on".
    public static func asked(_ said: String, last: String? = nil) -> Request? {
        let text = clean(said)
        guard !text.isEmpty, text.count < 240 else { return nil }
        if let later = laterOnly(said) { return later }
        if let whole = change(text, last: last) { return whole }
        // "Start speaking and tell me the weather": the change, then the rest. Only after a part that is one.
        for joiner in [" and then ", " and ", " then ", ", ", ". ", " aur ", " और "] {
            guard let cut = text.range(of: joiner), let first = change(String(text[..<cut.lowerBound]), last: last) else { continue }
            let rest = strip(said, after: text[cut.upperBound...])
            guard !rest.isEmpty else { continue }
            // "Turn it on and speak the answer": all one wish.
            if let second = change(clean(rest), last: last), second.setting == first.setting || second.setting == once && first.setting == "speak" {
                return first
            }
            return Request(setting: first.setting, value: first.value, rest: rest, plain: false)
        }
        // "Tell me the weather and speak the answer": this one answer is said, whatever the setting.
        for joiner in [" and ", " aur ", ", "] {
            guard let cut = text.range(of: joiner, options: .backwards), let end = change(String(text[cut.upperBound...]), last: nil),
                  end.setting == once else { continue }
            return Request(setting: once, value: "on", rest: String(text[..<cut.lowerBound]), plain: false)
        }
        return nil
    }

    /// The setting a model or a person names ("fix grammar", "the grammar option").
    public static func named(_ name: String) -> OwnSetting? {
        let wanted = bare(name)
        guard !wanted.isEmpty else { return nil }
        return all.first { $0.id.lowercased() == wanted || calls($0).contains(wanted) }
    }

    /// The value a model gives for it, or nil when it can't be that.
    public static func value(_ given: String, for setting: OwnSetting) -> String? {
        let v = clean(given)
        if let choice = setting.choices.first(where: { $0.value == v || $0.title == v || $0.words.contains(v) }) { return choice.value }
        guard setting.choices.isEmpty else { return nil }
        if ["on", "true", "yes", "enable", "enabled", "1", "chalu"].contains(v) { return "on" }
        if ["off", "false", "no", "disable", "disabled", "0", "band", "never"].contains(v) { return "off" }
        return nil
    }

    /// Whether the user's own words are about this setting: a page Murmur read can't change one unasked.
    public static func isAbout(_ setting: OwnSetting, _ said: String) -> Bool {
        let small: Set<String> = ["the", "a", "an", "to", "of", "in", "on", "with", "and", "or", "what", "you", "i", "my", "your", "it", "is", "for",
                                  "from", "by", "up", "not", "only", "each", "murmur", "before", "when", "them", "own", "out", "use"]
        func stems(_ text: String) -> Set<String> {
            Set(clean(text).split { !$0.isLetter }.map(String.init).filter { $0.count > 2 && !small.contains($0) }.map { String($0.prefix(5)) })
        }
        let mine = ([setting.title] + setting.words + setting.choices.flatMap(\.words)).reduce(into: Set<String>()) { $0.formUnion(stems($1)) }
        return !mine.isDisjoint(with: stems(said))
    }

    /// What Murmur says once it's done.
    public static func done(_ setting: OwnSetting, _ value: String, already: Bool) -> String {
        if setting.id == "speak" {
            return value == "on" ? "\(already ? "I already read" : "Okay, I'll read") my answers out to you."
                : "\(already ? "I'm already quiet." : "Okay, I'll stay quiet.") My answers show on screen. Say “start speaking” to hear me again."
        }
        if setting.id == "pace" { return value == "1.0" ? "Okay, I'll talk at my normal pace." : "Okay, I'll talk \(setting.name(of: value))." }
        return "\(setting.title) is \(already ? "already " : "")\(setting.choices.isEmpty ? value : "set to " + setting.name(of: value))\(already ? "" : " now")."
    }

    // MARK: Words

    /// Lowercase, without the name in front, "please", and "from now on".
    static func clean(_ said: String) -> String {
        var t = " " + said.lowercased().replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "do not", with: "don't") + " "
        t = t.replacingOccurrences(of: #"[.!?।,;:]+(?=\s*$)"#, with: "", options: .regularExpression)
        if let rest = WakeName.strip(t.trimmingCharacters(in: .whitespaces)), !rest.isEmpty { t = " " + rest.lowercased() + " " }
        t = t.replacingOccurrences(of: #"^\s*(?:(?:hey|hi|ok|okay|so|now|please|also|actually|can you|could you|would you|will you|i want you to|i need you to|you should|you can|ab|abhi|zara)[ ,]+)+"#,
                                   with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: standing, with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"[ ,]+(?:please|for me|ok|okay|yaar|bhai|na)(?=\s*$)"#, with: " ", options: .regularExpression)
        return t.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
    }

    private static let standing = #"[ ,]+(?:from now on(?:wards)?|from here on|going forward|from today(?: onwards)?|any ?more|any longer|in (?:the )?future|for good|permanently|at all|always|ab se|aage se|aaj se|आगे से|अब से)(?=[ ,.]|$)"#

    /// Said as a rule for the future: "stop talking" alone only quiets Murmur now.
    static func isStanding(_ said: String) -> Bool { (" " + said.lowercased()).range(of: standing, options: .regularExpression) != nil }

    /// The rest of a sentence as it was said, capitals and all.
    private static func strip(_ said: String, after rest: Substring) -> String {
        let r = String(rest)
        if let kept = said.range(of: r, options: [.caseInsensitive, .backwards]) { return String(said[kept.lowerBound...]).trimmingCharacters(in: .whitespaces) }
        return r
    }

    /// A setting's name without what's said around it: "your grammar fixing option" → "grammar fixing".
    private static func bare(_ name: String) -> String {
        var t = " " + clean(name).replacingOccurrences(of: #"[^\p{L}\p{M}\p{N}' ]"#, with: " ", options: .regularExpression) + " "
        t = t.replacingOccurrences(of: #" (?:the|your|my|murmur's|a|an) "#, with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: #" (?:setting|settings|option|options|feature|switch|toggle)(?= *$)"#, with: " ", options: .regularExpression)
        return t.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
    }

    private static func calls(_ setting: OwnSetting) -> Set<String> { called[setting.id] ?? [] }
    private static let called: [String: Set<String>] = Dictionary(uniqueKeysWithValues: all.map { s in
        (s.id, Set(([s.title] + s.words).flatMap { [bare($0), bare($0 + " mode")] }))
    })

    // MARK: Sentences

    private static let answers = #"(?:(?:the|your|all|all the|all your|every|any|my) )?(?:answers?|responses?|repl(?:y|ies)|results?)"#
    private static let aloud = #"(?: (?:out loud|aloud|loudly|out|to me|by voice|in voice))*"#

    private static let speakOff = [
        #"^(?:don't|never|stop|quit|no need to|you don't (?:need|have) to|no more) (?:speak(?:ing)?|talk(?:ing)?|read(?:ing)?|say(?:ing)?|tell(?:ing)?)(?: me)?(?: out)? \#(answers)\#(aloud)$"#,
        #"^(?:don't|never|you don't (?:need|have) to|no need to) (?:speak|talk)(?: back)?\#(aloud)$"#,
        #"^(?:turn off your voice|mute yourself|keep quiet|stay quiet|stay silent|answer silently|reply silently|(?:just|only) (?:show|type|write)(?: me)? \#(answers)(?: on (?:the )?screen)?)$"#,
        #"^(?:mat bolo|mat bolna|bolna mat|bolna band (?:karo|kar do|kardo|kar)|bolna bandh (?:karo|kar do)|(?:jawab|answer) (?:mat bolo|bolna band karo)|bolne ki zaroorat nahi(?: hai)?)$"#,
        #"^(?:मत बोलो|मत बोलना|बोलना मत|बोलना बंद (?:करो|कर दो)|जवाब मत बोलो)$"#,
    ]
    /// Alone, these quiet Murmur now; said for the future, they're the setting.
    private static let speakOffLater = #"^(?:stop (?:speaking|talking)|be quiet|be silent|shut up|chup raho|chup rehna|चुप रहो|चुप रहना)$"#
    private static let speakOn = [
        #"^(?:start|begin|resume|keep) (?:speaking|talking)(?: again)?(?: to me)?$"#,
        #"^(?:start|begin|resume|keep) (?:reading|saying|speaking)(?: out)? \#(answers)\#(aloud)(?: again)?$"#,
        #"^(?:speak|say|read)(?: out)? (?:your|all your|all the|all|every|my) (?:answers?|responses?|repl(?:y|ies))\#(aloud)$"#,
        #"^(?:speak|talk)(?: back)? to me(?: again)?$|^(?:speak|talk) (?:again|back|out loud|aloud)$|^unmute yourself$|^turn on your voice$"#,
        #"^(?:answer|reply|respond)(?: to)?(?: me)? (?:out loud|aloud|by voice|in voice|by speaking)$"#,
        #"^(?:bolna (?:shuru|chalu|start) (?:karo|kar do|kardo)|bolo(?: ab)?|(?:jawab|answer) bol(?: ke| kar)?(?: do| batao| bata do| dena)?|bol ?(?:ke|kar) (?:batao|bata do|batana|jawab do|answer do))$"#,
        #"^(?:बोलना (?:शुरू|चालू) (?:करो|कर दो)|(?:जवाब )?बोल ?कर (?:बताओ|बता दो|बताना|जवाब दो)|जवाब बोलो)$"#,
    ]
    private static let sayOnce = #"^(?:speak|say|read)(?: me)?(?: out)? (?:the|that|this|the last|your last|whatever the) (?:answer|response|reply|result)(?: is)?\#(aloud)(?: again)?$|^(?:say|read) (?:that|it) (?:again|out loud|aloud|out)$|^jawab bolo$|^phir se bolo$|^फिर से बोलो$"#
    private static let pace = #"^(?:speak|talk|read)(?: to me)?(?: a (?:bit|little))?(?: more)? (slow|slower|slowly|fast|faster|quicker|quickly|normally|at (?:a |your )?normal (?:speed|pace))$|^(dheere|tez|jaldi) bolo$|^(?:slow|speed) your voice (down|up)$"#

    private static func change(_ text: String, last: String?) -> Request? {
        func matches(_ pattern: String) -> [String]? {
            guard let regex = made[pattern] ?? (try? NSRegularExpression(pattern: pattern)),
                  let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
            return (1..<max(1, m.numberOfRanges)).compactMap { Range(m.range(at: $0), in: text).map { String(text[$0]) } }
        }
        if speakOff.contains(where: { matches($0) != nil }) {
            return Request(setting: "speak", value: "off", rest: nil, plain: matches(#"answer|response|repl|voice|yourself|results?"#) != nil)
        }
        if matches(sayOnce) != nil { return Request(setting: once, value: "on", rest: nil, plain: false) }
        if speakOn.contains(where: { matches($0) != nil }) {
            return Request(setting: "speak", value: "on", rest: nil, plain: matches(#"answer|response|repl|voice|yourself"#) != nil)
        }
        if let how = matches(pace)?.first {
            let slow = how.hasPrefix("slow") || how == "dheere" || how == "down"
            return Request(setting: "pace", value: how.contains("normal") ? "1.0" : slow ? "0.85" : "1.2", rest: nil, plain: false)
        }
        if matches(#"^resume indexing$"#) != nil { return Request(setting: "pause", value: "off", rest: nil, plain: true) }
        if matches(#"^(?:pause|stop) indexing$"#) != nil { return Request(setting: "pause", value: "on", rest: nil, plain: true) }
        // "Turn off grammar fixing", "switch the brief back on", "disable Quiet voice", "grammar fixing band karo".
        for (pattern, onFirst) in switches {
            guard let found = matches(pattern), found.count == 2 else { continue }
            let state = onFirst ? found[0] : found[1], name = onFirst ? found[1] : found[0]
            let on = ["on", "enable", "activate", "start", "chalu", "shuru", "chaalu", "start", "चालू", "शुरू"].contains(state)
            let wanted = bare(name)
            if ["it", "that", "it back", "that back", "isko", "ise", "इसे"].contains(wanted) {
                guard let last else { return nil }
                return Request(setting: last, value: on ? "on" : "off", rest: nil, plain: false)
            }
            guard let setting = named(wanted), setting.choices.isEmpty else { continue }
            return Request(setting: setting.id, value: on ? "on" : "off", rest: nil, plain: true)
        }
        return nil
    }

    private static let switches: [(String, Bool)] = [
        (#"^(?:turn|switch|put) (?:back )?(on|off) (.+?)(?: again)?$"#, true),
        (#"^(?:turn|switch|put) (.+?) (?:back )?(on|off)(?: again)?$"#, false),
        (#"^(enable|disable|activate|deactivate) (.+?)(?: again)?$"#, true),
        (#"^(.+?) (?:ko )?(on|off|chalu|chaalu|shuru|band|bandh) (?:karo|kar do|kardo|kar dena|karna|kar)$"#, false),
        (#"^(.+?) (?:को )?(चालू|शुरू|बंद) (?:करो|कर दो|कर देना)$"#, false),
    ]
    private static let made: [String: NSRegularExpression] = Dictionary(
        uniqueKeysWithValues: Set(speakOff + speakOn + [sayOnce, pace] + switches.map(\.0)).compactMap { p in (try? NSRegularExpression(pattern: p)).map { (p, $0) } })

    /// "Stop talking from now on": the setting, where alone it only quiets Murmur.
    static func laterOnly(_ said: String) -> Request? {
        guard isStanding(said), clean(said).range(of: speakOffLater, options: .regularExpression) != nil else { return nil }
        return Request(setting: "speak", value: "off", rest: nil, plain: true)
    }
}
