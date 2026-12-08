import Foundation
#if canImport(AppKit)
import AppKit
#endif

/// A meeting's record turned into what people read elsewhere: the Markdown kept in Documents › Murmur Meetings, a copy
/// for an Obsidian vault (with frontmatter), subtitles (SRT), Word, and rich text for the clipboard. The Markdown and
/// SRT are the Windows app's too, byte for byte.
public enum MeetingExport {
    /// What a translated line shows (Phase 4): the words as said, their translation, or both (the translation under
    /// the words). Lines nobody translated show their words whichever it is.
    public enum Show: String, CaseIterable, Sendable {
        case both, original, translation

        public var display: String {
            switch self {
            case .both: return "Both"
            case .original: return "Original"
            case .translation: return "Translation"
            }
        }

        static let key = "meeting.show"

        /// The choice (Meetings page, meeting panel), kept.
        public static var current: Show {
            get { UserDefaults.standard.string(forKey: key).flatMap(Show.init) ?? .both }
            set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
        }
    }

    // MARK: Markdown

    /// The notes, then the transcript: "**14:05:12 Priya:** …", one line per paragraph. Your title, when you gave one,
    /// is the first heading.
    public static func markdown(_ record: MeetingRecord, timeZone: TimeZone = .current, show: Show = .current) -> String {
        var text = notes(record)
        text += "\n\n## Transcript\n\n"
        text += record.lines.map { line in
            // Both: the translation under the words, in italics.
            var said = line.shown(show)
            if show == .both, let translation = line.translation, !translation.isEmpty {
                said = "\(line.text)\n↳ *\(translation)*"
            }
            return "**\(clock(record.started.addingTimeInterval(line.t), timeZone)) \(record.label(line)):** \(said)"
        }
        .joined(separator: "\n\n")
        text += "\n"
        if let email = record.email {
            text += "\n## Follow-up email\n\n**Subject:** \(email.subject)\n\n\(email.body)\n"
        }
        return text
    }

    /// The notes with your title as their heading (the notes' own heading replaced, or one added).
    public static func notes(_ record: MeetingRecord) -> String {
        var notes = record.renderedNotes().trimmingCharacters(in: .whitespacesAndNewlines)
        if notes.isEmpty { notes = "# Meeting notes" }
        guard let custom = record.customTitle, !custom.isEmpty else { return notes }
        var lines = notes.components(separatedBy: "\n")
        if let heading = lines.firstIndex(where: { $0.hasPrefix("# ") }) {
            lines[heading] = "# " + custom
        } else {
            lines.insert(contentsOf: ["# " + custom, ""], at: 0)
        }
        return lines.joined(separator: "\n")
    }

    /// Its file name in Documents › Murmur Meetings: "2026-11-24 14.30 Teams.md".
    public static func markdownName(_ record: MeetingRecord, timeZone: TimeZone = .current) -> String {
        let what = record.imported.map { ($0 as NSString).deletingPathExtension } ?? record.app ?? "Meeting"
        return safe("\(stamp(record.started, timeZone)) \(what)") + ".md"
    }

    static func clock(_ date: Date, _ timeZone: TimeZone) -> String {
        formatted(date, "HH:mm:ss", timeZone)
    }

    static func stamp(_ date: Date, _ timeZone: TimeZone) -> String {
        formatted(date, "yyyy-MM-dd HH.mm", timeZone)
    }

    static func formatted(_ date: Date, _ format: String, _ timeZone: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = format
        return f.string(from: date)
    }

    /// A name a file can have on Mac and Windows: no slashes, colons or the other characters Windows refuses, at most
    /// 120 characters.
    static func safe(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let cleaned = name.unicodeScalars.map { bad.contains($0) ? "-" : String($0) }.joined()
            .trimmingCharacters(in: CharacterSet(charactersIn: " .").union(.whitespacesAndNewlines))
        return String(cleaned.prefix(120))
    }

    // MARK: A vault (Obsidian)

    /// Its file name in your folder: "2026-11-24 14.30 Pricing review with Acme.md".
    public static func vaultName(_ record: MeetingRecord, timeZone: TimeZone = .current) -> String {
        safe("\(stamp(record.started, timeZone)) \(record.title)") + ".md"
    }

    /// The copy for your folder: YAML frontmatter Obsidian (and most notes apps) read, then the Markdown.
    public static func vault(_ record: MeetingRecord, timeZone: TimeZone = .current) -> String {
        frontmatter(record, timeZone: timeZone) + markdown(record, timeZone: timeZone)
    }

    public static func frontmatter(_ record: MeetingRecord, timeZone: TimeZone = .current) -> String {
        let iso = ISO8601DateFormatter()
        iso.timeZone = timeZone
        iso.formatOptions = [.withInternetDateTime]
        var yaml = "---\n"
        yaml += "title: \(quoted(record.title))\n"
        yaml += "date: \(iso.string(from: record.started))\n"
        if let app = record.app { yaml += "app: \(quoted(app))\n" }
        if let imported = record.imported { yaml += "source: \(quoted(imported))\n" }
        yaml += "duration: \(Int((record.duration / 60).rounded())) min\n"
        let people = record.participants
        if !people.isEmpty { yaml += "participants: [\(people.map(quoted).joined(separator: ", "))]\n" }
        yaml += "tags: [meeting, murmur]\n"
        yaml += "murmur: \(quoted(record.id))\n"
        return yaml + "---\n\n"
    }

    /// A YAML double-quoted string (JSON's escaping is valid YAML).
    static func quoted(_ text: String) -> String {
        guard let data = try? JSONEncoder().encode(text), let json = String(data: data, encoding: .utf8) else {
            return "\"\(text.replacingOccurrences(of: "\"", with: "'"))\""
        }
        return json.replacingOccurrences(of: "\\/", with: "/")
    }

    // MARK: Subtitles

    /// SRT: each line as a subtitle, "Priya: …", timed to the meeting's sound.
    public static func srt(_ record: MeetingRecord, show: Show = .current) -> String {
        var out: [String] = []
        for (index, line) in record.lines.enumerated() {
            let end = max(record.end(of: line), line.t + 0.5)
            let said = line.shown(show).replacingOccurrences(of: "\n↳ ", with: "\n")
            out.append("\(index + 1)\n\(srtTime(line.t)) --> \(srtTime(end))\n\(record.label(line)): \(said)\n")
        }
        return out.joined(separator: "\n")
    }

    static func srtTime(_ seconds: Double) -> String {
        let ms = Int((max(0, seconds) * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }

    // MARK: HTML (rich copy, Word)

    /// The Markdown Murmur writes as simple HTML: headings, lists, to-dos, bold and italic, paragraphs.
    public static func html(_ markdown: String) -> String {
        var out: [String] = []
        var list: String?
        func closeList() {
            if let open = list { out.append("</\(open)>") }
            list = nil
        }
        for raw in markdown.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { closeList(); continue }
            if let level = (1...4).last(where: { line.hasPrefix(String(repeating: "#", count: $0) + " ") }) {
                closeList()
                out.append("<h\(level)>\(inline(String(line.dropFirst(level + 1))))</h\(level)>")
                continue
            }
            var item: (tag: String, text: String)?
            if line.hasPrefix("- [ ] ") || line.hasPrefix("- [x] ") || line.hasPrefix("- [X] ") {
                let done = line.hasPrefix("- [ ] ") ? "☐" : "☑"
                item = ("ul", done + " " + line.dropFirst(6))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                item = ("ul", String(line.dropFirst(2)))
            } else if let dot = line.firstIndex(of: "."), line[..<dot].allSatisfy(\.isNumber), !line[..<dot].isEmpty,
                      line[line.index(after: dot)...].hasPrefix(" ") {
                item = ("ol", String(line[line.index(dot, offsetBy: 2)...]))
            }
            if let item {
                if list != item.tag { closeList(); out.append("<\(item.tag)>"); list = item.tag }
                out.append("<li>\(inline(item.text))</li>")
            } else {
                closeList()
                out.append("<p>\(inline(line))</p>")
            }
        }
        closeList()
        return "<meta charset=\"utf-8\">" + out.joined(separator: "\n")
    }

    /// One line's text: escaped, with **bold** and *italic*.
    static func inline(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        s = s.replacingOccurrences(of: "\\*\\*(.+?)\\*\\*", with: "<b>$1</b>", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?<![\\*\\w])\\*(?!\\s)(.+?)(?<!\\s)\\*(?![\\*\\w])", with: "<i>$1</i>",
                                   options: .regularExpression)
        return s
    }

    #if canImport(AppKit)
    /// The Markdown as rich text (fonts from the HTML), for Word and the clipboard.
    @MainActor
    public static func attributed(_ markdown: String) -> NSAttributedString? {
        let styled = "<style>body{font-family:-apple-system,Helvetica;font-size:12pt}h1{font-size:20pt}"
            + "h2{font-size:15pt}h3{font-size:13pt}</style>" + html(markdown)
        guard let data = styled.data(using: .utf8) else { return nil }
        return NSAttributedString(html: data, options: [.characterEncoding: String.Encoding.utf8.rawValue],
                                  documentAttributes: nil)
    }

    /// A Word document (.docx) of the meeting.
    @MainActor
    public static func word(_ record: MeetingRecord) -> Data? {
        guard let text = attributed(markdown(record)) else { return nil }
        return try? text.data(from: NSRange(location: 0, length: text.length),
                              documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML])
    }

    /// Puts the notes on the clipboard as rich text, HTML and Markdown, so they paste with their headings into Mail,
    /// Notes, Docs or Slack, and as Markdown into a plain editor.
    @MainActor
    public static func copy(_ markdown: String) {
        let board = NSPasteboard.general
        board.clearContents()
        let item = NSPasteboardItem()
        item.setString(html(markdown), forType: .html)
        if let text = attributed(markdown),
           let rtf = try? text.data(from: NSRange(location: 0, length: text.length),
                                    documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]) {
            item.setData(rtf, forType: .rtf)
        }
        item.setString(markdown, forType: .string)
        board.writeObjects([item])
    }
    #endif
}
