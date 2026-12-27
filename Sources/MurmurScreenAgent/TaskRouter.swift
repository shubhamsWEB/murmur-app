import Foundation

/// How big a request is, so the right model takes it (the idea behind routers like GitHub Copilot's Fusion: easy work
/// on the fast model, long or risky work on the capable one, and a step up when the first model gets stuck).
public enum TaskTier: String, Sendable { case quick, standard, heavy }

public enum TaskRouter {
    /// Words that mark a job with many steps or real stakes: booking, buying, research, forms, comparisons.
    static let heavyWords: Set<String> = [
        "book", "booking", "ticket", "tickets", "buy", "purchase", "order", "checkout", "pay", "flight", "flights",
        "hotel", "hotels", "research", "compare", "comparison", "itinerary", "apply", "application", "register",
        "fill", "form", "report", "summarise", "summarize", "analyse", "analyze", "plan", "schedule", "reserve",
        "reservation", "invoice", "everything", "all", "solve", "sudoku", "puzzle", "crossword", "calculate", "debug", "write", "draft", "each", "every", "sabhi", "poora",
    ]
    static let quickVerbs: Set<String> = [
        "open", "close", "scroll", "click", "switch", "play", "pause", "mute", "unmute", "next", "back", "go", "khol",
        "kholo", "band", "hide", "show", "type", "press", "search", "dikha", "dikhao",
    ]
    static let joiners: Set<String> = ["then", "and", "after", "phir", "fir", "uske", "baad", "also", "aur"]
    /// Words that make a short request a search for something, not one press: "open my recent LinkedIn post" means
    /// finding the profile, its posts and which is newest ("open my portfolio" names its thing, and stays quick). On
    /// the quick model that request went to a stranger's profile and a link on it, and was called done (27 Dec).
    static let lookups: Set<String> = [
        "recent", "latest", "newest", "last", "previous", "earlier", "first", "second", "third", "best", "unread",
        "today", "yesterday", "pichla", "pichli", "naya", "nayi", "aaj", "kal",
    ]

    public static func tier(for request: String) -> TaskTier {
        let words = request.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        guard !words.isEmpty else { return .standard }
        if words.contains(where: { ["solve", "sudoku", "puzzle", "crossword"].contains($0) }) { return .heavy }
        let heavyHits = words.filter { heavyWords.contains($0) }.count
        let steps = words.filter { joiners.contains($0) }.count
        if words.count >= 30 || heavyHits >= 2 || (heavyHits >= 1 && words.count >= 12) || steps >= 3 { return .heavy }
        if words.count <= 7, heavyHits == 0, steps == 0, words.contains(where: { quickVerbs.contains($0) }),
           !words.contains(where: { lookups.contains($0) }) { return .quick }
        return .standard
    }

    /// The task failed in a way a bigger model may fix: it went round in circles or ran out of its budget.
    public static func worthEscalating(_ errorCode: String?) -> Bool {
        ["stuck", "max_turns", "timeout"].contains(errorCode ?? "")
    }

    /// What a stronger model is told when it takes over from one that couldn't finish.
    public static func handover(_ request: String) -> String {
        "A faster model started this task and couldn't finish it: \"\(request)\". Look at the screen first. Part of it "
            + "may already be done; don't repeat finished steps. Do only what's left."
    }
}

/// Murmur Cloud serves several of Sarvam's Token Factory models; each request goes to the one that suits its size, and a
/// task one model can't finish goes to the next up.
public enum CloudRoute {
    /// Fast to strong: what the router steps through. The last two are Provisioned Throughput models: they join the
    /// chain only when Murmur Cloud's own list says it serves them.
    public static let chain = ["gemma4", "glm5.3-flash", "deepseekv4.1-flash-1214", "glm5.3",
                               "deepseekv4-pro", "kimi-k3.1-pro"]

    /// What Murmur Cloud serves for sure, used before its list has been read.
    static let served = ["gemma4", "glm5.3-flash", "deepseekv4.1-flash-1214", "glm5.3"]

    static func ordered(_ available: [String]) -> [String] {
        let have = chain.filter { available.isEmpty ? served.contains($0) : available.contains($0) }
        return have.isEmpty ? served : have
    }

    /// The model for a request of this size. There is no user choice on Murmur Cloud: a normal request gets the
    /// default (GLM 5.3 Flash), a quick one the fastest, a big one the strongest on offer.
    public static func pick(_ tier: TaskTier, available: [String]) -> String {
        let list = ordered(available)
        switch tier {
        case .quick: return list[0]
        case .standard: return list.contains("glm5.3-flash") ? "glm5.3-flash" : list[min(1, list.count - 1)]
        case .heavy: return list[list.count - 1]
        }
    }

    /// The model above `model`, nil when it is the strongest.
    public static func next(after model: String, available: [String]) -> String? {
        let list = ordered(available)
        guard let i = list.firstIndex(of: model), i + 1 < list.count else { return nil }
        return list[i + 1]
    }
}
