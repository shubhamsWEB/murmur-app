import Foundation

/// A script that closes windows or tabs, checked against what the user had open before the task (22 Dec: tidying up
/// after itself, a task closed the user's own Chrome window with all its tabs, taking it for one of its searches).
/// Murmur closes what it opened; the user's own windows only when they asked for something to be closed.
enum ScriptWindows {
    struct Window: Equatable, Sendable {
        let id: Int
        let name: String
    }

    /// Whether the user asked for closing, in what they said ("close all these windows", "quit Safari", "tab band
    /// karo"). "Close to 20 lakh" isn't that.
    static func asksToClose(_ request: String) -> Bool {
        request.range(of: #"(?i)\b(close|closing|quit|shut|get rid of|band (kar|kr)\w*|hata\w*)\b(?!\s+(to|by|enough|match|friends?)\b)"#,
                      options: .regularExpression) != nil
    }

    /// Whether a script closes windows or tabs.
    static func closes(_ script: String) -> Bool {
        script.range(of: #"(?i)\bclose\b(?!\s+access)"#, options: .regularExpression) != nil
            && script.range(of: #"(?i)\b(windows?|tabs?)\b"#, options: .regularExpression) != nil
    }

    /// Whether a script closes tabs of a web browser. Asked to "close the other new tabs which you opened", a script
    /// closed every tab but one, the user's own Gmail and YouTube among them (27 Dec): a script can't tell whose a tab
    /// is. Tabs are closed one at a time, by name (browser_close_tab).
    static func closesTabs(_ script: String) -> Bool {
        script.range(of: #"(?i)\b(close|delete)\b"#, options: .regularExpression) != nil
            && script.range(of: #"(?i)\btabs?\b"#, options: .regularExpression) != nil
            && apps(in: script).contains { app in
                ["chrome", "safari", "brave", "edge", "arc", "chromium", "vivaldi", "opera", "firefox", "dia", "comet"]
                    .contains { app.lowercased().contains($0) }
            }
    }

    /// Whether the user asked for every tab to go ("close all tabs", "close all the other tabs", "sab tab band karo").
    static func asksForAllTabs(_ request: String) -> Bool {
        // "All the tabs you opened" and "all the new tabs" are some of them: the user's own stay.
        let some = #"(?i)\b(you|murmur|tu|tum|tune|tumne|aap|aapne)\b.{0,24}\b(open|opened|made|started|khol\w*|khul\w*)\b|\b(new|naye|nayi)\b"#
        return request.range(of: #"(?i)\b(all|every|sab|sabhi|saare|sare)\b(\s+\w+){0,3}\s+tabs?\b"#, options: .regularExpression) != nil
            && request.range(of: some, options: .regularExpression) == nil
    }

    /// What the model is told instead of running a script that closes tabs.
    static let tabRefusal = "Not run: a script can't tell the user's own tabs from the ones opened in this task, so scripts "
        + "don't close browser tabs. Close a tab with browser_close_tab, one at a time, by words from its title or "
        + "address, and only tabs you opened in this task: the tool says which those are. If you can't tell which the "
        + "user means, ask them."

    /// Whether a script may open, change or close windows: the user's are noted down before the first of these.
    static func touchesWindows(_ script: String) -> Bool {
        script.range(of: #"(?i)\b(windows?|tabs?|open|make|close)\b"#, options: .regularExpression) != nil
    }

    /// The apps a script speaks to.
    static func apps(in script: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"(?i)\btell\s+app(?:lication)?\s+"([^"\\]+)""#) else { return [] }
        var out: [String] = []
        for match in regex.matches(in: script, range: NSRange(script.startIndex..., in: script)) {
            guard let range = Range(match.range(at: 1), in: script) else { continue }
            let app = String(script[range])
            if app != "System Events", !out.contains(app) { out.append(app) }
        }
        return out
    }

    /// Asks an app for its windows, one per line: "id | name".
    static func listing(_ app: String) -> String {
        """
        tell application "\(app)"
        set out to ""
        repeat with w in windows
        try
        set out to out & (id of w) & " | " & (name of w) & linefeed
        end try
        end repeat
        return out
        end tell
        """
    }

    static func parse(_ listing: String) -> [Window] {
        listing.replacingOccurrences(of: "Result: ", with: "").split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "|", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let first = parts.first, let id = Int(first) else { return nil }
            return Window(id: id, name: parts.count > 1 ? parts[1] : "")
        }
    }

    /// The user's windows a closing script would or could close. Empty: it closes only others, by their ids.
    static func atRisk(_ script: String, users: [Window]) -> [Window] {
        guard closes(script), !users.isEmpty else { return [] }
        let named = users.filter { script.range(of: "(?<![0-9])\($0.id)(?![0-9])", options: .regularExpression) != nil }
        if !named.isEmpty { return named }
        // Every window it closes is given by its id, and none is the user's.
        if script.range(of: #"(?i)\bid\b[^\n0-9]{0,12}[0-9]+"#, options: .regularExpression) != nil { return [] }
        return users  // by title, position or "every window": it can't be told apart from the user's
    }

    /// What the model is told instead of running it.
    static func refusal(_ risk: [Window], app: String) -> String {
        let list = risk.prefix(6).map { "id \($0.id)" + ($0.name.isEmpty ? "" : " (“\($0.name.prefix(60))”)") }.joined(separator: ", ")
        return "Not run: this would or could close windows the user already had open in \(app) before this task: \(list). "
            + "They didn't ask for anything to be closed, so leave those open. To tidy up, close only windows you opened "
            + "yourself, each by its id (close window id …). Extra windows left open are fine."
    }
}
