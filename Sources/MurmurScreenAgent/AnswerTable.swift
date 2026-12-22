import CoreGraphics
import Foundation

/// A table in an answer. A small one is drawn as a table in the answer box (22 Dec: "compare the top SUVs" showed raw
/// "| SUV | Price |" lines); a wide one is written out as a line per row.
public struct AnswerTable: Equatable, Sendable {
    public struct Cell: Equatable, Sendable {
        public let text: String
        /// Bold in the answer: the better value, which the box tints.
        public let strong: Bool
    }

    public let header: [Cell]
    public let rows: [[Cell]]
    public var columns: Int { header.count }

    /// Few enough columns and rows to be read in a box.
    public var fits: Bool { (2...5).contains(columns) && (1...12).contains(rows.count) }

    /// Every thing compared has the same value in this row: it says little, so it's drawn fainter.
    public func same(_ row: Int) -> Bool {
        let values = rows[row].dropFirst().map { $0.text.lowercased() }
        return values.count >= 2 && Set(values).count == 1
    }

    /// A row in words: "Creta: Price ₹11 lakh · Mileage 17 km/l".
    func line(_ row: [Cell]) -> String {
        let values = zip(header.dropFirst(), row.dropFirst()).compactMap { head, cell -> String? in
            cell.text.isEmpty ? nil : head.text.isEmpty ? cell.text : "\(head.text) \(cell.text)"
        }.joined(separator: " · ")
        let name = row.first?.text ?? ""
        return name.isEmpty ? values : values.isEmpty ? name : "\(name): \(values)"
    }

    // MARK: Reading

    private static func cells(_ line: String) -> [Cell] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|"), !s.hasSuffix("\\|") { s.removeLast() }
        return s.replacingOccurrences(of: "\\|", with: "\u{1}").components(separatedBy: "|").map { part in
            let raw = part.replacingOccurrences(of: "\u{1}", with: "|").replacingOccurrences(of: "<br>", with: ", ")
                .trimmingCharacters(in: .whitespaces)
            return Cell(text: LiveAnswerText.inline(raw), strong: raw.contains("**"))
        }
    }

    private static func isRule(_ line: String) -> Bool {
        line.contains("-") && line.contains("|")
            && line.range(of: #"^\s*\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?\s*$"#, options: .regularExpression) != nil
    }

    /// The first table from line `from` on, and the lines it takes.
    static func first(in lines: [String], from: Int = 0) -> (table: AnswerTable, lines: Range<Int>)? {
        guard lines.count >= 2, from < lines.count - 1 else { return nil }
        for i in from..<(lines.count - 1) where lines[i].contains("|") && isRule(lines[i + 1]) {
            let header = cells(lines[i])
            guard header.count >= 2 else { continue }
            var end = i + 2
            var rows: [[Cell]] = []
            while end < lines.count, lines[end].contains("|") {
                var row = Array(cells(lines[end]).prefix(header.count))
                while row.count < header.count { row.append(Cell(text: "", strong: false)) }
                rows.append(row)
                end += 1
            }
            return (AnswerTable(header: header, rows: rows), i..<end)
        }
        return nil
    }

    /// The answer around its first table: the words before it, the table, the words after it. Nil without one.
    public static func split(_ text: String) -> (before: String, table: AnswerTable, after: String)? {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard let found = first(in: lines), !found.table.rows.isEmpty else { return nil }
        return (lines[..<found.lines.lowerBound].joined(separator: "\n"), found.table,
                lines[found.lines.upperBound...].joined(separator: "\n"))
    }

    /// The text with every table written out as a bullet per row.
    static func written(_ text: String) -> String {
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var from = 0
        while let found = first(in: lines, from: from) {
            let out = [""] + found.table.rows.map { "- " + found.table.line($0) } + [""]
            lines.replaceSubrange(found.lines, with: out)
            from = found.lines.lowerBound + out.count
        }
        return lines.joined(separator: "\n")
    }
}

/// Where the few words beside each mark go: right of it, else left, below or above, whole on the screen and clear of
/// the other marks and words.
public enum MarkPlacement {
    public static func notes(_ marks: [CGRect], sizes: [CGSize], screen: CGRect) -> [CGRect] {
        let area = screen.insetBy(dx: 6, dy: 6)
        var taken: [CGRect] = []
        return zip(marks, sizes).map { mark, size in
            guard size.width > 0 else { return .zero }
            let y = mark.midY - size.height / 2
            var tries = [CGRect(x: mark.maxX + 10, y: y, width: size.width, height: size.height),
                         CGRect(x: mark.minX - 10 - size.width, y: y, width: size.width, height: size.height)]
            for step in 0..<4 {
                let gap = 8 + CGFloat(step) * (size.height + 4)
                tries.append(CGRect(x: mark.minX, y: mark.maxY + gap, width: size.width, height: size.height))
                tries.append(CGRect(x: mark.minX, y: mark.minY - gap - size.height, width: size.width, height: size.height))
            }
            let kept = tries.map { LiveAnswerPlacement.clamp($0, in: area) }
            func clear(_ r: CGRect) -> Bool { !(marks + taken).contains { $0.insetBy(dx: -3, dy: -3).intersects(r) } }
            let place = kept.first(where: clear) ?? kept[2]
            taken.append(place)
            return place
        }
    }
}
