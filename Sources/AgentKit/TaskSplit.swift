import Foundation

/// A big request split into jobs. Reading jobs (the web, the user's memory, calendar, reminders) touch nothing on the
/// screen, so the ones that don't wait on each other run at the same time, each on a fast model. Screen jobs (clicking,
/// typing, an app or page that's open) run one after another: the Mac has one pointer and one keyboard. A strong model
/// plans the split and writes the answer from every job's result.
public struct SplitPlan: Sendable, Equatable {
    public enum Kind: String, Sendable { case read, screen }

    public struct Job: Sendable, Equatable {
        public let id: Int
        public let kind: Kind
        /// The job as a request of its own.
        public let request: String
        /// The jobs whose results it needs first.
        public let after: [Int]

        public init(id: Int, kind: Kind, request: String, after: [Int] = []) {
            self.id = id
            self.kind = kind
            self.request = request
            self.after = after
        }
    }

    public let goal: String
    public let jobs: [Job]
    /// What the user should be looking at when it's done (a comparison page with the differences marked), in a
    /// sentence. Nil: a written answer is all they need.
    public let finish: String?

    public init(goal: String, jobs: [Job], finish: String? = nil) {
        self.goal = goal
        self.jobs = jobs
        self.finish = finish
    }

    /// The most jobs a split may have.
    public static let maxJobs = 6

    /// The planner's JSON, as a plan. Nil when it isn't worth splitting (it said so, one job, or nothing usable):
    /// the request then runs as it always has.
    public static func parse(_ text: String, goal: String) -> SplitPlan? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end,
              let data = String(text[start...end]).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        if let split = object["split"] as? Bool, !split { return nil }
        guard let list = object["jobs"] as? [[String: Any]], list.count >= 2, list.count <= maxJobs else { return nil }
        var jobs: [Job] = []
        var seen: Set<Int> = []
        for item in list {
            guard let id = (item["id"] as? NSNumber)?.intValue, !seen.contains(id),
                  let kindText = item["kind"] as? String, let kind = Kind(rawValue: kindText.lowercased()),
                  let request = (item["do"] as? String ?? item["request"] as? String)?
                      .trimmingCharacters(in: .whitespacesAndNewlines), !request.isEmpty
            else { return nil }
            let after = (item["after"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.intValue }
            // A job waits only on jobs listed before it: no cycles, no jobs that aren't there.
            guard after.allSatisfy({ seen.contains($0) }) else { return nil }
            seen.insert(id)
            jobs.append(Job(id: id, kind: kind, request: request, after: after))
        }
        // All on the screen, in order, is one task: nothing runs at the same time, so splitting only adds steps.
        if jobs.allSatisfy({ $0.kind == .screen }) { return nil }
        let finish = (object["finish"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // "A short written summary of …": that's the answer itself, not something to put on the screen.
        let onlyWords = finish.range(of: #"(?i)^(an? |the )?((short|brief|concise|clear|quick|plain|written),? )*(summary|answer|explanation|reply|overview)\b"#,
                                     options: .regularExpression) != nil
        return SplitPlan(goal: goal, jobs: jobs, finish: finish.isEmpty || onlyWords ? nil : finish)
    }

    /// The jobs in rounds: each round's jobs need only jobs of earlier rounds. In a round the reading jobs run at the
    /// same time and the screen jobs one after another.
    public func waves() -> [[Job]] {
        var done: Set<Int> = []
        var left = jobs
        var out: [[Job]] = []
        while !left.isEmpty {
            let ready = left.filter { $0.after.allSatisfy(done.contains) }
            guard !ready.isEmpty else { break }  // can't happen for a parsed plan
            out.append(ready)
            ready.forEach { done.insert($0.id) }
            left.removeAll { job in ready.contains { $0.id == job.id } }
        }
        return out
    }
}

/// Reading the web without the screen: search results from DuckDuckGo's HTML page, and a page's text.
public enum WebText {
    /// DuckDuckGo's results page (html.duckduckgo.com): each result's title, address and snippet.
    public static func results(fromDuckDuckGo html: String, limit: Int = 6) -> [(title: String, url: String, snippet: String)] {
        var out: [(String, String, String)] = []
        let blocks = html.components(separatedBy: "class=\"result__a\"").dropFirst()
        for block in blocks {
            guard out.count < limit else { break }
            guard let hrefRange = block.range(of: "href=\"") else { continue }
            let afterHref = block[hrefRange.upperBound...]
            guard let hrefEnd = afterHref.firstIndex(of: "\"") else { continue }
            var url = decodeEntities(String(afterHref[..<hrefEnd]))
            // "//duckduckgo.com/l/?uddg=<the address, percent-encoded>&rut=…": the real address.
            if let components = URLComponents(string: url.hasPrefix("//") ? "https:" + url : url),
               let real = components.queryItems?.first(where: { $0.name == "uddg" })?.value {
                url = real
            }
            guard url.hasPrefix("http") else { continue }
            let titleStart = afterHref[hrefEnd...].firstIndex(of: ">").map { afterHref.index(after: $0) }
            let title = titleStart.flatMap { start -> String? in
                afterHref[start...].range(of: "</a>").map { String(afterHref[start..<$0.lowerBound]) }
            } ?? ""
            var snippet = ""
            if let s = block.range(of: "class=\"result__snippet\""), let open = block[s.upperBound...].firstIndex(of: ">") {
                let rest = block[block.index(after: open)...]
                if let close = rest.range(of: "</a>") ?? rest.range(of: "</div>") {
                    snippet = String(rest[..<close.lowerBound])
                }
            }
            out.append((plain(title), url, plain(snippet)))
        }
        return out
    }

    /// A web page's readable text: scripts, styles and tags gone, entities decoded, spaces collapsed, at most `limit`
    /// characters.
    public static func text(fromHTML html: String, limit: Int = 6000) -> String {
        var s = html
        for tag in ["script", "style", "noscript", "svg", "head"] {
            s = s.replacingOccurrences(of: "<\(tag)[^>]*>[\\s\\S]*?</\(tag)>", with: " ",
                                       options: [.regularExpression, .caseInsensitive])
        }
        s = s.replacingOccurrences(of: "<!--[\\s\\S]*?-->", with: " ", options: .regularExpression)
        // Block ends become line breaks so paragraphs and table rows stay apart.
        s = s.replacingOccurrences(of: "<(br|/p|/div|/li|/tr|/h[1-6])[^>]*>", with: "\n",
                                   options: [.regularExpression, .caseInsensitive])
        s = plain(s)
        let lines = s.components(separatedBy: "\n")
            .map { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ") }
            .filter { !$0.isEmpty }
        let joined = lines.joined(separator: "\n")
        return joined.count > limit ? String(joined.prefix(limit)) + "…" : joined
    }

    /// Tags out, entities decoded.
    static func plain(_ html: String) -> String {
        decodeEntities(html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func decodeEntities(_ s: String) -> String {
        var out = s
        for (entity, char) in [("&amp;", "&"), ("&quot;", "\""), ("&#x27;", "'"), ("&#39;", "'"), ("&lt;", "<"),
                               ("&gt;", ">"), ("&nbsp;", " "), ("&rsquo;", "’"), ("&lsquo;", "‘"), ("&ndash;", "–"),
                               ("&mdash;", "—"), ("&hellip;", "…")] {
            out = out.replacingOccurrences(of: entity, with: char)
        }
        // Numeric entities: &#8377; → ₹
        while let r = out.range(of: "&#[0-9]{1,6};", options: .regularExpression) {
            let digits = out[r].dropFirst(2).dropLast()
            let char = Int(digits).flatMap(UnicodeScalar.init).map { String(Character($0)) } ?? ""
            out.replaceSubrange(r, with: char)
        }
        return out
    }
}
