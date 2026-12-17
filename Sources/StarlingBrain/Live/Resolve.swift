// Port of starling/live/resolve.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): resolve a spoken target ("the search field", "the second result") to a
// point.
//
// Order, cheapest first:
// 1. the accessibility tree from the client (zero model cost, a few ms);
// 2. a grounding model on the newest frame (configurable: Gemini computer use, any vision model through a provider
//    spec, or a local MLX/LM Studio server through `openai-compatible:` / `lmstudio:`).
//
// The live model never sends raw coordinates it is unsure of: it names the target and this module finds it.
//
// AX candidates are the client's JSON objects (`PyValue` dicts); numbers are read as Python reads them (an int, a
// float or a bool), and a field of another type throws the TypeError the Python raises. A `role` is compared as text.

import Foundation
import StarlingCore

/// Module-level names of starling/live/resolve.py.
public enum STLiveResolve {
    public static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
    public static let buttonRoles: Set<String> = [
        "AXButton", "AXMenuButton", "AXPopUpButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXTab", "AXMenuItem",
    ]
    public static let roleWords: [String: Set<String>] = [
        "field": textRoles, "box": textRoles, "input": textRoles, "textbox": textRoles, "searchbox": textRoles,
        "bar": textRoles, "button": buttonRoles, "link": ["AXLink"], "checkbox": ["AXCheckBox"],
        "tab": ["AXTab", "AXRadioButton"], "menu": ["AXMenuItem", "AXMenuButton", "AXPopUpButton", "AXMenuBarItem"],
    ]
    public static let ordinals: [String: Int] = [
        "first": 1, "1st": 1, "second": 2, "2nd": 2, "third": 3, "3rd": 3, "fourth": 4, "4th": 4, "fifth": 5,
        "5th": 5, "sixth": 6, "6th": 6, "seventh": 7, "eighth": 8, "ninth": 9, "tenth": 10, "last": -1,
    ]
    public static let stop: Set<String> = [
        "the", "a", "an", "on", "in", "of", "to", "at", "for", "please", "that", "this", "it", "one", "item",
        "element", "named", "called", "labeled", "with", "list", "page", "screen", "window", "click", "open", "press",
        "tap",
    ]
    public static let interactive: Set<String> = textRoles.union(buttonRoles).union([
        "AXCell", "AXRow", "AXMenuBarItem", "AXDisclosureTriangle", "AXImage", "AXStaticText",
    ])
    public static let axPollS = 0.25

    /// `re.findall(r"[a-z0-9]+", text.lower())`, a plural "s" dropped from words over three letters (not "ss").
    public static func words(_ text: String) -> [String] {
        var out: [String] = []
        var cur = ""
        for c in STPy.lower(text).unicodeScalars + [" "] {
            if ("a"..."z").contains(c) || ("0"..."9").contains(c) {
                cur.unicodeScalars.append(c)
            } else if !cur.isEmpty {
                if cur.count > 3 && cur.hasSuffix("s") && !cur.hasSuffix("ss") {
                    out.append(String(cur.dropLast()))
                } else {
                    out.append(cur)
                }
                cur = ""
            }
        }
        return out
    }

    /// A number as Python compares it (bool is an int); nil for any other type.
    static func number(_ v: PyValue) -> Double? {
        switch v {
        case .int(let i): return Double(i)
        case .bigInt(let s): return Double(s)
        case .float(let f): return f
        case .bool(let b): return b ? 1 : 0
        default: return nil
        }
    }

    /// A field that is not a number: its type's name.
    struct NotNumber: Error { let t: String }

    static func num(_ c: PyValue, _ key: String, _ fallback: Double) -> Result<Double, NotNumber> {
        guard let v = c.dict?[key] else { return .success(fallback) }
        if let n = number(v) { return .success(n) }
        return .failure(NotNumber(t: v.typeName))
    }

    static func role(_ c: PyValue) -> String { c.dict?["role"]?.pyStr ?? "" }

    /// The words of an AX candidate (title, label, placeholder, id, value).
    public static func candidateText(_ c: PyValue) -> String {
        ["title", "label", "placeholder", "id", "value"].map { k -> String in
            guard let v = c.dict?[k], v.truthy else { return "" }
            return v.pyStr
        }.joined(separator: " ")
    }

    /// "AXButton 'Search'"
    public static func describe(_ c: PyValue) -> String {
        let name = ["title", "label", "placeholder", "id"].lazy.compactMap { k -> String? in
            guard let v = c.dict?[k], v.truthy else { return nil }
            return v.pyStr
        }.first ?? ""
        return STPy.strip("\(role(c)) '\(name)'")
    }

    /// How well `c` matches the target's content words and roles (0..1).
    public static func scoreCandidate(_ targetWords: [String], _ roles: Set<String>?, _ c: PyValue) throws -> Double {
        let cw = Set(words(candidateText(c)))
        var s: Double
        if targetWords.isEmpty {
            s = (roles?.isEmpty == false) ? 0.6 : 0.0
        } else {
            let hit = targetWords.filter { w in
                cw.contains(w) || cw.contains { x in x.count > 2 && (x.hasPrefix(w) || w.hasPrefix(x)) }
            }.count
            s = Double(hit) / Double(targetWords.count)
        }
        let r = role(c)
        if let roles, !roles.isEmpty { s = roles.contains(r) ? s + 0.3 : s * 0.5 }
        if r == "AXStaticText" {
            s *= 0.8
        } else if !interactive.contains(r) {
            s *= 0.6
        }
        for key in ["w", "h"] {
            switch num(c, key, 1) {
            case .success(let v): if v <= 0 { return 0.0 }
            case .failure(let e):
                throw PyException("TypeError", "'<=' not supported between instances of '\(e.t)' and 'int'")
            }
        }
        return min(s, 1.0)
    }

    /// `round(c.get("y", 0) / 8), c.get("x", 0)`: reading order.
    static func readingKey(_ c: PyValue) throws -> (Int, Double) {
        let y: Double, x: Double
        switch num(c, "y", 0) {
        case .success(let v): y = v
        case .failure(let e): throw PyException("TypeError", "unsupported operand type(s) for /: '\(e.t)' and 'int'")
        }
        switch num(c, "x", 0) {
        case .success(let v): x = v
        case .failure(let e): throw PyException("TypeError", "'<' not supported between instances of '\(e.t)' and 'int'")
        }
        return (Int((y / 8).rounded(.toNearestOrEven)), x)
    }

    static func rolesOf(_ toks: [String]) -> Set<String>? {
        var roles: Set<String>?
        for t in toks { if let r = roleWords[t] { roles = (roles ?? []).union(r) } }
        return roles
    }

    /// Best AX candidate for a description, with ordinals ("second result"): its index in `candidates` and its
    /// score. Python's default threshold is 0.5.
    public static func matchAx(_ target: String, _ candidates: [PyValue], threshold: Double = 0.5) throws
        -> (Int, Double)?
    {
        let toks = words(target)
        let ordinal = toks.lazy.compactMap { ordinals[$0] }.first
        let roles = rolesOf(toks)
        let content = toks.filter { !stop.contains($0) && ordinals[$0] == nil && roleWords[$0] == nil }
        var scored: [(Double, Int)] = []
        for (i, c) in candidates.enumerated() {
            let s = try scoreCandidate(content, roles, c)
            if s > 0 { scored.append((s, i)) }
        }
        guard !scored.isEmpty else { return nil }
        let best = scored.map(\.0).max()!
        if best < threshold { return nil }
        guard let ordinal else {
            // Equal matches: what sits in an open menu, popover, sheet or dialog wins (it is on top; the one behind
            // may be covered), then the higher.
            var keys: [(Double, Bool, Double, Int)] = []
            for (s, i) in scored {
                let c = candidates[i]
                let y: Double
                switch num(c, "y", 0) {
                case .success(let v): y = v
                case .failure(let e): throw PyException("TypeError", "bad operand type for unary -: '\(e.t)'")
                }
                keys.append((s, c.dict?["layer"]?.truthy ?? false, -y, i))
            }
            var top = keys[0]
            for k in keys.dropFirst() {
                let greater = k.0 > top.0 || (k.0 == top.0 && ((k.1 && !top.1) || (k.1 == top.1 && k.2 > top.2)))
                if greater { top = k }
            }
            return (top.3, top.0)
        }
        // Ordinals: among good matches, keep the most common role (rows of results rather than the heading that also
        // says "results"), then count in reading order.
        let group = scored.filter { $0.0 >= best - 0.15 }
        var counts: [(String, Int)] = []
        for (_, i) in group {
            let r = role(candidates[i])
            if let k = counts.firstIndex(where: { $0.0 == r }) { counts[k].1 += 1 } else { counts.append((r, 1)) }
        }
        func rank(_ r: String, _ n: Int) -> (Int, Int) { (n, interactive.contains(r) && r != "AXStaticText" ? 1 : 0) }
        var chosen = counts[0]
        for c in counts.dropFirst() where rank(c.0, c.1) > rank(chosen.0, chosen.1) { chosen = c }
        var members: [((Int, Double), Int)] = []
        for (_, i) in group where role(candidates[i]) == chosen.0 {
            members.append((try readingKey(candidates[i]), i))
        }
        // A stable sort, as Python's sorted.
        members = members.enumerated().sorted { a, b in
            a.element.0 != b.element.0 ? a.element.0 < b.element.0 : a.offset < b.offset
        }.map(\.element)
        if members.isEmpty { return nil }
        let i = ordinal == -1 ? members.count - 1 : ordinal - 1
        if i < 0 || i >= members.count { return nil }
        return (members[i].1, best)
    }

    /// Python's `str.splitlines()`.
    public static func splitlines(_ text: String) -> [String] {
        var out: [String] = []
        var cur = String.UnicodeScalarView()
        let s = Array(text.unicodeScalars)
        var i = 0
        let breaks: Set<UInt32> = [0x0a, 0x0d, 0x0b, 0x0c, 0x1c, 0x1d, 0x1e, 0x85, 0x2028, 0x2029]
        while i < s.count {
            let c = s[i]
            if breaks.contains(c.value) {
                out.append(String(cur))
                cur = String.UnicodeScalarView()
                if c == "\r" && i + 1 < s.count && s[i + 1] == "\n" { i += 1 }
            } else {
                cur.append(c)
            }
            i += 1
        }
        if !cur.isEmpty { out.append(String(cur)) }
        return out
    }
}

/// A resolved target.
public struct Found: Equatable, Sendable {
    public var x: Int
    public var y: Int
    public var label: String
    /// "ax" | "ax+choice" | "grounder:<name>"
    public var via: String
    public var ms: Double
    public var score: Double
    public var role: String

    public init(_ x: Int, _ y: Int, _ label: String, _ via: String, _ ms: Double, _ score: Double = 1.0,
                _ role: String = "")
    {
        self.x = x
        self.y = y
        self.label = label
        self.via = via
        self.ms = ms
        self.score = score
        self.role = role
    }

    public func asDict() -> PyValue {
        .dict(["x": .int(x), "y": .int(y), "label": .str(label), "via": .str(via), "ms": .float(STPy.round(ms, 1))])
    }
}

/// A pixel grounder: `name` and `locate(target, frame)` (the Python duck-types it).
public protocol Grounder: AnyObject, Sendable {
    var name: String { get }
    func locate(_ target: String, _ frame: Frame) async throws -> (Int, Int)?
}

/// Ask a vision model for one `click X Y` line on the newest frame.
///
/// Works with `gemini-computer-use:<model>` (native computer-use actions on a 0-999 grid, mapped back to frame pixels
/// by the adapter), any provider that takes images, and local servers (MLX via `mlx_vlm.server` or LM Studio) through
/// `openai-compatible:` / `lmstudio:` specs.
public final class ProviderGrounder: Grounder, @unchecked Sendable {
    public let spec: String
    public let provider: Provider
    public let name: String
    private let lock = NSLock()
    private var counts = (0, 0, 0)

    /// `ProviderGrounder(spec, config)`
    public convenience init(_ spec: String, _ config: Config) throws {
        self.init(spec, provider: try STProviders.getProvider(spec, config))
    }

    public init(_ spec: String, provider: Provider) {
        self.spec = spec
        self.provider = provider
        self.name = spec
    }

    private func count(_ f: (inout (Int, Int, Int)) -> Void) {
        lock.lock()
        f(&counts)
        lock.unlock()
    }

    public var calls: Int { lock.lock(); defer { lock.unlock() }; return counts.0 }
    public var inputTokens: Int { lock.lock(); defer { lock.unlock() }; return counts.1 }
    public var outputTokens: Int { lock.lock(); defer { lock.unlock() }; return counts.2 }

    /// Whether the provider points on the 0-1000 grid, and the messages `locate` sends.
    public func messages(_ target: String, _ frame: Frame) -> (Bool, [Message]) {
        let grid = ((try? STCommands.coordinateSpace(provider.coordinateSpace)) ?? STCommands.PIXELS) == STCommands.NORM1000
        let g = STCommands.GRID
        let units = grid
            ? "on a 0-\(g) grid (0 0 top-left, \(g) \(g) bottom-right)"
            : "in screenshot pixels (the screenshot is \(frame.width)x\(frame.height))"
        let prompt = "Click the center of: \(target).\n"
            + "Reply with exactly one line `click X Y` \(units), or `say \"not found\"` if it is not visible."
        return (grid, [
            Message(role: "system", content: "You are a GUI grounding model. Output one command line only."),
            Message(role: "user", content: prompt),
        ])
    }

    public func locate(_ target: String, _ frame: Frame) async throws -> (Int, Int)? {
        let (grid, msgs) = messages(target, frame)
        var text = ""
        count { $0.0 += 1 }
        for try await chunk in provider.stream(msgs, images: [frame], tools: [], maxTokens: 200) {
            text += chunk.text
        }
        if let t = provider.timing {
            count {
                $0.1 += t.inputTokens ?? 0
                $0.2 += t.outputTokens ?? 0
            }
        }
        for line in STLiveResolve.splitlines(text) {
            var p: Parsed?
            if grid {
                p = STCommands.parseLine(line, width: STCommands.GRID + 1, height: STCommands.GRID + 1)
                if case .command(let c) = p { p = STCommands.gridToFrame(c, frame.width, frame.height) }
            } else {
                p = STCommands.parseLine(line, width: frame.width, height: frame.height)
            }
            if case .command(let c) = p, STCommands.POINTER.contains(c.verb), c.args["x"] != nil {
                let n = { (k: String) -> Int in Int(c.args[k]?.number ?? 0) }
                return (n("x"), n("y"))
            }
        }
        return nil
    }
}

/// What the agent asks of a resolver (the Python duck-types it): `find(target, wait_s=1.5)` and `stats`.
public protocol TargetFinder: AnyObject, Sendable {
    func find(_ target: String, waitS: Double) async throws -> Found?
    /// `dict(resolver.stats)`
    var stats: PyValue { get }
}

extension TargetFinder {
    public func find(_ target: String) async throws -> Found? { try await find(target, waitS: 1.5) }
}

/// Tiers: AX fuzzy match (free, ms) -> a choice question over the numbered AX table (Decisions API, text only) ->
/// pixel grounder on the frame.
public final class Resolver: TargetFinder, @unchecked Sendable {
    /// `ax_query()`: the client's actionable elements, or nil when it cannot answer AX queries.
    public typealias AxQuery = @Sendable () async -> [PyValue]?

    public let axQuery: AxQuery?
    public let elements: ElementStore?
    public let grounder: Grounder?
    public let frame: @Sendable () -> Frame?
    /// a Decider; nil disables the choice tier
    public let chooser: Decider?
    public var maxChoices: Int
    /// AX_POLL_S (the Python tests patch the module constant).
    public var axPollS = STLiveResolve.axPollS
    private let lock = NSLock()
    private var counts = ["ax": 0, "ax_choice": 0, "grounder": 0, "miss": 0]

    public init(_ axQuery: AxQuery?, _ grounder: Grounder?, _ frame: @escaping @Sendable () -> Frame?,
                chooser: Decider? = nil, maxChoices: Int = 40, elements: ElementStore? = nil)
    {
        self.axQuery = axQuery
        self.grounder = grounder
        self.frame = frame
        self.chooser = chooser
        self.maxChoices = maxChoices
        self.elements = elements
    }

    public var stats: PyValue {
        lock.lock(); defer { lock.unlock() }
        return .dict(PyValueDict(["ax", "ax_choice", "grounder", "miss"].map { ($0, .int(counts[$0]!)) }))
    }

    private func bump(_ key: String) { lock.lock(); counts[key]! += 1; lock.unlock() }

    static func found(_ c: PyValue, _ via: String, _ t0: Double, _ score: Double) throws -> Found {
        func key(_ k: String) throws -> PyValue {
            guard let v = c.dict?[k] else { throw PyException("KeyError", STPy.repr(k)) }
            return v
        }
        let (x, w, y, h) = (try key("x"), try key("w"), try key("y"), try key("h"))
        func centre(_ a: PyValue, _ b: PyValue) throws -> Int {
            guard let bn = STLiveResolve.number(b) else {
                throw PyException("TypeError", "unsupported operand type(s) for /: '\(b.typeName)' and 'int'")
            }
            guard let an = STLiveResolve.number(a) else {
                throw PyException("TypeError", "unsupported operand type(s) for +: '\(a.typeName)' and 'float'")
            }
            return Int((an + bn / 2).rounded(.towardZero))
        }
        return Found(try centre(x, w), try centre(y, h), STLiveResolve.describe(c), via,
                     (STDecideBase.perfCounter() - t0) * 1000, score, STLiveResolve.role(c))
    }

    /// The numbered options of the choice question (reading order), and the candidates they name.
    public func choiceOptions(_ cands: [PyValue]) throws -> ([String], [PyValue]) {
        var usable: [PyValue] = []
        for c in cands {
            var ok = true
            for k in ["w", "h"] {
                switch STLiveResolve.num(c, k, 0) {
                case .success(let v): if !(v > 0) { ok = false }
                case .failure(let e):
                    throw PyException("TypeError", "'>' not supported between instances of '\(e.t)' and 'int'")
                }
                if !ok { break }
            }
            if ok { usable.append(c) }
        }
        usable = Array(usable.prefix(maxChoices))
        // Reading order, numbered, so "second" and "below X" are answerable.
        var keyed: [((Int, Double), PyValue)] = []
        for c in usable { keyed.append((try STLiveResolve.readingKey(c), c)) }
        usable = keyed.enumerated().sorted { a, b in
            a.element.0 != b.element.0 ? a.element.0 < b.element.0 : a.offset < b.offset
        }.map(\.element.1)
        var options: [String] = []
        for (i, c) in usable.enumerated() {
            var o = "\(i + 1). \(STLiveResolve.describe(c))"
            if let v = c.dict?["value"], v.truthy { o += " = " + (try Resolver.headRepr(v)) }
            options.append(o)
        }
        options.append("none of these")
        return (options, usable)
    }

    /// `repr(c['value'][:40])`
    static func headRepr(_ v: PyValue) throws -> String {
        switch v {
        case .str(let s): return STPy.repr(STPy.slice(s, 0, 40))
        case .list(let l): return PyValue.list(Array(l.prefix(40))).pyRepr
        case .dict: throw PyException("KeyError", "slice(None, 40, None)")
        default: throw PyException("TypeError", "'\(v.typeName)' object is not subscriptable")
        }
    }

    func choose(_ target: String, _ cands: [PyValue]) async throws -> PyValue? {
        let (options, usable) = try choiceOptions(cands)
        if usable.isEmpty { return nil }
        guard let chooser else { return nil }
        let q = Question(
            name: "target", kind: "choice",
            instructions: "Elements of the app on screen, in reading order (top to bottom). Which one does the user mean by: \(STPy.repr(target))?",
            options: options)
        let answers: [Answer]? = await STLiveAsync.race(timeout: 6) {
            try? await chooser.decide([q], text: "", images: [], state: nil)
        } ?? nil
        guard let a = answers?.first, let choice = a.choice, !choice.isEmpty, choice != "none of these" else {
            return nil
        }
        let p = a.probabilities?.first(where: { $0.0 == choice })?.1 ?? (a.confidence ?? 1.0)
        if p < 0.4 { return nil }
        guard let i = options.firstIndex(of: choice), i < usable.count else { return nil }
        return usable[i]
    }

    /// A matching push wakes a fresh AX query; never act on the pushed coordinates.
    func waitForRetry(_ target: String, _ previous: ElementTable?, _ delay: Double) async throws {
        guard let store = elements else {
            await STLiveAsync.sleep(delay)
            return
        }
        // The table can be truncated or the client may not push one.
        let r: Result<Void, Error>? = await STLiveAsync.race(timeout: delay) {
            var previous = previous
            while true {
                guard let table = try? await store.nextTable(previous) else { return .success(()) }
                let values = table.elements.map { STProvidersPyjson.from(.object($0.1)) }
                do {
                    if try STLiveResolve.matchAx(target, values) != nil { return .success(()) }
                } catch {
                    return .failure(error)
                }
                previous = table
            }
        }
        if case .failure(let e) = r { throw e }
    }

    /// AX first (retrying briefly: the element may be about to appear), then the grounder.
    public func find(_ target: String, waitS: Double = 1.5) async throws -> Found? {
        let t0 = STDecideBase.perfCounter()
        let deadline = t0 + waitS
        var cands: [PyValue]?
        if let axQuery {
            while true {
                // A table can arrive while the client is answering ax.query.
                let previous = elements?.latest
                cands = await axQuery()
                guard let cs = cands else { break }  // client cannot answer AX queries
                if let (i, s) = try STLiveResolve.matchAx(target, cs) {
                    bump("ax")
                    return try Resolver.found(cs[i], "ax", t0, s)
                }
                let remaining = deadline - STDecideBase.perfCounter()
                if remaining <= 0 { break }
                try await waitForRetry(target, previous, min(axPollS, remaining))
                try Task.checkCancellation()  // asyncio's CancelledError ends the lookup
            }
        }
        if let cs = cands, !cs.isEmpty, chooser != nil, let c = try await choose(target, cs) {
            bump("ax_choice")
            return try Resolver.found(c, "ax+choice", t0, 0.8)
        }
        if let grounder, let frame = frame() {
            let pt: (Int, Int)?? = await STLiveAsync.race(timeout: 15) { (try? await grounder.locate(target, frame)) ?? nil }
            if let p = pt ?? nil {
                bump("grounder")
                return Found(p.0, p.1, target, "grounder:\(grounder.name)", (STDecideBase.perfCounter() - t0) * 1000,
                             0.7)
            }
        }
        bump("miss")
        return nil
    }
}
