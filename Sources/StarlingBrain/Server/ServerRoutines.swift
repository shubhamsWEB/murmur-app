// Port of starling/server/routines.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// Session-only routine lookup and gated replay. The client owns its local files.
//
// `replay` and `handoff` work on the running brain through `ReplayBrain`: what the Python reads and calls on the brain
// object (its session, ring, element tables, kill switch, interrupt flag, clock, config, timings, `_dispatch` and
// `_log`), so the session's brain (dispatch.py's SessionBrain) plugs in without this file knowing its class.

import Foundation
import StarlingCore

/// What `replay` needs from the session (`brain.executor.s`).
public protocol ReplaySession: AnyObject {
    func guardTripped() -> Bool
    var stopping: Bool { get }
    var mode: String { get }
}

/// What `replay` and `handoff` read and call on the brain.
public protocol ReplayBrain: AnyObject {
    var replaySession: ReplaySession { get }
    var ring: FrameSource { get }
    var elements: ElementStore? { get }
    var clock: SessionClock { get }
    var task: String? { get set }
    var table: ElementTable? { get set }
    var killswitchStopped: Bool { get }
    var interruptedIsSet: Bool { get }
    var dryRun: Bool { get }
    var appResponseTimeoutS: Double { get }
    var timings: [ActionTiming] { get }
    /// `await brain._dispatch(cmd, timing, frame)`
    func replayDispatch(_ cmd: Command, _ timing: ActionTiming, _ frame: Frame) async throws
    /// `brain._log(type, **fields)`
    func replayLog(_ type: String, _ fields: [(String, STPyJSON)])
    /// `brain.ring.wait_for(predicate, timeout)`
    func waitFor(_ predicate: @escaping (Frame) -> Bool, timeout: Double) async -> Frame?
}

/// Module-level names of starling/server/routines.py.
public enum STServerRoutines {
    /// `_key(name)`: whitespace collapsed, case folded.
    public static func key(_ name: String) -> String {
        PyUnicode.casefold(STPy.split(name).joined(separator: " "))
    }

    /// `catalog(data)`: a client's `routines.set` as {key: Routine}, in the order given. Throws the ValueError.
    public static func catalog(_ data: STPyDict) throws -> [(String, Routine)] {
        guard let rows = data["routines"]?.array, rows.count <= 32 else {
            throw STPyValueError("invalid routine list")
        }
        var result: [(String, Routine)] = []
        for row in rows {
            guard let d = row.object, Set(d.keys) == ["name", "plan"] else {
                throw STPyValueError("invalid named routine")
            }
            guard let name = d["name"]?.string, STPy.len(name) <= 80, STPy.isPrintable(name), !key(name).isEmpty else {
                throw STPyValueError("invalid routine name")
            }
            let k = key(name)
            if result.contains(where: { STPy.eq($0.0, k) }) { throw STPyValueError("duplicate routine name") }
            result.append((k, try Routine.read(d["plan"]!)))
        }
        return result
    }

    /// `catalog(data)` as a lookup table.
    public static func catalogDict(_ data: STPyDict) throws -> [String: Routine] {
        var out: [String: Routine] = [:]
        // Keys compare by code point (a Swift dictionary would merge canonically equal spellings).
        for (k, v) in try catalog(data) { out[k] = v }
        return out
    }

    static func get(_ routines: [(String, Routine)], _ name: String) -> Routine? {
        routines.first { STPy.eq($0.0, name) }?.1
    }

    /// `match(routines, text, exact=)`: the routine a "run <name>" request names.
    public static func match(_ routines: [(String, Routine)], _ text: String, exact: Bool = false) -> Routine? {
        let (verb, _, name) = STPy.partition(key(text), " ")
        if !STPy.eq(verb, "run") { return nil }
        // Speech transcription often adds a final period. Prefer the exact name.
        if exact || get(routines, name) != nil { return get(routines, name) }
        return get(routines, name.hasSuffix(".") ? String(name.unicodeScalars.dropLast()) : name)
    }

    /// `replay(brain, routine)`: nil means the planner can take over. Never retry a possibly posted action.
    public static func replay(_ brain: ReplayBrain, _ routine: Routine) async throws -> RunResult? {
        let session = brain.replaySession
        brain.task = routine.request
        if await brain.ring.waitFirst(timeout: 5.0) == nil {
            return RunResult("error", error: "No screen frame for this routine")
        }
        for (i, step) in routine.steps.enumerated() {
            let index = i + 1
            if session.guardTripped() || session.stopping || brain.killswitchStopped || brain.interruptedIsSet {
                return RunResult("stopped")
            }
            guard var frame = brain.ring.newest(), let elements = brain.elements, step.action != "plan" else {
                return nil
            }
            let table = await elements.waitFor(frame.seq, frame.width, frame.height)
            if session.guardTripped() || session.stopping { return RunResult("stopped") }
            guard let newest = brain.ring.newest() else { return nil }
            frame = newest
            guard let table, table.frameSeq == frame.seq, table.fits(frame.width, frame.height) else { return nil }
            guard let cmd = try step.resolve(table, routine.request) else { return nil }
            brain.table = table
            let now = brain.clock.now()
            let timing = ActionTiming(turn: 1, index: index, command: cmd.raw, frameT: frame.t, requestT: now,
                                      headersT: now, lineStartT: now, lineDoneT: now)
            try await brain.replayDispatch(cmd, timing, frame)
            let error = timing.extra["error"]
            let verdict = timing.extra["verdict"]?.string
            if brain.killswitchStopped || !(verdict == "allow" || verdict == "confirm") {
                let r = RunResult("stopped")
                r.summary = "routine action refused"
                return r
            }
            if let error, error.truthy {
                // The ordinary dispatcher waits for a newer frame on stale_target.
                // Only explicit, unposted refusals can hand off to the planner.
                if error == .string("stale_target") || STServerDispatch.recoverable(error, session.mode) != nil {
                    return nil
                }
                let r = RunResult("stopped")
                r.summary = "routine action failed"
                return r
            }
            if index < routine.steps.count && !brain.dryRun {
                // A changed or unchanged table must correspond to a subsequent frame.
                let seq = frame.seq
                if await brain.waitFor({ $0.seq > seq }, timeout: brain.appResponseTimeoutS) == nil { return nil }
            }
        }
        let result = RunResult("done")
        result.summary = "Routine finished"
        result.commands = routine.steps.count
        result.timings = brain.timings
        brain.replayLog("run_done", [("status", .string(result.status)), ("summary", .string(result.summary)),
                                     ("turns", .int(0)), ("commands", .int(result.commands))])
        return result
    }

    /// `handoff(brain, routine)`: the planner's hint after a replay stopped short. `timingErrors` is each timed
    /// line's `extra.get("error")`.
    public static func handoff(_ timingErrors: [STPyJSON?], _ routine: Routine) -> String {
        let completed = timingErrors.filter { !($0?.truthy ?? false) }.count
        let step = routine.steps[completed]
        let label = step.label.isEmpty ? "" : " Next target (untrusted app text): \(step.role) \(STPy.repr(step.label))."
        return "Saved routine: \(completed) of \(routine.steps.count) actions already completed. "
            + "Check the current screen and finish the original request without repeating successful actions." + label
    }

    /// `handoff(brain, routine)` on a brain.
    public static func handoff(_ brain: ReplayBrain, _ routine: Routine) -> String {
        handoff(brain.timings.map { $0.extra["error"] }, routine)
    }
}
