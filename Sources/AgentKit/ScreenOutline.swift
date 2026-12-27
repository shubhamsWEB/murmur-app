// What's on screen, as one list in reading order: the words and the things to press together, every one of them.
//
// Until 27 Dec the model got two lists, the words and the buttons, and a button's name was listed once however many
// there were ("pages repeat the same link many times"). Under a post with four comments it was told of one "Reply",
// and not whose: asked to answer Shalina it pressed whichever came first, and told that was the wrong one it had no
// way to find the right one, which it had never been shown. Here every control has its own number and its place among
// the words, and one whose name repeats says what it belongs to.
//
// Pure: the elements come through closures, so the same code runs on a Mac's Accessibility tree and in tests.

import Foundation

public enum ScreenOutline {
    /// One element, as asked of it once.
    public struct Info: Sendable {
        public var role: String
        public var subrole: String?
        /// Its title, description or placeholder; for a link or a button without one, the words inside it.
        public var name: String?
        /// The text of a text, what's in a field.
        public var value: String?
        /// "on", "off": a switch, a checkbox, a button that stays pressed (Like).
        public var state: String?
        public var frame: CGRect?

        public init(role: String, subrole: String? = nil, name: String? = nil, value: String? = nil, state: String? = nil,
                    frame: CGRect? = nil) {
            self.role = role
            self.subrole = subrole
            self.name = name
            self.value = value
            self.state = state
            self.frame = frame
        }
    }

    /// Something to press or type into.
    public struct Control<Node> {
        /// Its number in what the model sees, from 1 (every control has one, shown or not).
        public let number: Int
        public let kind: String
        public let label: String
        public let state: String?
        /// What it belongs to ("Shalina Bhargava · Great work! Have plenty…"), when others share its name.
        public internal(set) var of: String?
        public let inView: Bool
        /// Inside a web page, not the browser around it.
        public let inPage: Bool
        public let node: Node

        public var editable: Bool { ScreenOutline.editableKinds.contains(kind) }
        /// `button "Reply" of: Shalina Bhargava · Great work!`
        public var described: String {
            kind + (label.isEmpty ? "" : " \"\(label)\"") + (state.map { " (\($0))" } ?? "") + (of.map { " of: \($0)" } ?? "")
        }
    }

    /// Something on screen that says something: words, a heading, a control's name. For pointing at it.
    public struct Place<Node> {
        public let text: String
        /// The control's number, when it is one.
        public let number: Int?
        /// The words around it: whose it is, for telling two that say the same apart.
        public let around: String
        public let inPage: Bool
        public let node: Node
    }

    public struct Outline<Node> {
        public let controls: [Control<Node>]
        /// What says something and is in view, in reading order.
        public let places: [Place<Node>]
        /// The list, as the model reads it.
        public let text: String
        /// Characters of words (not controls) in view.
        public let wordsInView: Int
        /// Everything was read (no time or size limit was met).
        public let complete: Bool
    }

    public static let kinds: [String: String] = [
        "AXButton": "button", "AXLink": "link", "AXTextField": "text field", "AXTextArea": "text area",
        "AXComboBox": "combo box", "AXCheckBox": "checkbox", "AXRadioButton": "radio", "AXMenuItem": "menu item",
        "AXMenuButton": "menu button", "AXPopUpButton": "pop-up", "AXTab": "tab", "AXSlider": "slider",
        "AXDisclosureTriangle": "disclosure", "AXRow": "row", "AXCell": "cell",
    ]
    /// Comes before the list in what the model reads.
    static let header = "The window, in reading order ([n]: something to press or type into; “of:” says what it belongs to):"

    static let editableKinds: Set<String> = ["text field", "text area", "combo box", "search field"]
    /// Their children are their name, not more to list.
    static let whole: Set<String> = ["AXLink", "AXButton", "AXMenuButton", "AXPopUpButton", "AXTextField", "AXTextArea",
                                     "AXComboBox", "AXCheckBox", "AXRadioButton", "AXSlider"]

    private enum Kind { case text, heading, control(Int) }
    private enum Step<Node> { case visit(Node, container: Int, clip: CGRect?, within: String?, page: Bool), close(Int) }
    private struct Record { let kind: Kind; let text: String; let container: Int; let inView: Bool; let at: Int }

    /// Reads from `root` down. `view`: what of the window can be seen. `hurry`: time is short, parts out of view are
    /// passed over; `stop`: time is up. `budget`: characters of the list (what's in view comes first).
    public static func read<Node>(_ root: Node, view: CGRect?, budget: Int = 14_000, maxNodes: Int = 12_000,
                                  onlyInView: Bool = false, hurry: () -> Bool = { false }, stop: () -> Bool = { false },
                                  info: (Node) -> Info, children: (Node) -> [Node]) -> Outline<Node> {
        var records: [Record] = []
        var controls: [Control<Node>] = []
        var nodes: [(node: Node, inPage: Bool)] = []   // of each record
        // Containers, in the order they were opened: the parent, and which records are inside (first, one past last).
        var parents: [Int] = [-1]
        var ranges: [(from: Int, to: Int)] = [(0, 0)]
        var stack: [Step<Node>] = [.visit(root, container: 0, clip: view, within: nil, page: false)]
        var visited = 0
        var complete = true
        while let step = stack.popLast() {
            guard case .visit(let node, let container, let clip, let within, let page) = step else {
                if case .close(let id) = step { ranges[id].to = records.count }
                continue
            }
            visited += 1
            if visited > maxNodes || (visited % 25 == 0 && stop()) { complete = false; continue }
            let it = info(node)
            let box = it.frame
            // One pixel or less: there for a screen reader, or put away. Its children may still be real.
            let tiny = box.map { $0.width <= 1 || $0.height <= 1 } ?? false
            let inView = !tiny && (box.map { b in clip.map { $0.intersects(b) } ?? true } ?? true)
            func add(_ kind: Kind, _ text: String) {
                records.append(Record(kind: kind, text: text, container: container, inView: inView, at: nodes.count))
                nodes.append((node, page))
            }

            if it.role == "AXStaticText" {
                guard !tiny, let words = clean(it.value ?? it.name, 1200), !words.isEmpty else { continue }
                if let within, folded(within).contains(folded(words)) { continue }   // already in its row's name
                if case .text? = records.last?.kind, records.last?.text == words { continue }
                add(.text, words)
                continue
            }
            let kind = it.subrole == "AXSearchField" ? "search field" : kinds[it.role]
            var inside = within
            if let kind, !tiny {
                let label = clean(it.name, 110) ?? ""
                let editable = editableKinds.contains(kind)
                if !label.isEmpty || editable {
                    // A picture and its title that are one link, side by side: once.
                    var again = false
                    if kind == "link", case .control(let last)? = records.last?.kind,
                       controls[last].kind == "link", controls[last].label == label { again = true }
                    if !again {
                        var state = it.state
                        if editable { state = clean(it.value, 300).map { "has: \($0)" } ?? "empty" }
                        controls.append(Control(number: controls.count + 1, kind: kind, label: label, state: state, of: nil,
                                                inView: inView, inPage: page, node: node))
                        add(.control(controls.count - 1), label)
                    }
                    inside = label
                }
                if whole.contains(it.role) { continue }
            } else if it.role == "AXHeading", !tiny, let words = clean(it.name, 200), !words.isEmpty {
                add(.heading, words)
                inside = words
            } else if it.role == "AXImage" {
                if !tiny, let words = clean(it.name, 160), words.count >= 3 { add(.text, "[image: \(words)]") }
            } else if kind == nil, it.role != "AXWindow", it.role != "AXWebArea", !tiny,
                      let words = clean(it.name, 300), words.count >= 3 {
                add(.text, words)
                inside = words
            }
            // Out of view, and either not wanted or no time for it.
            if !inView, !tiny, box != nil, onlyInView || hurry() {
                if !onlyInView { complete = false }
                continue
            }
            let below = children(node)
            guard !below.isEmpty else { continue }
            parents.append(container)
            ranges.append((records.count, records.count))
            let id = parents.count - 1
            var clipBelow = clip
            if it.role == "AXScrollArea", let box, box.width > 1, box.height > 1 { clipBelow = clip?.intersection(box) ?? box }
            stack.append(.close(id))
            let pageBelow = page || it.role == "AXWebArea"
            for child in below.reversed() {
                stack.append(.visit(child, container: id, clip: clipBelow, within: inside, page: pageBelow))
            }
        }
        ranges[0].to = records.count

        name(&controls, records: records, parents: parents, ranges: ranges)
        let words = records.reduce(0) { total, record in
            if case .control = record.kind { return total }
            return total + (record.inView ? record.text.count + 1 : 0)
        }
        let places = records.indices.compactMap { index -> Place<Node>? in
            let record = records[index]
            guard record.inView, !record.text.isEmpty else { return nil }
            var number: Int?
            var around = ""
            if case .control(let c) = record.kind { number = controls[c].number; around = controls[c].of ?? "" }
            if around.isEmpty {
                around = records[max(0, index - 4)...min(records.count - 1, index + 2)].map { String($0.text.prefix(80)) }
                    .joined(separator: " ")
            }
            return Place(text: record.text, number: number, around: around, inPage: nodes[record.at].inPage, node: nodes[record.at].node)
        }
        return Outline(controls: controls, places: places, text: written(records, controls, budget: budget, onlyInView: onlyInView),
                       wordsInView: words, complete: complete)
    }

    /// Says what each control whose name repeats belongs to: the words that come with it and with no other of its
    /// name. That's the biggest part of the page around it that holds only this one; when that's just a row of
    /// buttons, the words before it in the part around that, back to the one before.
    private static func name<Node>(_ controls: inout [Control<Node>], records: [Record], parents: [Int],
                                   ranges: [(from: Int, to: Int)]) {
        var at: [String: [Int]] = [:]   // kind and name → the records, in order
        for (index, record) in records.enumerated() {
            if case .control(let c) = record.kind { at[key(controls[c]), default: []].append(index) }
        }
        let common = Set(at.filter { $0.value.count > 1 }.keys)
        func says(_ index: Int) -> String? {
            let record = records[index]
            if case .control(let c) = record.kind {
                // A name that's a link says whose it is; a button never does.
                guard controls[c].kind == "link" || controls[c].kind == "row" || controls[c].kind == "cell" else { return nil }
            }
            let letters = record.text.filter { $0.isLetter || $0.isNumber }.count
            return letters >= 4 ? record.text : nil
        }
        // The first (a name, a title) and the longest of the rest (what it says): enough to tell it apart by.
        func words(_ range: Range<Int>) -> String? {
            var first: String?
            var longest = ""
            for index in range.prefix(80) {
                guard let text = says(index) else { continue }
                if first == nil { first = text } else if text != first, text.count > longest.count { longest = text }
            }
            guard let first else { return nil }
            func short(_ text: String) -> String { text.count > 48 ? String(text.prefix(46)) + "…" : text }
            return short(first) + (longest.isEmpty ? "" : " · " + short(longest))
        }
        for name in common {
            let places = at[name]!
            // The same link in many places leads to the same place, as far as anyone can tell: its name is enough.
            for (order, index) in places.enumerated() {
                guard case .control(let c) = records[index].kind, controls[c].kind != "link" else { continue }
                let before = order > 0 ? places[order - 1] : -1
                let after = order + 1 < places.count ? places[order + 1] : Int.max
                var container = records[index].container
                var own: Int?
                while container > 0 {
                    let range = ranges[container]
                    if before >= range.from || after < range.to { break }
                    own = container
                    container = parents[container]
                }
                if let own, let said = words(ranges[own].from..<ranges[own].to) { controls[c].of = said; continue }
                while container >= 0 {
                    let from = max(ranges[container].from, before + 1)
                    if from < index, let said = words(from..<index) { controls[c].of = said; break }
                    container = parents[container]
                }
                guard controls[c].of == nil, order > 0 else { continue }
                // No words between it and the one before: the button that sends what's in a box, right after the box.
                let box = (before + 1..<index).reversed().first { place in
                    if case .control(let b) = records[place].kind { return controls[b].editable } else { return false }
                }
                if let box, case .control(let b) = records[box].kind {
                    controls[c].of = "the \(controls[b].kind) [\(controls[b].number)] just before it"
                } else if case .control(let p) = records[before].kind {
                    controls[c].of = controls[p].of
                }
            }
        }
    }

    private static func key<Node>(_ control: Control<Node>) -> String { control.kind + "\u{1}" + folded(control.label) }

    static func line<Node>(_ control: Control<Node>) -> String { "[\(control.number)] \(control.described)" }

    private static func written<Node>(_ records: [Record], _ controls: [Control<Node>], budget: Int, onlyInView: Bool) -> String {
        let lines = records.map { record -> String in
            switch record.kind {
            case .text: return record.text
            case .heading: return "# " + record.text
            case .control(let c): return line(controls[c])
            }
        }
        var shown = [Bool](repeating: false, count: lines.count)
        var left = budget
        func take(_ index: Int) -> Bool {
            guard !shown[index] else { return true }
            guard left >= lines[index].count + 1 else { return false }
            shown[index] = true
            left -= lines[index].count + 1
            return true
        }
        for index in records.indices where records[index].inView { if !take(index) { break } }
        if !onlyInView, let first = records.firstIndex(where: \.inView), let last = records.lastIndex(where: \.inView) {
            // What comes next matters more than what's gone by: two lines on for each line back.
            var down = first, up = first - 1
            _ = last
            var going = true
            while going, down < records.count || up >= 0 {
                going = false
                for _ in 0..<2 where down < records.count { if take(down) { down += 1; going = true } }
                if up >= 0, take(up) { up -= 1; going = true }
            }
        } else if !onlyInView {
            for index in records.indices { if !take(index) { break } }
        }
        var out: [String] = []
        var inView = true
        var skipped = false
        for index in records.indices {
            guard shown[index] else { skipped = true; continue }
            if skipped { out.append("…"); skipped = false }
            if records[index].inView != inView {
                inView = records[index].inView
                out.append(inView ? "(in view:)" : "(out of view, scrolled away:)")
            }
            out.append(lines[index])
        }
        if skipped { out.append("…") }
        return out.joined(separator: "\n")
    }

    // MARK: Which one is meant

    public enum Pick<Node> {
        case one(Control<Node>)
        /// More than one fits: none is pressed, the model chooses by number.
        case several([Control<Node>])
        case none
    }

    /// The control that `words` name, among those `eligible`. `near`: words close to it (a person's name, a title).
    /// The words may also describe it: "Reply under Shalina Bhargava's comment".
    public static func pick<Node>(_ words: String, near: String = "", in controls: [Control<Node>],
                                  eligible: (Control<Node>) -> Bool = { _ in true }) -> Pick<Node> {
        let want = folded(words)
        guard !want.isEmpty else { return .none }
        // On a web page, the page's own things before the browser's around it.
        let fitting = controls.filter { eligible($0) && !$0.label.isEmpty }
        let onPage = fitting.filter(\.inPage)
        if !onPage.isEmpty, onPage.count < fitting.count {
            let found = pick(words, near: near, in: onPage)
            if case .none = found {} else { return found }
        }
        let pool = fitting
        var best = 0
        var hits: [Control<Node>] = []
        for control in pool {
            let score = LabelMatch.score(folded(control.label), want)
            if score > best { best = score; hits = [] }
            if score == best, score > 0 { hits.append(control) }
        }
        let said = Set(tokens(near.isEmpty ? words : near))
        // How many of the said words are in what a control belongs to (or, given `near`, in its own name too).
        func fits(_ control: Control<Node>) -> Int {
            var around = Set(tokens(control.of ?? ""))
            if !near.isEmpty { around.formUnion(tokens(control.label)) }
            return said.intersection(around).count
        }
        func closest(_ list: [Control<Node>]) -> [Control<Node>] {
            let top = list.map(fits).max() ?? 0
            return top == 0 ? list : list.filter { fits($0) == top }
        }
        // A description: the control's own name is one of the words, and what it belongs to is among the rest.
        if near.isEmpty, best < 3 {
            let named = pool.filter { control in
                let label = tokens(control.label)
                return !label.isEmpty && label.count <= 4 && Set(label).isSubset(of: said) && fits(control) > 0
            }
            let close = closest(named)
            if close.count == 1 { return .one(close[0]) }
            if close.count > 1 { return .several(close) }
        }
        guard !hits.isEmpty else { return .none }
        if hits.count > 1 { hits = closest(hits) }
        if hits.count == 1 { return .one(hits[0]) }
        // The same link twice goes to one place: the one in view.
        if hits.allSatisfy({ $0.kind == "link" && folded($0.label) == folded(hits[0].label) }) {
            return .one(hits.first(where: \.inView) ?? hits[0])
        }
        return .several(hits)
    }

    /// The one place on screen that says `words` ("[34]": the control of that number), and the part of its text that
    /// does. Nil when nothing does, and `many` when several do and `near` doesn't tell them apart: a mark on the wrong
    /// one is worse than none.
    public static func place<Node>(_ words: String, near: String = "", in places: [Place<Node>])
        -> (found: (place: Place<Node>, range: Range<String.Index>)?, many: Int) {
        let asked = words.trimmingCharacters(in: .whitespacesAndNewlines)
        if let number = asked.wholeMatch(of: #/\[?(\d{1,4})\]/#).flatMap({ Int($0.1) }) {
            guard let hit = places.first(where: { $0.number == number }) else { return (nil, 0) }
            return ((hit, hit.text.startIndex..<hit.text.endIndex), 1)
        }
        guard asked.count >= 2 else { return (nil, 0) }
        var hits = places.compactMap { place -> (place: Place<Node>, range: Range<String.Index>)? in
            place.text.range(of: asked, options: [.caseInsensitive, .diacriticInsensitive]).map { (place, $0) }
        }
        let onPage = hits.filter(\.place.inPage)
        if !onPage.isEmpty { hits = onPage }
        // What says just that, before what says it among other things.
        let exact = hits.filter { folded($0.place.text) == folded(asked) }
        if !exact.isEmpty { hits = exact }
        if hits.count > 1, !near.isEmpty {
            let said = Set(tokens(near))
            let fits = hits.map { said.intersection(tokens($0.place.around + " " + $0.place.text)).count }
            if let top = fits.max(), top > 0 { hits = zip(hits, fits).filter { $0.1 == top }.map(\.0) }
        }
        return (hits.count == 1 ? hits[0] : nil, hits.count)
    }

    /// What the model is told instead of a guess.
    public static func choices<Node>(_ words: String, _ controls: [Control<Node>]) -> String {
        let list = controls.prefix(12).map(line).joined(separator: "\n")
        return "Not clicked: \(controls.count) things here fit “\(words)”. Click the right one by its number:\n\(list)"
            + (controls.count > 12 ? "\n… and \(controls.count - 12) more" : "")
    }

    static func clean(_ text: String?, _ most: Int) -> String? {
        guard let text else { return nil }
        let one = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return one.isEmpty ? nil : one.count > most ? String(one.prefix(most)) + "…" : one
    }

    static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static let filler: Set<String> = ["the", "a", "an", "of", "on", "in", "under", "below", "above", "by", "s", "to",
                                              "for", "button", "link", "field", "box", "comment", "post", "and", "is", "at"]
    static func tokens(_ text: String) -> [String] {
        folded(text).split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { !filler.contains($0) }
    }
}
