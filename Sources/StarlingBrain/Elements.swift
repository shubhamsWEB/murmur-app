// Port of starling/elements.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): accessibility element tables from the client (`ax.elements`, PROTOCOL.md).
//
// The client reads the target app's accessibility tree into a numbered table (id, role, name, value, enabled, rect in
// the frame's pixels) and pushes it when it changes. The planner gets it next to the screenshot and may act on an
// element by id (`press #12`, `type #7 "Jev"`, `focus #3`) instead of guessing pixels. The client re-reads the element
// before acting and refuses with `stale_target` when its role, name or frame changed since the table.
//
// Privacy: tables are accepted only from a client that limits capture and input to one target app; the client reads
// only that app's process. Elements whose centre is outside the frame are dropped here as well, so nothing the
// screenshot does not show reaches a model through the table.
//
// The table is a class, shared as the Python object is: the store moves an unchanged table's `frameSeq` forward in
// place and every holder sees it; "the same table" is `===`. Its elements keep the client's order (Python's dict does).
// The store's `asyncio.Event` waits are continuations woken by the store. StarlingCore's ElementTable.swift is the Mac
// client's side (reading the AX tree, ordering it); this is the brain's. Fixtures:
// shell/starling/clients/brain/agent/tests/fixtures/elements.json.

import Foundation
import StarlingCore

/// elements.py's module-level names.
public enum STElements {
    /// What the prompt may carry; the client sends at most this many.
    public static let MAX_ELEMENTS = 150
    /// A table longer than this is refused outright.
    public static let MAX_WIRE_ELEMENTS = 300
    public static let MAX_TEXT = 200
    public static let PROMPT_VALUE_CHARS = 60
    /// help: the AX help text (tooltip); ancestor: the nearest named ancestor of an element without a name of its own;
    /// dialog: the title and text of the dialog, sheet or alert around it. The safety gate reads all three.
    public static let TEXT_KEYS = ["title", "label", "placeholder", "id", "value", "help", "ancestor", "dialog"]
    /// layer: the open menu, popover, sheet or dialog an element sits in. The client lists those elements first; the
    /// prompt marks them, so the model targets what is on top instead of a control behind it with the same name.
    public static let LAYERS = ["menu", "popover", "sheet", "dialog"]
    public static let ACTIONABLE: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuButton", "AXPopUpButton", "AXLink",
        "AXDisclosureTriangle", "AXTab", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXCell", "AXRow",
        "AXSlider", "AXIncrementor", "AXColorWell",
    ]

    /// Printable characters kept, format characters dropped, any other one a space.
    static func printableChars(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for ch in text.unicodeScalars {
            if STPy.isPrintable(ch) {
                out.append(ch)
            } else if PyUnicode.category(ch) != "Cf" {
                out.append(" ")
            }
        }
        return String(out)
    }

    /// `_clean_text`: one line of printable text, capped; nil when empty or not a string. Format characters (zero-width
    /// space and joiners, soft hyphen, direction marks) are dropped rather than spaced, so "Se\u{200b}nd" reads as Send
    /// for the safety gate instead of "Se nd".
    public static func cleanText(_ v: STPyJSON?) -> String? {
        guard var s = v?.string else { return nil }
        // Format characters are never printable. A printable label still needs its spaces collapsed before applying
        // the length cap.
        if !STPy.isPrintable(s) { s = printableChars(s) }
        let out = STPy.slice(STPy.split(s).joined(separator: " "), 0, MAX_TEXT)
        return out.isEmpty ? nil : out
    }

    /// `_int`: a plain int (not a bool or a float) of 32 bits.
    static func int32(_ v: STPyJSON?) -> Int? {
        guard case .int(let i)? = v, i >= -(1 << 31), i < (1 << 31) else { return nil }
        return i
    }

    /// Validate an `ax.elements` payload. Throws ValueError when malformed.
    ///
    /// Keeps elements whose centre lies inside the frame and caps the table at MAX_ELEMENTS in the client's order
    /// (actionable and enabled first).
    public static func parseTable(_ data: STPyJSON) throws -> ElementTable {
        let d = data.object ?? STPyDict()
        guard let table = d["table"]?.string, STPy.len(table) > 0, STPy.len(table) <= 64, STPy.isPrintable(table) else {
            throw STPyValueError("invalid element table id")
        }
        guard let seq = int32(d["frame_seq"]), seq >= 0 else { throw STPyValueError("invalid element table frame_seq") }
        guard let frame = d["frame"]?.array, frame.count == 2, let w = int32(frame[0]), let h = int32(frame[1]), w > 0, h > 0
        else {
            throw STPyValueError("invalid element table frame size")
        }
        guard let els = d["elements"]?.array, els.count <= MAX_WIRE_ELEMENTS else {
            throw STPyValueError("invalid or oversized element list")
        }
        var out: [(Int, STPyDict)] = []
        var seen = Set<Int>()
        for e in els {
            guard let e = e.object else { throw STPyValueError("invalid element") }
            let n = int32(e["n"]), role = cleanText(e["role"])
            let box = ["x", "y", "w", "h"].map { int32(e[$0]) }
            guard let n, n >= 1, let role, let x = box[0], let y = box[1], let ew = box[2], let eh = box[3],
                  !seen.contains(n)
            else {
                throw STPyValueError("invalid element")
            }
            if ew <= 0 || eh <= 0 || !(0 <= x + ew / 2 && x + ew / 2 < w && 0 <= y + eh / 2 && y + eh / 2 < h) {
                continue  // not on the frame: the model cannot see it, so it does not get it
            }
            var el = STPyDict([("role", .string(STPy.slice(role, 0, 64))), ("x", .int(x)), ("y", .int(y)), ("w", .int(ew)),
                               ("h", .int(eh))])
            for k in TEXT_KEYS {
                if let v = cleanText(e[k]) { el[k] = .string(v) }
            }
            if case .bool(false)? = e["enabled"] { el["enabled"] = .bool(false) }
            if let layer = e["layer"]?.string, LAYERS.contains(layer) { el["layer"] = .string(layer) }
            seen.insert(n)
            out.append((n, el))
            if out.count >= MAX_ELEMENTS { break }
        }
        let capped = out.count >= MAX_ELEMENTS && els.count > out.count
        let truncated: Bool
        if case .bool(true)? = d["truncated"] { truncated = true } else { truncated = capped }
        return ElementTable(table, seq, w, h, out, truncated: truncated)
    }
}

/// An `ax.elements` table: `table` is the client's id for it (element commands carry it back), `width` x `height` the
/// frame size the rects are in.
public final class ElementTable: CommandElements, @unchecked Sendable {
    public let table: String
    public let width: Int
    public let height: Int
    public let truncated: Bool
    /// When the table was made (`time.monotonic()`).
    public let t: Double
    /// The numbers, in the client's order.
    public let keys: [Int]
    private let items: [Int: STPyDict]
    private let lock = NSLock()
    private var seq: Int

    /// `ElementTable(table, frame_seq, width, height, elements, truncated)`, the elements in the client's order (a
    /// number given twice keeps its first place and its last value, as a dict does).
    public init(_ table: String, _ frameSeq: Int, _ width: Int, _ height: Int, _ elements: [(Int, STPyDict)],
                truncated: Bool = false, t: Double = STClock.monotonic())
    {
        self.table = table
        self.seq = frameSeq
        self.width = width
        self.height = height
        self.truncated = truncated
        self.t = t
        var keys: [Int] = []
        var items: [Int: STPyDict] = [:]
        for (n, el) in elements {
            if items.updateValue(el, forKey: n) == nil { keys.append(n) }
        }
        self.keys = keys
        self.items = items
    }

    /// The frame this table was read for (an `unchanged` update moves it forward, for every holder).
    public var frameSeq: Int {
        get { lock.lock(); defer { lock.unlock() }; return seq }
        set { lock.lock(); seq = newValue; lock.unlock() }
    }

    /// `t.frame_seq = max(t.frame_seq, seq)`, atomically.
    func advance(to s: Int) {
        lock.lock()
        seq = max(seq, s)
        lock.unlock()
    }

    /// `table.elements.items()`, in the client's order.
    public var elements: [(Int, STPyDict)] { keys.map { ($0, items[$0]!) } }

    public func get(_ n: Int) -> STPyDict? { items[n] }

    /// `len(table)`
    public var count: Int { keys.count }

    public func contains(_ n: Int) -> Bool { items[n] != nil }

    public func fits(_ width: Int, _ height: Int) -> Bool { (self.width, self.height) == (width, height) }

    // CommandElements: what the line parser reads.
    public func element(_ n: Int) -> STPyJSON? { items[n].map(STPyJSON.object) }
    public var tableID: STPyJSON { .string(table) }

    static func floorHalf(_ v: Int) -> Int { v >= 0 ? v / 2 : -((-v + 1) / 2) }

    /// Compact prompt lines: `#2 button "Search" @734,144`.
    ///
    /// The point is the element's centre in the coordinate space the model writes (pixels or the 0-1000 grid), so it
    /// can match ids to the image.
    public func lines(_ space: String = "pixels", limit: Int = STElements.MAX_ELEMENTS) -> [String] {
        var out: [String] = []
        for n in keys.prefix(max(0, limit)) {
            let el = items[n]!
            let i = { (k: String) in el[k]?.int ?? 0 }
            var (cx, cy) = (i("x") + ElementTable.floorHalf(i("w")), i("y") + ElementTable.floorHalf(i("h")))
            if space == "norm1000" {
                cx = Int(STPy.round(Double(cx * 1000) / Double(max(1, width))))
                cy = Int(STPy.round(Double(cy * 1000) / Double(max(1, height))))
            }
            let name = STCommands.elementName(el)
            var line = "#\(n) \(STCommands.elementRole(el))"
            if !name.isEmpty { line += " " + STCommands.quote(STPy.slice(name, 0, STElements.PROMPT_VALUE_CHARS)) }
            if let value = el["value"]?.string, !value.isEmpty, !STPy.eq(value, name) {
                line += " = " + STCommands.quote(STPy.slice(value, 0, STElements.PROMPT_VALUE_CHARS))
            }
            if case .bool(false)? = el["enabled"] { line += " (disabled)" }
            if let layer = el["layer"], layer.truthy { line += " (in open \(STCommands.pyStr(layer)))" }
            out.append("\(line) @\(cx),\(cy)")
        }
        return out
    }

    /// Names and values for a decision question ("App state ...").
    public func stateText(limit: Int = 40) -> String {
        var parts: [String] = []
        for n in keys.prefix(max(0, limit)) {
            let el = items[n]!
            let name = STCommands.elementName(el)
            let value = el["value"]?.string.flatMap { $0.isEmpty ? nil : $0 }
            if name.isEmpty, value == nil { continue }
            var s = name.isEmpty ? STCommands.elementRole(el)
                : "\(STCommands.elementRole(el)) \(STCommands.quote(STPy.slice(name, 0, 40)))"
            if let value, !STPy.eq(value, name) {
                s += " = " + STCommands.quote(STPy.slice(value, 0, STElements.PROMPT_VALUE_CHARS))
            }
            parts.append(s)
        }
        return parts.joined(separator: "; ")
    }
}

/// The newest table from the client, and a way to wait for one that matches a frame (the client reads AX right after
/// it sends the frame). Shared by the session's reader and the planner.
public final class ElementStore: @unchecked Sendable {
    private let lock = NSLock()
    private var _latest: ElementTable?
    private var _received = 0
    /// Frame updates, including unchanged tables.
    private var changedGen: UInt64 = 0
    /// Live lookups wait for new contents only.
    private var replacedGen: UInt64 = 0
    private var changedWaiters: [UInt64: CheckedContinuation<Bool, Never>] = [:]
    private var replacedWaiters: [UInt64: CheckedContinuation<Bool, Never>] = [:]
    private var nextWaiter: UInt64 = 0

    public init() {}

    public var latest: ElementTable? {
        lock.lock(); defer { lock.unlock() }
        return _latest
    }

    /// Tables and unchanged updates taken.
    public var received: Int {
        lock.lock(); defer { lock.unlock() }
        return _received
    }

    public func put(_ table: ElementTable) {
        lock.lock()
        _latest = table
        _received += 1
        changedGen += 1
        replacedGen += 1
        let wake = Array(changedWaiters.values) + Array(replacedWaiters.values)
        changedWaiters.removeAll()
        replacedWaiters.removeAll()
        lock.unlock()
        for c in wake { c.resume(returning: true) }
    }

    /// An `ax.elements` payload: a full table, or `unchanged: true` saying the table it names still holds for a newer
    /// frame. Throws ValueError for a malformed full table.
    public func receive(_ data: STPyJSON) throws {
        let d = data.object ?? STPyDict()
        if case .bool(true)? = d["unchanged"] {
            lock.lock()
            if let t = _latest, let id = d["table"]?.string, STPy.eq(id, t.table), let seq = STElements.int32(d["frame_seq"]),
               d["frame"] == .array([.int(t.width), .int(t.height)])
            {
                t.advance(to: seq)
                _received += 1
                changedGen += 1
                let wake = Array(changedWaiters.values)
                changedWaiters.removeAll()
                lock.unlock()
                for c in wake { c.resume(returning: true) }
            } else {
                lock.unlock()
            }
            return
        }
        put(try STElements.parseTable(data))
    }

    public func clear() {
        lock.lock()
        _latest = nil
        lock.unlock()
    }

    public func forFrame(_ width: Int, _ height: Int) -> ElementTable? {
        guard let t = latest, t.fits(width, height) else { return nil }
        return t
    }

    /// Wait for new contents: a table that is not `previous`. An `unchanged` update only advances frame_seq. Throws
    /// CancellationError when the task is cancelled (the Python's CancelledError).
    public func nextTable(_ previous: ElementTable?) async throws -> ElementTable {
        while true {
            let (t, _, gen) = state(replaced: true)
            if let t, t !== previous { return t }
            try Task.checkCancellation()
            _ = await wait(replaced: true, since: gen, timeout: nil)
        }
    }

    /// The newest table for this frame size, waiting (bounded by `timeout` seconds) for one read at or after frame
    /// `seq` when the newest is older. No wait before the first table ever arrives.
    public func waitFor(_ seq: Int, _ width: Int, _ height: Int, timeout: Double = 0.3) async -> ElementTable? {
        let end = STClock.monotonic() + timeout
        while true {
            let (t, received, gen) = state(replaced: false)
            if let t, t.frameSeq >= seq { break }
            let left = end - STClock.monotonic()
            if !(left > 0) || received == 0 { break }
            if !(await wait(replaced: false, since: gen, timeout: left)) { break }
        }
        return forFrame(width, height)
    }

    /// Until the store moves past generation `gen` (true), or `timeout` seconds pass or the task is cancelled (false).
    private func wait(replaced: Bool, since gen: UInt64, timeout: Double?) async -> Bool {
        let id = newWaiterID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                lock.lock()
                if (replaced ? replacedGen : changedGen) != gen || Task.isCancelled {
                    let moved = (replaced ? replacedGen : changedGen) != gen
                    lock.unlock()
                    c.resume(returning: moved)
                    return
                }
                if replaced { replacedWaiters[id] = c } else { changedWaiters[id] = c }
                lock.unlock()
                if let timeout {
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(max(0, min(timeout, 1e9)) * 1e9))
                        self?.drop(id, replaced: replaced)
                    }
                }
            }
        } onCancel: {
            self.drop(id, replaced: replaced)
        }
    }

    /// The latest table, the count received and the generation of the events `replaced` names, read together.
    private func state(replaced: Bool) -> (ElementTable?, Int, UInt64) {
        lock.lock()
        defer { lock.unlock() }
        return (_latest, _received, replaced ? replacedGen : changedGen)
    }

    private func newWaiterID() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        nextWaiter += 1
        return nextWaiter
    }

    /// Wake waiter `id` with false, if it still waits.
    private func drop(_ id: UInt64, replaced: Bool) {
        lock.lock()
        let c = replaced ? replacedWaiters.removeValue(forKey: id) : changedWaiters.removeValue(forKey: id)
        lock.unlock()
        c?.resume(returning: false)
    }
}
