import Foundation

/// What a finished task taught Murmur about the user's own pages, worked out from the words and the browser alone (no
/// model): "open my LinkedIn profile and get the portfolio link from there" opened linkedin.com/in/… and then
/// shubhamsweb.netlify.app, so the user's LinkedIn is the first and their portfolio the second. Kept as learned facts
/// (CommandMemory.learn), so the next "open my portfolio" knows where it is, in any later command or Live session.
///
/// Only what's clear: a page has to be new in the browser since the task began, a site's own name ("my LinkedIn")
/// has to match the page's site and point at a profile, and "portfolio", "website" or "blog" has to come down to
/// exactly one new page that isn't a big platform, search or mail. Anything else teaches nothing.
public enum TaskMemory {
    public struct Page: Equatable, Sendable {
        public let title: String
        public let url: String
        public init(title: String, url: String) {
            self.title = title
            self.url = url
        }
    }

    public struct Learned: Equatable, Sendable {
        /// The fact's subject ("my portfolio"): the same subject again replaces it.
        public let subject: String
        /// As the model and the Memory page read it: "The user's portfolio: https://…".
        public let fact: String
    }

    /// The pages in BrowserControl.tabs' text: "1. Title — https://…  (current)" and, for other windows, "- Title — …".
    public static func pages(fromTabList text: String) -> [Page] {
        text.split(separator: "\n").compactMap { raw in
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasSuffix("(current)") { line = String(line.dropLast("(current)".count)).trimmingCharacters(in: .whitespaces) }
            guard let dash = line.range(of: " — ", options: .backwards) else { return nil }
            let url = String(line[dash.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard url.hasPrefix("http://") || url.hasPrefix("https://") else { return nil }
            var title = String(line[..<dash.lowerBound])
            if let marker = title.range(of: #"^(\d+\.|-)\s+"#, options: .regularExpression) { title.removeSubrange(marker) }
            return Page(title: title.trimmingCharacters(in: .whitespaces), url: url)
        }
    }

    /// Sites a "my <name>" can point at, with the part of the address that marks a person's own page there.
    static let platforms: [(words: [String], label: String, hosts: [String], profile: String?)] = [
        (["linkedin"], "LinkedIn profile", ["linkedin.com"], "/in/"),
        (["github"], "GitHub", ["github.com"], nil),
        (["twitter", "x profile", "x account"], "X (Twitter) profile", ["x.com", "twitter.com"], nil),
        (["instagram"], "Instagram", ["instagram.com"], nil),
        (["youtube channel", "youtube"], "YouTube channel", ["youtube.com"], nil),
        (["medium"], "Medium", ["medium.com"], nil),
        (["behance"], "Behance", ["behance.net"], nil),
        (["dribbble"], "Dribbble", ["dribbble.com"], nil),
        (["leetcode"], "LeetCode profile", ["leetcode.com"], nil),
        (["stack overflow", "stackoverflow"], "Stack Overflow profile", ["stackoverflow.com"], nil),
    ]

    /// Never the user's own site: big platforms, search, mail and AI chats.
    static let notOwn = ["linkedin.com", "github.com", "x.com", "twitter.com", "instagram.com", "facebook.com",
                         "youtube.com", "medium.com", "behance.net", "dribbble.com", "google.com", "google.co.in",
                         "bing.com", "duckduckgo.com", "yahoo.com", "gmail.com", "mail.google.com", "outlook.com",
                         "outlook.live.com", "office.com", "chatgpt.com", "claude.ai", "reddit.com", "wikipedia.org",
                         "amazon.in", "amazon.com", "flipkart.com", "netflix.com", "lnkd.in", "t.co", "bit.ly"]

    /// Words for the user's own site. "portfolio" counts even as "the portfolio link" when the request is about the
    /// user's things ("my …" in it); the others need "my" right before them.
    static let ownSites: [(words: [String], label: String, loose: Bool)] = [
        (["portfolio"], "portfolio", true),
        (["personal website", "personal site", "website", "homepage", "home page"], "website", false),
        (["blog"], "blog", false),
    ]

    /// What this task taught, from what was asked and the browser's pages before and after.
    public static func learned(said: String, before: [Page], after: [Page]) -> [Learned] {
        // A request the Live model wrote says "the user's portfolio" where the user said "my portfolio".
        let words = (" " + said.lowercased().replacingOccurrences(of: #"[^a-z0-9' ]+"#, with: " ", options: .regularExpression) + " ")
            .replacingOccurrences(of: " the user's ", with: " my ").replacingOccurrences(of: " user's ", with: " my ")
            .replacingOccurrences(of: " their ", with: " my ")
        let mine = words.contains(" my ")
        guard mine else { return [] }
        let seen = Set(before.map { key($0.url) })
        var fresh: [Page] = []
        for page in after where !seen.contains(key(page.url)) && !fresh.contains(where: { key($0.url) == key(page.url) }) {
            fresh.append(page)
        }
        guard !fresh.isEmpty else { return [] }
        var out: [Learned] = []
        for site in platforms {
            guard let word = site.words.first(where: { words.contains(" my \($0) ") || words.contains(" my own \($0) ") })
            else { continue }
            _ = word
            let hits = fresh.filter { page in
                guard let host = host(page.url), site.hosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return false }
                let path = URL(string: page.url)?.path ?? ""
                if let profile = site.profile { return path.hasPrefix(profile) }
                return path.split(separator: "/").count >= 1 && !["/feed", "/search", "/home", "/explore"].contains(where: path.hasPrefix)
            }
            if hits.count == 1 { out.append(Learned(subject: "my \(site.label.lowercased())", fact: "The user's \(site.label): \(clean(hits[0].url))")) }
        }
        let own = fresh.filter { page in
            guard let host = host(page.url) else { return false }
            return !notOwn.contains(where: { host == $0 || host.hasSuffix("." + $0) })
        }
        if own.count == 1 {
            for site in ownSites {
                let asked = site.words.contains { w in
                    words.contains(" my \(w) ") || words.contains(" my own \(w) ") || (site.loose && words.contains(" \(w) "))
                }
                if asked {
                    out.append(Learned(subject: "my \(site.label)", fact: "The user's \(site.label): \(clean(own[0].url))"))
                    break
                }
            }
        }
        return out
    }

    /// The address as kept: no query or fragment (tracking, session ids), no trailing slash on a path.
    static func clean(_ url: String) -> String {
        guard var parts = URLComponents(string: url) else { return url }
        parts.query = nil
        parts.fragment = nil
        var text = parts.string ?? url
        if text.hasSuffix("/"), (parts.path.count > 1) { text.removeLast() }
        return text
    }

    static func key(_ url: String) -> String {
        clean(url).lowercased().replacingOccurrences(of: #"/$"#, with: "", options: .regularExpression)
    }

    static func host(_ url: String) -> String? {
        URL(string: url)?.host?.lowercased().replacingOccurrences(of: #"^www\."#, with: "", options: .regularExpression)
    }
}
