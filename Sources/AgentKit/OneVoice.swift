import Foundation

/// Murmur says its answers aloud itself, in one voice. A model asked to "tell me out loud" also knows the Mac's own ways
/// to talk (the `say` command, AppleScript's `say`, VoiceOver), and with one of those two voices talk over each other.
/// This finds them in what a model is about to run.
enum OneVoice {
    /// Told to the model instead of running it. The answer that follows is said aloud, whatever the setting.
    static let instead = "Not run: Murmur speaks by itself, in its own voice, and a second voice would talk over it. Your final "
        + "answer is said aloud: reply with exactly the words to be heard, in the language asked for. Don't use say, "
        + "AppleScript or VoiceOver to speak."

    /// The user wants the Mac's own voice, or the command itself: theirs to have.
    static func asksForMacsVoice(_ said: String) -> Bool {
        has(said, #"\bsay command\b|\bcommand say\b|\b(?:mac|macbook|macos|system|siri|samantha|alex|lekha)(?:['’]?s| ki| ka| ke)?(?: (?:own|built.?in|default))? (?:voice|awaa?z)\b"#)
    }

    /// A shell command that makes the Mac talk. One that only writes the speech to a file doesn't.
    static func talks(command: String) -> Bool {
        let (bare, quoted) = split(command)
        if has(command, #"\b(?:NSSpeechSynthesizer|AVSpeechSynthesizer|pyttsx\d?)\b"#), !has(command, #"toURL|save_to_file|\bwrite\w*\("#) { return true }
        // `say` where a program's name stands: first, after ; & | ( { or a line's end, or after a word that runs another.
        let start = #"(?:^|[;&|\n({`]|\b(?:do|then|else|nohup|time|exec|command|env|caffeinate|xargs(?:\s+-\S+)*)\s)\s*(?:/usr/bin/)?say(?=\s|$|[;&|)}])"#
        for match in matches(bare, start) {
            let rest = bare[match.upperBound...].prefix { !";&|\n".contains($0) }
            // Into a file, or only the list of voices.
            let silent = has(String(rest), #"\s(?:-o\b|--output-file\b)|\s(?:-v|--voice)[ =]*(?:\?|§)?\s*$"#) && !rest.trimmingCharacters(in: .whitespaces).isEmpty
            if !silent || has(bare, #"\bafplay\b"#) { return true }
        }
        if has(bare, #"\bosascript\b"#), quoted.contains(where: { talks(script: $0) }) { return true }
        return has(bare, #"\b(?:ba|z|da|k)?sh\s+(?:-\w+\s+)*-\w*c\b|\beval\b"#) && quoted.contains { talks(command: $0) }
    }

    /// An AppleScript (or JavaScript for Automation) that makes the Mac talk.
    static func talks(script: String) -> Bool {
        let plain = script.replacingOccurrences(of: #"(?s)\(\*.*?\*\)"#, with: " ", options: .regularExpression)
        let (bare, quoted) = split(plain, singles: false)
        let lines = bare.replacingOccurrences(of: #"--[^\n]*"#, with: "", options: .regularExpression)
        if has(lines, #"(?m)(?:^|\bthen\b|\bto\b)[ \t]*say\b(?![^\n]*\bsaving to\b)|\.say\s*\("#) { return true }
        return has(lines, #"\bdo shell script\b|\bdoShellScript\b"#) && quoted.contains { talks(command: $0) }
    }

    /// Something that starts VoiceOver, the Mac's screen reader: its app, its key (⌘F5), its settings.
    static func startsVoiceOver(_ text: String) -> Bool {
        has(text, #"\bVoiceOver(?:Utility|OnOffKey|Starter)?\b"#) && !has(text, #"\b(?:killall|pkill|quit|false|off)\b"#)
    }

    static func isVoiceOverKey(_ keys: String) -> Bool {
        let parts = Set(keys.lowercased().split { "+ -".contains($0) }.map(String.init))
        return parts.contains("f5") && !parts.isDisjoint(with: ["cmd", "command", "⌘"]) && parts.isDisjoint(with: ["shift", "ctrl", "control"])
    }

    // MARK: Reading a command

    /// What's outside quotes (each quoted part a §) and the quoted parts themselves.
    private static func split(_ text: String, singles: Bool = true) -> (bare: String, quoted: [String]) {
        var bare = "", quoted: [String] = [], inside: Character?, part = "", escaped = false
        for c in text {
            if escaped { escaped = false; if inside == nil { bare.append(c) } else { part.append(c) }; continue }
            if c == "\\", inside != "'" { escaped = true; continue }
            if let quote = inside {
                if c == quote { quoted.append(part); part = ""; inside = nil; bare.append("§") } else { part.append(c) }
            } else if c == "\"" || singles && c == "'" { inside = c } else { bare.append(c) }
        }
        // An apostrophe that never closes ("say it's done"): the rest is still words.
        if inside != nil { bare += " " + part }
        return (bare, quoted)
    }

    private static func has(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func matches(_ text: String, _ pattern: String) -> [Range<String.Index>] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text) }
    }
}
