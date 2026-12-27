import Foundation

/// A tool that needs no screen, as Murmur's background worker is handed it: the calendar, reminders, memory, the
/// apps you connected. (The worker lives in another module with its own tool type; this is the shape both agree on.)
public struct DataTool: Sendable {
    public let name: String
    public let description: String
    /// Argument name → (JSON type, what it's for).
    public let properties: [String: (String, String)]
    public let required: [String]
    /// What it returns is yours (your calendar, your notes): a worker that has read it is careful where it goes after.
    public let isPrivate: Bool
    /// What this call would change, in a line, when it changes something and so needs your yes; nil when it only reads.
    public let changes: @Sendable ([String: String]) async -> String?
    public let run: @Sendable ([String: String]) async -> String
}

/// The data tools a background task may use. Nothing here touches the screen, the pointer or the keyboard.
public enum BackgroundData {
    /// A web search without a browser (the one split tasks use): numbered results, each with its address and a
    /// line of text. Nil when it found nothing or failed.
    public static func webSearch(_ query: String) async -> String? {
        // As Murmur, not as a browser: a background task doesn't pass itself off as something else. When the search
        // site turns that away, the task searches in its own browser instead.
        let found = await TaskSplitter.webSearch(query, agent: "Murmur (background task; +https://usemurmur.org)")
        return found.hasPrefix("1. ") ? found : nil
    }

    /// Words in a connected app's tool name that mean it changes something, whatever else the name says
    /// ("create_list" lists nothing; "mark_as_read" reads nothing).
    static let changing: Set<String> = ["create", "update", "delete", "remove", "add", "set", "send", "post", "write", "mark", "move", "archive",
                                        "assign", "close", "comment", "edit", "insert", "append", "upload", "invite", "merge", "run", "execute",
                                        "cancel", "complete", "duplicate", "rename", "share", "publish", "reply", "react", "approve", "reject",
                                        "transition", "resolve", "reopen", "star", "pin", "import", "sync", "trigger", "start", "stop",
                                        "replace", "patch", "put", "drop", "submit", "book", "pay", "order", "purchase", "transfer", "enable",
                                        "disable", "toggle", "clear", "reset", "revoke", "grant", "subscribe", "unsubscribe", "follow", "like",
                                        "vote", "accept", "decline", "rsvp", "forward", "draft", "save", "restore", "lock", "unlock", "exec"]

    static func changes(_ tool: String) -> Bool {
        tool.lowercased().split(whereSeparator: { !$0.isLetter }).contains { changing.contains(String($0)) }
    }

    /// `onMurmurCloud`: the task's model is Murmur Cloud, which never reads memory (it stays on this Mac).
    @MainActor
    public static func tools(onMurmurCloud: Bool) -> [DataTool] {
        var tools = [
            DataTool(name: "calendar_events", description: "Read the user's calendar events, from every calendar account",
                     properties: ["start": ("string", "today, tomorrow, a weekday, or YYYY-MM-DD"),
                                  "days": ("number", "how many days: 1 for a day, 7 for a week"),
                                  "search": ("string", "only events mentioning this; empty for all")],
                     required: ["start"], isPrivate: true, changes: { _ in nil }) { args in
                await AppData.events(start: args["start"] ?? "today", days: Int(Double(args["days"] ?? "") ?? 1),
                                     search: args["search"] ?? "")
            },
            DataTool(name: "reminders_list", description: "Read the user's reminders",
                     properties: ["search": ("string", "only reminders mentioning this; empty for all")],
                     required: [], isPrivate: true, changes: { _ in nil }) { args in
                await AppData.reminders(search: args["search"] ?? "", completed: false)
            },
        ]
        if !onMurmurCloud {
            tools.append(DataTool(
                name: "ask_memory",
                description: "Look up what Murmur knows about the user's world: people, organizations, projects, what's "
                    + "coming up and what the user has to do. For \"who is…\", what they promised or are waiting on, and "
                    + "before writing to someone",
                properties: ["query": ("string", "a name, project or topic, or the question in a few words")],
                required: ["query"], isPrivate: true, changes: { _ in nil }) { args in
                    await Brain.shared.ask(args["query"] ?? "")
                })
        }
        let connected = ConnectorTools.shared.summary
        if !connected.isEmpty {
            tools.append(DataTool(
                name: "app_tools", description: "List what a connected app can do (its tools and their arguments), before "
                    + "use_app. Connected:\n" + connected,
                properties: ["app": ("string", "the app, e.g. linear, notion, atlassian")],
                required: ["app"], isPrivate: false, changes: { _ in nil }) { args in
                    await MainActor.run { Connectors.shared.describe(args["app"] ?? "") }
                })
            tools.append(DataTool(
                name: "use_app", description: "Use a connected app's tool: read or change the user's issues, pages, tickets "
                    + "and docs in the apps they connected. A change is confirmed with the user first",
                properties: ["app": ("string", "the app, e.g. linear"), "tool": ("string", "the tool's exact name from app_tools"),
                             "arguments": ("string", "the tool's arguments as a JSON object, e.g. {\"query\": \"login bug\"}")],
                required: ["app", "tool"], isPrivate: true,
                changes: { args in
                    let app = args["app"] ?? "", tool = args["tool"] ?? ""
                    return await MainActor.run {
                        // A tool the app doesn't have changes nothing (the call says so): nothing to ask about,
                        // and no line built from a name the model made up.
                        guard Connectors.shared.has(app, tool) else { return nil }
                        guard !Connectors.shared.readsOnly(app, tool) || BackgroundData.changes(tool) else { return nil }
                        let name = Connectors.shared.find(app)?.name ?? app
                        return "\(tool.replacingOccurrences(of: "_", with: " ").capitalizedFirst) in \(name)"
                    }
                }) { args in
                    await Connectors.shared.call(app: args["app"] ?? "", tool: args["tool"] ?? "", arguments: args["arguments"] ?? "{}")
                })
        }
        return tools
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
