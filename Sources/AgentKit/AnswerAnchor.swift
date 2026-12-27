import Foundation
#if canImport(Vision)
import AppKit
import Vision
#endif

/// Where on the screen an answer comes from: asked for a car's price with its page open, the price on that page. The
/// answer is then typed beside it, with it highlighted. The words on screen are read by the Mac's own text recognition,
/// so nothing leaves the Mac. Nil when the answer isn't visibly on the screen: a wrong highlight is worse than none.
public enum AnswerAnchor {
    /// The part of a line of text on screen the answer is about.
    public struct Hit: Equatable {
        public let line: Int
        public let range: Range<String.Index>
    }

    /// A number as it's written: its digits, what it comes to with its unit ("13.66 lakh" is 1366000), and whether
    /// it says enough by itself to be found by (a price, a percentage, a decimal, four digits or more).
    struct Figure {
        let digits: String
        let value: Double
        let strong: Bool
        let range: Range<String.Index>
    }

    private static let units: [String: Double] = [
        "lakh": 1e5, "lakhs": 1e5, "lac": 1e5, "lacs": 1e5, "crore": 1e7, "crores": 1e7, "cr": 1e7, "k": 1e3,
        "thousand": 1e3, "million": 1e6, "mn": 1e6, "billion": 1e9, "bn": 1e9,
    ]

    private static let figurePattern = try? NSRegularExpression(
        pattern: #"(?:((?:₹|\brs\.?|\binr|\$|€|£|\busd)\s?)|(?<![\w.,]))(\d[\d,]*(?:\.\d+)?)(?:\s?(lakhs?|lacs?|crores?|cr|k|thousand|million|mn|billion|bn)\b|\s?(%))?"#,
        options: [.caseInsensitive])

    static func figures(in text: String) -> [Figure] {
        guard let figurePattern else { return [] }
        return figurePattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let whole = Range(match.range, in: text), let number = Range(match.range(at: 2), in: text) else { return nil }
            let digits = text[number].replacingOccurrences(of: ",", with: "")
            guard let plain = Double(digits) else { return nil }
            let unit = Range(match.range(at: 3), in: text).map { text[$0].lowercased() }
            let marked = match.range(at: 1).location != NSNotFound || unit != nil || match.range(at: 4).location != NSNotFound
            let year = digits.count == 4 && (1900...2100).contains(plain)
            let strong = marked || digits.contains(".") || (digits.count >= 4 && !year)
            return Figure(digits: digits, value: plain * (unit.flatMap { units[$0] } ?? 1), strong: strong, range: whole)
        }
    }

    /// Names and quoted or bold words in the answer: "Rahul Sharma", “Out for delivery”, **Terminal 2**.
    static func phrases(in answer: String) -> [String] {
        var found: [String] = []
        for pattern in [#"[“"]([^”"\n]{4,60})[”"]"#, #"\*\*([^*\n]{4,60})\*\*"#, #"\b([A-Z][\w’'-]+(?: [A-Z][\w’'-]+)+)\b"#] {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: answer, range: NSRange(answer.startIndex..., in: answer)) {
                if let range = Range(match.range(at: 1), in: answer) { found.append(String(answer[range])) }
            }
        }
        return found
    }

    private static let common: Set<String> = [
        "this", "that", "with", "from", "have", "your", "what", "when", "where", "which", "there", "their", "about",
        "will", "would", "could", "should", "here", "they", "then", "than", "into", "also", "only", "some", "tell",
        "show", "please", "murmur", "screen", "page",
    ]

    static func words(_ text: String) -> Set<String> {
        Set(text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            .filter { $0.count >= 4 && !common.contains($0) })
    }

    /// Whether the answer says anything that could be found on screen (else there's no need to read the screen).
    static func worthLooking(_ answer: String, question: String, about: String) -> Bool {
        if about.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2 { return true }
        // A long answer is about many things: no one place on screen is what it's about.
        guard answer.split(whereSeparator: { $0 == " " || $0 == "\n" }).count <= 80 else { return false }
        let asked = Set(figures(in: question).map(\.digits))
        return figures(in: answer).contains { $0.strong && !asked.contains($0.digits) }
            || phrases(in: answer).contains { question.range(of: $0, options: .caseInsensitive) == nil }
    }

    /// The line, and the part of it, that says what the answer says. `about`: the words the model said the answer
    /// comes from, looked for first. Figures already in the question ("XUV 700") don't count.
    public static func best(lines: [String], answer: String, question: String, about: String = "") -> Hit? {
        rank(lines: lines, answer: answer, question: question, about: about)?.hit
    }

    /// The same, and whether another line says it just as well: then there's no telling which is meant, and pointing
    /// at one of them is a guess (a person's name is on a page many times).
    static func rank(lines: [String], answer: String, question: String, about: String = "") -> (hit: Hit, tied: Bool)? {
        let quoted = about.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "“”\"")))
        guard worthLooking(answer, question: question, about: about) else { return nil }
        let asked = Set(figures(in: question).map(\.digits))
        let wanted = figures(in: answer + "\n" + quoted).filter { !asked.contains($0.digits) }
        let names = phrases(in: answer).filter { question.range(of: $0, options: .caseInsensitive) == nil }
        let topic = words(question + " " + answer)

        var top: (score: Double, hit: Hit)?
        var tied = false
        for (index, line) in lines.enumerated() where !line.isEmpty {
            var score = 0.0
            var spans: [Range<String.Index>] = []
            if quoted.count >= 2, let range = line.range(of: quoted, options: [.caseInsensitive, .diacriticInsensitive]) {
                score += 6
                spans.append(range)
            }
            var counted: Set<String> = []
            for figure in figures(in: line) {
                guard let match = wanted.first(where: { $0.digits == figure.digits || same($0.value, figure.value) }) else { continue }
                if counted.insert(match.digits).inserted { score += match.strong ? 3 : 1 }
                if match.strong { spans.append(figure.range) }
            }
            for name in names {
                if let range = line.range(of: name, options: [.caseInsensitive, .diacriticInsensitive]) {
                    score += 3
                    spans.append(range)
                }
            }
            guard score >= 3, let first = spans.map(\.lowerBound).min(), let last = spans.map(\.upperBound).max() else { continue }
            // Among several, the one that talks about what was asked.
            score += min(2, 0.5 * Double(words(line).intersection(topic).count))
            if top.map({ score > $0.score }) ?? true {
                top = (score, Hit(line: index, range: first..<last))
                tied = false
            } else if score == top?.score { tied = true }
        }
        return top.map { ($0.hit, tied) }
    }

    private static func same(_ a: Double, _ b: Double) -> Bool {
        a >= 1000 && b >= 1000 && abs(a - b) < 0.5
    }

    #if canImport(Vision)
    /// Finds the answer in the window you're looking at, in screen points (from the top left of the main screen).
    /// Never asks for Screen Recording: without it, there's no highlight.
    @MainActor
    public static func find(answer: String, question: String, about: String = "") async -> (rect: CGRect, track: ScreenTrack?)? {
        guard worthLooking(answer, question: question, about: about) else { return nil }
        // The thing itself, through Accessibility: exact, and it can be followed as the page moves.
        if let places = await ScreenControl.placesInView() {
            guard let (hit, tied) = rank(lines: places.map(\.text), answer: answer, question: question, about: about), !tied
            else { return nil }
            let track = ScreenControl.track(places[hit.line], range: hit.range)
            guard let rect = track.now() else { return nil }
            return (rect, track)
        }
        guard let rect = await findBySight(answer: answer, question: question, about: about) else { return nil }
        return (rect, nil)
    }

    /// By the words in a picture of the window, for an app that says little through Accessibility.
    @MainActor
    private static func findBySight(answer: String, question: String, about: String) async -> CGRect? {
        guard CGPreflightScreenCaptureAccess(),
              let shot = await ScreenControl.shoot(maxSide: 2600, remember: false) else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> CGRect? in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false  // prices and names as they are
            guard (try? VNImageRequestHandler(cgImage: shot.image).perform([request])) != nil else { return nil }
            let read = (request.results ?? []).compactMap { $0.topCandidates(1).first }
            guard let (hit, tied) = rank(lines: read.map(\.string), answer: answer, question: question, about: about), !tied,
                  let found = try? read[hit.line].boundingBox(for: hit.range) else { return nil }
            let box = found.boundingBox  // 0–1, from the bottom left of the window
            return CGRect(x: shot.frame.minX + box.minX * shot.frame.width,
                          y: shot.frame.minY + (1 - box.maxY) * shot.frame.height,
                          width: box.width * shot.frame.width, height: box.height * shot.frame.height)
        }.value
    }
    #endif
}
