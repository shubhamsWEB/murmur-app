// Port of src/starling/tasks/routines.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// Portable steps from an acknowledged task. Never serialize a raw command or AX value.
//
// A routine keeps the user's request, the target app and one step per acknowledged action: an element's role and
// visible name (never its id, value or coordinates), or "plan" where the brain has to look again. Typing is kept only as
// a reference to a word of the request, into a search field. Replaying a step rebuilds an element command for exactly
// one enabled match in the live table, and every replayed line goes through the safety gate as new.
//
// Python's ValueErrors are thrown as STPyValueError with the same message. Module-level names are in STTasksRoutines
// (`_public_line` is `publicLine`). Difference from the Python: an acknowledged element without a `role` (Python raises
// KeyError there; tables always carry one) is kept as a "plan" step. Fixtures: routines_tests.json and
// routines_sweeps.json (Tests/StarlingBrainTests/TasksRoutinesTests.swift), shared with the Rust port.

import Foundation

/// `starling.tasks.routines`' module-level names.
public enum STTasksRoutines {
    public static let MAX_STEPS = 40

    /// `_public_line`: one short line of plain, printable text that holds no secret redact() would scrub.
    public static func publicLine(_ value: STPyJSON?, _ limit: Int) -> Bool {
        guard let s = value?.string else { return false }
        let n = STPy.len(s)
        return 0 < n && n <= limit && !STPy.strip(s).isEmpty && STPy.isPrintable(s) && STPy.eq(STRedact.redact(s), s)
    }

    /// `_search_field`: an ordinary named search field. Unknown focus, a dialog, or a credential-like alias rules out
    /// recording the whole task, including its request. Checked again against the live field.
    public static func searchField(_ el: STPyJSON) -> Bool {
        guard SafetyGate.fastField(el), let d = el.object else { return false }
        return d["role"] == "AXSearchField" || STPy.contains(PyUnicode.casefold(STCommands.elementName(d)), "search")
    }

    /// `_word`: the request's `index`-th word (from 1), when it is a plain search term. Only an int (not a bool) counts
    /// as an index.
    public static func word(_ request: String, _ index: STPyJSON?) throws -> String {
        let words = STPy.split(request)
        guard case .int(let i)? = index, 1 <= i, i <= words.count else {
            throw STPyValueError("invalid routine word")
        }
        let w = words[i - 1]
        if STPy.len(w) > 40 || !STSafety.PyStr.isalpha(w) || !STSafetyGate.fastNameOk(w) {
            throw STPyValueError("not a plain search term")
        }
        return w
    }

    /// `_valid_goal`: a public request and target, and a request that names nothing sensitive.
    public static func validGoal(_ request: STPyJSON?, _ target: STPyJSON?) -> Bool {
        publicLine(request, 512) && publicLine(target, 256)
            && !STDecideLocal.readings(request?.string ?? "").contains { STSafetyGate.SENSITIVE_FIELD.found($0) }
    }

    static let ACTIONS: Set<String> = ["press", "focus", "type", "plan"]

    static func actionable(_ el: STPyDict) -> Bool {
        el["role"]?.string.map(STElements.ACTIONABLE.contains) ?? false
    }
}

/// One step: `action` is "press", "focus", "type" or "plan"; a plan step may keep the element as a hint.
public struct Step: Equatable, Hashable, Sendable {
    public var action: String
    public var role: String
    public var label: String
    /// For "type": which word of the request (from 1).
    public var word: Int?

    public init(_ action: String, _ role: String = "", _ label: String = "", _ word: Int? = nil) {
        self.action = action
        self.role = role
        self.label = label
        self.word = word
    }

    public func payload() -> STPyJSON {
        if action == "plan" && role.isEmpty { return ["action": "plan"] }
        var d: STPyDict = ["action": .string(action), "role": .string(role), "label": .string(label)]
        if let word { d["word"] = .int(word) }
        return .object(d)
    }

    /// `Step.read(data, request)`: a saved step, checked as strictly as a new one.
    public static func read(_ data: STPyJSON, _ request: String) throws -> Step {
        if data == ["action": "plan"] { return Step("plan") }
        guard let d = data.object else { throw STPyValueError("invalid routine step") }
        guard let action = d["action"]?.string, STTasksRoutines.ACTIONS.contains(action), let role = d["role"]?.string,
            STElements.ACTIONABLE.contains(role)
        else {
            throw STPyValueError("invalid routine action or role")
        }
        guard STTasksRoutines.publicLine(d["label"], 200), let label = d["label"]?.string else {
            throw STPyValueError("invalid routine label")
        }
        var step = Step(action, role, label)
        if action == "type" {
            if !STTasksRoutines.searchField(["role": .string(role), "title": .string(label)]) {
                throw STPyValueError("not a search field")
            }
            _ = try STTasksRoutines.word(request, d["word"])
            step.word = d["word"]?.int
        } else if d["word"] != nil {
            throw STPyValueError("unexpected routine word")
        }
        if data != step.payload() { throw STPyValueError("unexpected routine field") }
        return step
    }

    /// Rebuild an element command for exactly one enabled target in this frame. Throws when the step types a word the
    /// request does not have as a plain search term.
    public func resolve(_ table: ElementTable, _ request: String) throws -> Command? {
        if action == "plan" || table.truncated { return nil }
        let matches = table.elements.filter { _, el in
            el["role"]?.string.map { STPy.eq($0, role) } == true && STPy.eq(STCommands.elementName(el), label)
        }
        guard matches.count == 1, let (n, el) = matches.first else { return nil }
        if el["enabled"] == .bool(false) || !STCommands.elementDialog(el).isEmpty { return nil }
        var line = "\(action) #\(n)"
        if action == "type" {
            if !STTasksRoutines.searchField(.object(el)) { return nil }
            line += " " + STCommands.quote(try STTasksRoutines.word(request, word.map(STPyJSON.int)))
        }
        return STCommands.parseLine(line, width: table.width, height: table.height, elements: table)?.command
    }
}

/// A saved routine: the request, the target app and its steps.
public struct Routine: Equatable, Hashable, Sendable {
    public var request: String
    public var target: String
    public var steps: [Step]

    public init(_ request: String, _ target: String, _ steps: [Step]) {
        self.request = request
        self.target = target
        self.steps = steps
    }

    public func payload() -> STPyJSON {
        ["request": .string(request), "target": .string(target), "steps": .array(steps.map { $0.payload() })]
    }

    /// `Routine.read(data)`.
    public static func read(_ data: STPyJSON) throws -> Routine {
        guard let d = data.object, Set(d.keys) == ["request", "target", "steps"] else {
            throw STPyValueError("invalid routine")
        }
        guard STTasksRoutines.validGoal(d["request"], d["target"]), let steps = d["steps"]?.array,
            (1...STTasksRoutines.MAX_STEPS).contains(steps.count), let request = d["request"]?.string,
            let target = d["target"]?.string
        else {
            throw STPyValueError("invalid routine")
        }
        return Routine(request, target, try steps.map { try Step.read($0, request) })
    }
}

/// The steps of a task as it runs, from the lines the client acknowledged.
public final class Recording: @unchecked Sendable {
    public var request: String
    public var target: String
    public var steps: [Step]
    public var eligible: Bool

    public init(_ request: String, _ target: String, steps: [Step] = [], eligible: Bool = true) {
        self.request = request
        self.target = target
        self.steps = steps
        self.eligible = eligible
    }

    /// Note one line the client acknowledged; `hit` is the table element under a pixel line.
    public func acknowledge(_ cmd: Command, hit: STPyJSON? = nil) {
        if !eligible || !STCommands.MUTATING.contains(cmd.verb) { return }
        if steps.count >= STTasksRoutines.MAX_STEPS || cmd.verb == "type" || cmd.args["dictation_id"] != nil {
            eligible = false  // do not save a partial task or typing into unknown focus
            return
        }
        var el = STCommands.commandElement(cmd).flatMap { $0.truthy ? $0 : nil }
        var action = el != nil ? STPy.removePrefix(cmd.verb, "el_") : "plan"
        if let hit { el = hit.truthy ? hit : nil }
        if cmd.verb == "click" && cmd.args["button"] == "left" && cmd.args["count"] == .int(1) {
            el = hit.flatMap { $0.truthy ? $0 : nil }
            action = "press"
        }
        var word: Int?
        if cmd.verb == "el_type" {
            // Refer to a word the user supplied. Never copy the model's typed text.
            guard let e = el, STTasksRoutines.searchField(e),
                let i = STPy.split(request).firstIndex(where: { STPy.eq($0, cmd.args["text"]?.string ?? "") }),
                (try? STTasksRoutines.word(request, .int(i + 1))) != nil
            else {
                eligible = false
                return
            }
            word = i + 1
        }
        if let e = el?.object, STTasksRoutines.actionable(e), !STCommands.elementName(e).isEmpty,
            STCommands.elementDialog(e).isEmpty
        {
            steps.append(Step(action, e["role"]!.string!, STCommands.elementName(e), word))
        } else {
            steps.append(Step("plan"))  // never reuse bare coordinates or key sequences
        }
    }

    /// The routine to offer for saving once the task ended with `status`, or nil.
    public func candidate(_ status: String) -> Routine? {
        if status != "done" || !eligible || steps.isEmpty
            || !STTasksRoutines.validGoal(.string(request), .string(target))
        {
            return nil
        }
        if !steps.filter({ !$0.role.isEmpty }).allSatisfy({ STTasksRoutines.publicLine(.string($0.label), 200) }) {
            return nil
        }
        return Routine(request, target, steps)
    }
}
