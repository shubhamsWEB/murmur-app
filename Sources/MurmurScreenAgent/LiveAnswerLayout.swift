import Foundation
import StarlingBrain
import StarlingCore
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// The parts of Live's on-screen answers that need no window: how fast an answer types, how long it stays, where its
/// box goes beside what it's about, and which words close it. The boxes themselves are `LiveAnswers` (macOS).
/// Every rect here is in global screen points with the origin at the top left (Quartz, like the drawing layer).
public enum LiveAnswerTiming {
    /// About 45 characters a second, as in the design; a long answer types faster so it never takes more than 6 s.
    public static func charactersPerSecond(_ count: Int) -> Double { max(45, Double(count) / 6) }

    /// Seconds to type all of `count` characters.
    public static func typingTime(_ count: Int) -> Double { Double(count) / charactersPerSecond(count) }

    /// How long it stays once typed: 4 s plus a second for every 15 words, at most 20 s.
    public static func readingTime(words: Int) -> Double { min(20, 4 + Double(words) / 15) }

    /// Characters typed `elapsed` seconds after it started (all of them with Reduce Motion).
    public static func typed(_ count: Int, elapsed: Double, reduceMotion: Bool = false) -> Int {
        if reduceMotion { return count }
        return max(0, min(count, Int((elapsed * charactersPerSecond(count)).rounded(.down))))
    }

    /// The newest characters glow coral, then settle: how many of the typed ones still glow.
    public static let fresh = 3

    /// The time line at the bottom of a box, 1 to 0: full while it types, then it runs down over the reading time.
    public static func timeLeft(elapsed: Double, typing: Double, reading: Double) -> Double {
        if elapsed <= typing { return 1 }
        return max(0, min(1, 1 - (elapsed - typing) / reading))
    }

    public static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).count
    }
}

/// Where a box goes. It sits beside what it's about without covering it, joined to it by a short line and a dot;
/// an answer about nothing on screen sits under the orb.
public struct LiveAnswerPlacement: Equatable {
    public var box: CGRect
    /// The glowing dot: on the edge of the target, facing the box. Nil for a box under the orb.
    public var dot: CGPoint?
    /// Where the line from the dot meets the box.
    public var joint: CGPoint?
    public var side: Side

    public enum Side: String, Equatable { case right, left, below, above, home }

    public init(box: CGRect, dot: CGPoint?, joint: CGPoint?, side: Side) {
        self.box = box
        self.dot = dot
        self.joint = joint
        self.side = side
    }

    /// The gap between a target and its box (the line runs across it), and the margin kept from the screen's edges.
    public static let gap: CGFloat = 56
    public static let margin: CGFloat = 12
    /// Where the line meets a box at the side: level with its first line.
    public static let jointDrop: CGFloat = 21

    /// Place a box of `size` beside `target` (nil: under the orb at `home`, below the boxes already there) on a screen
    /// whose usable area is `screen`, keeping clear of `avoid` (the other boxes, the orb).
    public static func place(size: CGSize, target: CGRect?, home: CGPoint, screen: CGRect, avoid: [CGRect]) -> LiveAnswerPlacement {
        let area = screen.insetBy(dx: margin, dy: margin)
        guard let target else {
            // Under the orb, centred on it; a second one goes under the first.
            var y = home.y
            var box = CGRect(x: home.x - size.width / 2, y: y, width: size.width, height: size.height)
            for _ in 0..<6 {
                guard let hit = avoid.first(where: { $0.intersects(box.insetBy(dx: -4, dy: -4)) }) else { break }
                y = hit.maxY + 12
                box.origin.y = y
            }
            return LiveAnswerPlacement(box: clamp(box, in: area), dot: nil, joint: nil, side: .home)
        }
        let t = target.width < 2 && target.height < 2 ? CGRect(x: target.midX - 1, y: target.midY - 1, width: 2, height: 2) : target
        let point = t.width <= 2 && t.height <= 2  // a point, not an element: the dot sits on it
        let pad: CGFloat = point ? 0 : 8
        let midY = t.midY, midX = t.midX
        var tries: [LiveAnswerPlacement] = []
        // Right of it, the line level with the box's header.
        do {
            let dot = CGPoint(x: t.maxX + pad, y: midY)
            let box = CGRect(x: t.maxX + gap, y: midY - jointDrop, width: size.width, height: size.height)
            tries.append(LiveAnswerPlacement(box: box, dot: dot, joint: CGPoint(x: box.minX, y: midY), side: .right))
        }
        // Left of it.
        do {
            let dot = CGPoint(x: t.minX - pad, y: midY)
            let box = CGRect(x: t.minX - gap - size.width, y: midY - jointDrop, width: size.width, height: size.height)
            tries.append(LiveAnswerPlacement(box: box, dot: dot, joint: CGPoint(x: box.maxX, y: midY), side: .left))
        }
        // Below it, then above it, the line coming down or up to the box's corner.
        do {
            let dot = CGPoint(x: min(t.maxX, t.minX + 40), y: t.maxY + pad)
            let box = CGRect(x: dot.x - 28, y: t.maxY + gap * 0.7, width: size.width, height: size.height)
            tries.append(LiveAnswerPlacement(box: box, dot: dot, joint: CGPoint(x: box.minX + 28, y: box.minY), side: .below))
        }
        do {
            let dot = CGPoint(x: min(t.maxX, t.minX + 40), y: t.minY - pad)
            let box = CGRect(x: dot.x - 28, y: t.minY - gap * 0.7 - size.height, width: size.width, height: size.height)
            tries.append(LiveAnswerPlacement(box: box, dot: dot, joint: CGPoint(x: box.minX + 28, y: box.maxY), side: .above))
        }
        func fits(_ p: LiveAnswerPlacement) -> Bool {
            area.contains(p.box) && !p.box.intersects(t.insetBy(dx: -6, dy: -6))
                && !avoid.contains { $0.intersects(p.box.insetBy(dx: -6, dy: -6)) }
        }
        if let first = tries.first(where: fits) { return first }
        // Another box is in the way: move past it (down, or up for a box above), the line still joining the target.
        for p in tries {
            var q = p
            for _ in 0..<6 {
                guard let hit = avoid.first(where: { $0.intersects(q.box.insetBy(dx: -6, dy: -6)) }) else { break }
                q.box.origin.y = p.side == .above ? hit.minY - 12 - q.box.height : hit.maxY + 12
            }
            q.joint = joint(for: q.box, side: q.side, dot: p.dot ?? CGPoint(x: midX, y: midY))
            if fits(q) { return q }
        }
        // Nothing fits as it is: slide each try onto the screen, and take the first that then covers neither the
        // target nor another box; failing that, the one that covers the least of the target.
        let slid = tries.map { p -> LiveAnswerPlacement in
            var q = p
            q.box = clamp(p.box, in: area)
            q.joint = joint(for: q.box, side: q.side, dot: p.dot ?? CGPoint(x: midX, y: midY))
            return q
        }
        if let ok = slid.first(where: fits) { return ok }
        return slid.min { overlap($0.box, t) < overlap($1.box, t) } ?? slid[0]
    }

    /// `home` for a box of `size` just off the pointer: below and right of it, or on the other side near an edge, so
    /// it's whole on the screen and never under the pointer.
    public static func beside(_ pointer: CGPoint, size: CGSize, screen: CGRect) -> CGPoint {
        let area = screen.insetBy(dx: margin, dy: margin)
        let off: CGFloat = 22
        let left = pointer.x + off + size.width > area.maxX ? pointer.x - off - size.width : pointer.x + off
        let top = pointer.y + off + size.height > area.maxY ? pointer.y - off - size.height : pointer.y + off
        return CGPoint(x: left + size.width / 2, y: top)
    }

    static func clamp(_ r: CGRect, in area: CGRect) -> CGRect {
        var b = r
        if b.width > area.width { b.size.width = area.width }
        if b.height > area.height { b.size.height = area.height }
        b.origin.x = min(max(b.minX, area.minX), area.maxX - b.width)
        b.origin.y = min(max(b.minY, area.minY), area.maxY - b.height)
        return b
    }

    /// Where the line meets a box that was slid along: still on the side facing the target.
    static func joint(for box: CGRect, side: Side, dot: CGPoint) -> CGPoint {
        func clampY(_ y: CGFloat) -> CGFloat { min(max(y, box.minY + 14), box.maxY - 14) }
        func clampX(_ x: CGFloat) -> CGFloat { min(max(x, box.minX + 16), box.maxX - 16) }
        switch side {
        case .right: return CGPoint(x: box.minX, y: clampY(dot.y))
        case .left: return CGPoint(x: box.maxX, y: clampY(dot.y))
        case .below: return CGPoint(x: clampX(dot.x), y: box.minY)
        case .above: return CGPoint(x: clampX(dot.x), y: box.maxY)
        case .home: return CGPoint(x: box.midX, y: box.minY)
        }
    }

    static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        return i.isNull ? 0 : i.width * i.height
    }
}

/// Saying "okay" (or "theek hai", "got it") while answers are on screen closes them.
public enum LiveAnswerWords {
    static let okay: Set<String> = ["ok", "okay", "okey", "k", "got", "it", "theek", "thik", "hai", "accha", "achha",
                                    "acha", "fine", "alright", "right", "thanks", "thank", "you", "cool", "done",
                                    "samajh", "gaya", "gayi", "aa"]

    /// "Okay.", "OK got it", "theek hai", "accha": a short thanks-and-close (at most four words, and one of them an
    /// okay-word, not just "thank you").
    public static func isOkay(_ text: String) -> Bool {
        let said = text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        guard !said.isEmpty, said.count <= 4, said.allSatisfy({ okay.contains($0) }) else { return false }
        return said.contains { ["ok", "okay", "okey", "k", "got", "theek", "thik", "accha", "achha", "acha", "fine",
                                "alright", "samajh"].contains($0) }
    }
}

/// What the orb shows for each moment of a Live session, as in the design: the ring breathes and ripples while you
/// talk, a comet runs round it while Murmur thinks, it fills with light while Murmur works, and it rests while it waits.
public enum LiveOrbLook: String, Equatable, Sendable {
    case resting, listening, thinking, working, speaking, starting

    /// `level` is the microphone (0…1): talking shows as listening even before the transcript arrives.
    public static func look(for phase: LivePhase, level: Float, problem: Bool = false) -> LiveOrbLook {
        switch phase {
        case .starting: return .starting
        case .listening: return level > 0.12 ? .listening : .resting
        case .hearing: return .listening
        case .thinking: return .thinking
        case .working: return .working
        case .speaking: return .speaking
        }
    }

    /// The caption under the orb: your words while you talk and while it thinks, the step while it works (when no
    /// answer is up), the model's words while it speaks; nothing while it waits.
    public static func caption(phase: LivePhase, detail: String, answersShown: Bool) -> String? {
        let d = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        switch phase {
        case .starting: return d.isEmpty ? nil : d
        case .listening: return d.isEmpty || answersShown ? nil : d
        case .hearing, .thinking, .speaking: return d.isEmpty ? nil : d
        case .working: return d.isEmpty || answersShown ? nil : d
        }
    }
}

/// Which of the starling's four moves shows for each moment of a Live session: it breathes and blinks while it waits,
/// leans in with rings under its feet while you talk, looks up at three dots while Murmur thinks or works, and hops
/// with a check mark when a task is done.
public enum MascotClip: String, CaseIterable, Equatable, Sendable {
    case idle = "Idle", listening = "Listening", thinking = "Thinking", done = "Done"

    public static let framesPerSecond: Double = 30
    /// How long one move takes to give way to the next, in seconds.
    public static let change: Double = 0.2

    /// The others go round; this one plays once and stays on its last frame, the check mark.
    public var loops: Bool { self != .done }

    /// `done`: a task just finished (the green state).
    public static func clip(look: LiveOrbLook, done: Bool) -> MascotClip {
        if done { return .done }
        switch look {
        case .listening: return .listening
        case .thinking, .working: return .thinking
        case .resting, .starting, .speaking: return .idle
        }
    }

    /// The frame to show `elapsed` seconds after the move began, of `count`.
    public func frame(at elapsed: Double, of count: Int) -> Int {
        guard count > 0 else { return 0 }
        guard elapsed.isFinite, elapsed < 1e9 else { return loops ? 0 : count - 1 }
        let n = Int((max(0, elapsed) * Self.framesPerSecond).rounded(.down))
        return loops ? n % count : min(n, count - 1)
    }

    /// The frame for someone who asked for less motion: the pose, without the move.
    public func stillFrame(of count: Int) -> Int { loops ? 0 : max(0, count - 1) }

    /// How much of the move that just ended and of the new one show, `elapsed` seconds into the change. The old one
    /// stays whole under the new for the first half, so the bird never goes see-through between two poses.
    public static func blend(at elapsed: Double) -> (old: Double, new: Double) {
        guard elapsed.isFinite, elapsed < change else { return (0, 1) }
        let p = max(0, elapsed) / change
        return (p < 0.5 ? 1 : 2 * (1 - p), p)
    }
}

/// What may be typed on screen: an answer, never the model's thinking, a log line, an error dump or a secret.
public enum LiveAnswerFilter {
    /// `text` cleaned for a box: thinking blocks and log-like lines dropped, keys, tokens, passwords and PINs masked.
    /// Empty when nothing worth showing is left.
    public static func clean(_ text: String) -> String {
        var t = text
        // <think>…</think>, <thinking>…</thinking>, <reasoning>…</reasoning>: the model's own working.
        for tag in ["think", "thinking", "reasoning", "scratchpad", "analysis"] {
            if let re = try? NSRegularExpression(pattern: "<\(tag)>[\\s\\S]*?(</\(tag)>|\\z)", options: [.caseInsensitive]) {
                t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "")
            }
        }
        let kept = t.components(separatedBy: "\n").filter { !isNoise($0) }.map(withoutNarration)
        t = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if ["done", "done.", "answered", "ok", "finished"].contains(t.lowercased()) { return "" }
        return t.isEmpty ? "" : mask(t)
    }

    /// The model talking about its own work ("The user wants…", "I need to…", "Let me…", "First, I'll…") isn't an
    /// answer: those sentences go, the rest of the line stays.
    static func withoutNarration(_ line: String) -> String {
        var out: [String] = []
        var current = ""
        for ch in line {
            current.append(ch)
            if ".!?".contains(ch) {
                out.append(current)
                current = ""
            }
        }
        if !current.isEmpty { out.append(current) }
        let kept = out.filter { !isNarration($0) }
        return kept.joined().trimmingCharacters(in: .whitespaces)
    }

    static func isNarration(_ sentence: String) -> Bool {
        let s = sentence.trimmingCharacters(in: .whitespaces).lowercased()
        let openers = ["the user ", "user wants", "user asked", "user is asking", "the request ", "i need to ", "i should ",
                       "i will ", "i'll now", "i'll first", "i am going to", "i'm going to", "let me ", "let's ",
                       "now i ", "first, i", "first i ", "next, i", "next i ", "then i ", "my plan", "plan:", "step 1:",
                       "i have to ", "i must "]
        return openers.contains { s.hasPrefix($0) }
    }

    /// A line that is the machinery talking, not an answer: "live: …", "command: …", "new agent brain: …", a
    /// timestamped log line, a JSON blob, a stack frame, "Thought: …".
    static func isNoise(_ line: String) -> Bool {
        let l = line.trimmingCharacters(in: .whitespaces)
        if l.isEmpty { return false }
        let lower = l.lowercased()
        let prefixes = ["live:", "command:", "new agent brain:", "brain:", "debug:", "trace:", "log:", "thought:",
                        "thinking:", "reasoning:", "observation:", "scratchpad:", "internal:", "[debug]", "[info]",
                        "[error]", "[warn"]
        if prefixes.contains(where: { lower.hasPrefix($0) }) { return true }
        if l.range(of: #"^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}"#, options: .regularExpression) != nil { return true }
        if (l.hasPrefix("{") && l.hasSuffix("}")) || (l.hasPrefix("[{") && l.hasSuffix("}]")) { return true }
        if l.range(of: #"^(at |#\d+ |\d+\s+\S+\s+0x[0-9a-f]+)"#, options: .regularExpression) != nil,
           l.contains("(") || l.contains("0x") { return true }
        return false
    }

    /// Keys, tokens and passwords never go on screen in a box: masked as "••••".
    static func mask(_ text: String) -> String {
        var t = STRedact.redactProviderText(text)
        t = t.replacingOccurrences(of: STRedact.mark, with: "••••")
        let said = [
            // "password: hunter2", "the API key is sk-…", "token = abc123": the value has a digit or a symbol in it, so
            // "your password is incorrect" stays as it is.
            #"(?i)\b(password|passcode|passwd|pin|otp|one[- ]time code|verification code|api[ _-]?key|secret key|secret|access token|token|cvv)(\s*(?:is|:|=)\s*)((?=[^\s,;]*[\d_!@#$%^&*+=/-])[^\s,;]{3,})"#,
            // "OTP 482913", "PIN 1234", "code: 5521"
            #"(?i)\b(otp|pin|cvv|code)(\s*:?\s*)(\d{3,8})\b"#,
        ]
        for pattern in said {
            if let re = try? NSRegularExpression(pattern: pattern) {
                t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "$1$2••••")
            }
        }
        // A card number (13 to 19 digits, spaces or dashes between): only its last four.
        if let card = try? NSRegularExpression(pattern: #"\b(?:\d[ -]?){9,15}(\d{4})\b"#) {
            t = card.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "•••• $1")
        }
        return t
    }
}

/// An answer as the box types it: plain lines (a heading, "• a bullet", "2. a step", code as it is), no markdown marks
/// and no links.
public enum LiveAnswerText {
    public static func plain(_ text: String) -> String {
        var lines: [String] = []
        for block in AnswerBlock.parse(AnswerTable.written(text)) {
            switch block {
            case .heading(_, let t), .paragraph(let t): lines.append(inline(t))
            case .bullet(let t): lines.append("• " + inline(t))
            case .numbered(let n, let t): lines.append("\(n). " + inline(t))
            case .code(let t): lines.append(t)
            case .rule: continue
            }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `**bold**`, `_it_`, `code` and [text](link): the words only.
    static func inline(_ s: String) -> String {
        var out = s.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
        if let link = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\([^)]*\)"#) {
            out = link.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1")
        }
        return out.trimmingCharacters(in: .whitespaces)
    }
}
