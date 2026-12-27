import Foundation
#if canImport(Vision)
import AppKit
import Vision
#endif

/// A place on the screen to mark, with a few words beside it (global points, top-left origin).
public struct ScreenMark: Equatable, Sendable {
    public let rect: CGRect
    public let note: String
    /// The thing marked, to stay on it as it moves. Nil for words found in a picture of the screen.
    public let track: ScreenTrack?

    public init(rect: CGRect, note: String, track: ScreenTrack? = nil) {
        self.rect = rect
        self.note = note
        self.track = track
    }
}

/// Something on the screen, asked where it is now: nil once it's gone, scrolled out of view, or its app isn't in front.
public final class ScreenTrack: Equatable, @unchecked Sendable {
    private let place: @MainActor () -> CGRect?
    public init(_ place: @escaping @MainActor () -> CGRect?) { self.place = place }
    @MainActor public func now() -> CGRect? { place() }
    public static func == (a: ScreenTrack, b: ScreenTrack) -> Bool { a === b }
}

/// The parts of what's on screen that matter for the task (what differs between two products, the clause that
/// changed, the button to press), found by the words written there. Read by the Mac's own text recognition, so nothing
/// leaves the Mac.
public enum ScreenHighlight {
    public static let most = 8

    /// "5000 mAh = lasts longer", or "2: 5000 mAh = lasts longer" for the second of the windows side by side.
    struct Point: Equatable {
        let words: String
        let note: String
        let window: Int?
    }

    static func parse(_ text: String) -> [Point] {
        // Models also write the line breaks as "⏎" or "\\n".
        let text = text.replacingOccurrences(of: "⏎", with: "\n").replacingOccurrences(of: "\\n", with: "\n")
        var parts = text.split(whereSeparator: \.isNewline).map(String.init)
        if parts.count == 1 { parts = parts[0].split(separator: ";").map(String.init) }
        return parts.compactMap { part -> Point? in
            var s = part.trimmingCharacters(in: .whitespaces)
            if let bullet = s.range(of: #"^[-*•]\s+"#, options: .regularExpression) { s.removeSubrange(bullet) }
            var window: Int?
            if let place = s.range(of: #"^[1-9]:\s+"#, options: .regularExpression) {
                window = Int(String(s[s.startIndex]))
                s.removeSubrange(place)
            }
            var words = s, note = ""
            if let equals = s.range(of: " = ") {
                words = String(s[..<equals.lowerBound])
                note = String(s[equals.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
            words = words.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "“”\"")))
            guard words.count >= 2 else { return nil }
            return Point(words: words, note: String(note.prefix(60)), window: window)
        }.prefix(most).map { $0 }
    }

    /// Letters and numbers only, in lower case: "₹ 1,09,999" and "Rs.1,09,999" differ only in what's around the digits.
    static func bare(_ text: String) -> String {
        String(text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber })
    }

    /// The line that says `words` and the part of it that does; the shortest such line, as that says little else.
    /// `usable`: whether a line may be used (it's in the right window, and not marked already).
    static func find(_ words: String, in lines: [String], usable: (Int) -> Bool = { _ in true })
        -> (line: Int, range: Range<String.Index>)? {
        var best: (line: Int, range: Range<String.Index>, length: Int)?
        for (index, line) in lines.enumerated() where usable(index) {
            guard let range = line.range(of: words, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
            if best.map({ line.count < $0.length }) ?? true { best = (index, range, line.count) }
        }
        if let best { return (best.line, best.range) }
        // Read with other spaces or marks than the model saw: the whole line then.
        let wanted = bare(words)
        guard wanted.count >= 3 else { return nil }
        for (index, line) in lines.enumerated() where usable(index) && bare(line).contains(wanted) {
            if best.map({ line.count < $0.length }) ?? true { best = (index, line.startIndex..<line.endIndex, line.count) }
        }
        return best.map { ($0.line, $0.range) }
    }

    /// What to look for when `words` aren't on one line as they are: the name without its price ("Hyundai Creta" of
    /// "Hyundai Creta Rs. 12.64 Lakh"), each side of "4870 vs 4288 mAh", the start of a sentence that wraps.
    static func shorter(_ words: String) -> [String] {
        var out: [String] = []
        let marked = words.replacingOccurrences(of: #"\s+(?:vs?\.?|v/s|versus)\s+|\s*[,|–—]\s+|\s+(?=(?:Rs\.?|₹|\$|INR)\s?\d)"#, with: "\u{1}",
                                                options: [.regularExpression, .caseInsensitive])
        let parts = marked.split(separator: "\u{1}").map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.count > 1 { out += parts.filter { $0.count >= 3 } }
        let each = words.split(separator: " ")
        if each.count >= 6 {
            for count in stride(from: each.count - 1, through: max(4, each.count / 2), by: -1) {
                out.append(each.prefix(count).joined(separator: " "))
            }
        }
        return out
    }

    /// What the model is told.
    static func summary(marked: [Point], missing: [Point], problem: String? = nil) -> String {
        if let problem { return "Nothing marked: \(problem)." }
        var out = marked.isEmpty ? "Nothing marked." : "Marked on screen: " + marked.map { "“\($0.words)”" }.joined(separator: ", ") + "."
        if !missing.isEmpty {
            out += " Not in view: " + missing.map { "“\($0.words)”" }.joined(separator: ", ")
                + ". Use words exactly as they're written there, or scroll to them first; then call highlight again with every point "
                + "(it replaces the marks)."
        }
        return out
    }

    #if canImport(Vision)
    /// The words in each of these windows as they are on the screen now, top to bottom.
    @MainActor
    static func words(in windows: [CGRect], limit: Int = 1500) async -> [String] {
        guard !windows.isEmpty, let shot = await ScreenControl.shootScreen() else { return [] }
        return await Task.detached(priority: .userInitiated) { () -> [String] in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            guard (try? VNImageRequestHandler(cgImage: shot.image).perform([request])) != nil else { return [] }
            var lines = Array(repeating: [(y: CGFloat, text: String)](), count: windows.count)
            for observation in request.results ?? [] {
                guard let text = observation.topCandidates(1).first?.string else { continue }
                let box = observation.boundingBox
                let middle = CGPoint(x: shot.frame.minX + box.midX * shot.frame.width, y: shot.frame.minY + (1 - box.midY) * shot.frame.height)
                if let window = windows.firstIndex(where: { $0.contains(middle) }) { lines[window].append((middle.y, text)) }
            }
            return lines.map { String($0.sorted { $0.y < $1.y }.map(\.text).joined(separator: "\n").prefix(limit)) }
        }.value
    }

    /// Finds the points on the screen as it is now. `windows`: where the windows side by side are, in order.
    @MainActor
    static func find(_ points: [Point], windows: [CGRect]) async -> (marks: [ScreenMark], said: String) {
        // The things themselves, through Accessibility. Several windows side by side, or an app that says little: by
        // the words in a picture of the screen.
        guard windows.count < 2 || points.allSatisfy({ $0.window == nil }), let places = await ScreenControl.placesInView() else {
            return await findBySight(points, windows: windows)
        }
        var marks: [ScreenMark] = [], marked: [Point] = [], missing: [Point] = [], unclear: [String] = []
        for point in points {
            // Two that say the same are told apart by the note ("Shalina's comment").
            var hit = ScreenOutline.place(point.words, near: point.note, in: places)
            for words in shorter(point.words) where hit.many == 0 { hit = ScreenOutline.place(words, near: point.note, in: places) }
            guard let (place, range) = hit.found else {
                if hit.many > 1 { unclear.append("“\(point.words)” (\(hit.many) places say it)") } else { missing.append(point) }
                continue
            }
            let track = ScreenControl.track(place, range: range)
            guard let rect = track.now() else { missing.append(point); continue }
            marks.append(ScreenMark(rect: rect, note: point.note, track: track))
            marked.append(point)
        }
        var said = summary(marked: marked, missing: missing)
        if !unclear.isEmpty {
            said += " Not marked, as it isn't clear which is meant: " + unclear.joined(separator: ", ")
                + ". Use the thing's number from the latest reading instead of its words, e.g. [34] = why; call highlight again with every point."
        }
        return (marks, said)
    }

    @MainActor
    private static func findBySight(_ points: [Point], windows: [CGRect]) async -> (marks: [ScreenMark], said: String) {
        guard let shot = await ScreenControl.shootScreen() else {
            return ([], summary(marked: [], missing: points, problem: ScreenControl.shotProblem ?? "the screen can't be read"))
        }
        return await Task.detached(priority: .userInitiated) { () -> (marks: [ScreenMark], said: String) in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false  // names and figures as they are
            guard (try? VNImageRequestHandler(cgImage: shot.image).perform([request])) != nil else {
                return ([], summary(marked: [], missing: points, problem: "the screen couldn't be read"))
            }
            let read = (request.results ?? []).compactMap { $0.topCandidates(1).first }
            let lines = read.map(\.string)
            func onScreen(_ box: CGRect) -> CGRect {  // 0–1, from the bottom left of the screen
                CGRect(x: shot.frame.minX + box.minX * shot.frame.width, y: shot.frame.minY + (1 - box.maxY) * shot.frame.height,
                       width: box.width * shot.frame.width, height: box.height * shot.frame.height)
            }
            let rects = read.map { text -> CGRect in
                (try? text.boundingBox(for: text.string.startIndex..<text.string.endIndex)).flatMap { $0 }
                    .map { onScreen($0.boundingBox) } ?? .zero
            }
            var used: Set<Int> = []
            var marks: [ScreenMark] = [], marked: [Point] = [], missing: [Point] = []
            for point in points {
                let area = point.window.flatMap { $0 <= windows.count ? windows[$0 - 1] : nil }
                func free(_ index: Int) -> Bool {
                    !used.contains(index) && (area?.contains(CGPoint(x: rects[index].midX, y: rects[index].midY)) ?? true)
                }
                var hit = find(point.words, in: lines, usable: free)
                for words in shorter(point.words) where hit == nil { hit = find(words, in: lines, usable: free) }
                guard let hit, let found = try? read[hit.line].boundingBox(for: hit.range) else {
                    missing.append(point)
                    continue
                }
                used.insert(hit.line)
                marks.append(ScreenMark(rect: onScreen(found.boundingBox), note: point.note))
                marked.append(point)
            }
            return (marks, summary(marked: marked, missing: missing))
        }.value
    }
    #endif
}
