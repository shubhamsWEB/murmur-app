// Port of starling/act/executor.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): runs validated commands as OS input (live) or records them (dry-run).
//
// Posting to the OS is the backend's: in Murmur the Swift and Rust clients post input, so a backend here is anything
// that takes an `OSEvent` (`InputBackend`). `DryRunBackend` (starling/act/quartz.py's, which only records) is ported
// here because dry-run and the tests use it; the Python's Quartz and Windows backends are not (see PLAN.md).

import Foundation
import StarlingCore

/// What the executor posts events to (the Python backends' `post(ev)`).
public protocol InputBackend: AnyObject {
    var name: String { get }
    func post(_ event: OSEvent) throws
}

/// `act.quartz.DryRunBackend`: records events instead of posting them. Injects nothing.
open class DryRunBackend: InputBackend, @unchecked Sendable {
    open var name: String { "dry-run" }
    public var posted: [OSEvent] = []

    public init() {}

    open func post(_ event: OSEvent) throws {
        posted.append(event)
    }
}

/// `act.executor.ExecResult`. A class: whoever holds it sees what the executor filled in.
public final class ExecResult: @unchecked Sendable {
    public var command: Command
    public var events: [OSEvent]
    /// session time the last OS event was posted
    public var postedT: Double?
    /// A remote client's own clock when it posted the input (its ack's `at`), comparable with frames' `captured`; nil
    /// for local input.
    public var postedClientT: Double?
    public var injected: Bool
    public var error: String?
    public var openedApp: String?
    /// The browser a link opened in (drive), so the brain can see a link went somewhere it didn't want.
    public var openedIn: String?

    public init(_ command: Command, events: [OSEvent] = [], postedT: Double? = nil, postedClientT: Double? = nil,
                injected: Bool = false, error: String? = nil, openedApp: String? = nil)
    {
        self.command = command
        self.events = events
        self.postedT = postedT
        self.postedClientT = postedClientT
        self.injected = injected
        self.error = error
        self.openedApp = openedApp
    }
}

/// Module-level names of starling/act/executor.py.
public enum STActExecutor {
    /// INPUT_VERBS
    public static let inputVerbs: Set<String> = ["move", "click", "double", "drag", "scroll", "type", "press", "hold",
                                                 "release", "wait"]
}

/// `act.executor.Executor`. Open: the session's wire sink (server/dispatch.py) subclasses it.
open class Executor: @unchecked Sendable {
    public var backend: InputBackend
    public let clock: SessionClock
    public let killswitch: KillSwitch
    public var live: Bool
    /// Counts the user's own input events (live typing stops when it changes).
    public var userEventCount: (() -> Int)?
    public var held: HeldState
    /// Where the last posted pointer event went.
    public var pointer: (Double, Double)?
    /// Where the held mouse button went down: release_all lets go there.
    public var pressedAt: (Double, Double)?

    public init(_ backend: InputBackend, _ clock: SessionClock, _ killswitch: KillSwitch? = nil, live: Bool = false) {
        self.backend = backend
        self.clock = clock
        self.killswitch = killswitch ?? KillSwitch()
        self.live = live
        held = HeldState()
    }

    /// `execute(cmd, frame)`. Throws only what the backend (or a cancelled sleep) throws, after letting go of
    /// everything held.
    open func execute(_ cmd: Command, _ frame: Frame?) async throws -> ExecResult {
        let res = ExecResult(cmd)
        if STCommands.ELEMENT_VERBS.contains(cmd.verb) {
            // Only a client that sent the element table can act on its ids.
            res.error = "element commands need a client with an element table"
            return res
        }
        if cmd.verb == "open" && live {
            // Opening apps and folders is done by the Starling app client.
            res.error = STBrand.named("open needs the Starling app client")
            return res
        }
        if cmd.verb == "copy" && live {
            res.error = STBrand.named("copy needs the Starling app client")
            return res
        }
        if !STActExecutor.inputVerbs.contains(cmd.verb) {
            res.postedT = clock.now()
            return res
        }
        do {
            let mapping = frame.map { Mapping.forFrame($0) }
            res.events = try STActEvents.planEvents(cmd, mapping, held.copy())
        } catch {
            res.error = "\(error)"
            return res
        }
        do {
            try await postEvents(res)
        } catch {
            releaseAll()
            throw error
        }
        if res.error != nil { releaseAll() }
        res.postedT = clock.now()
        res.injected = live && res.error == nil
        return res
    }

    func postEvents(_ res: ExecResult) async throws {
        var prev: OSEvent? = nil
        let count = live && res.command.verb == "type" ? userEventCount : nil
        let before = count?() ?? 0
        var posted = 0
        for (offset, ev) in res.events.enumerated() {
            let index = offset + 1
            if killswitch.stopped {
                res.error = "stopped by kill switch"
                break
            }
            if ev.kind == "sleep" {
                try await Task.sleep(nanoseconds: UInt64(max(0, Double(ev.ms) / 1000.0) * 1_000_000_000))
                continue
            }
            if live, let p = prev, p.kind == "mouse_move", ev.kind == "mouse_down" {
                try await Task.sleep(nanoseconds: 15_000_000)  // let the target see hover before the press
            }
            if killswitch.stopped {
                res.error = "stopped by kill switch"
                break
            }
            try backend.post(ev)
            posted = index
            if live && ev.kind == "unicode" {
                // Backends pace each chunk synchronously. Let queued stops run before the next chunk or a following
                // command such as Enter.
                await Task.yield()
                if killswitch.stopped {
                    res.error = "stopped by kill switch"
                    break
                }
                if let count, count() != before {
                    res.error = "typing interrupted by user input"
                    break
                }
            }
            if ev.kind == "key_down", let k = ev.key, !held.keys.contains(k) {
                held.keys.append(k)
            } else if ev.kind == "key_up", let k = ev.key, let i = held.keys.firstIndex(of: k) {
                held.keys.remove(at: i)
            } else if ev.kind == "mouse_down" {
                held.button = ev.button
                // `hold mouse` goes down where the last move left the pointer.
                if let x = ev.x, let y = ev.y { pressedAt = (x, y) } else { pressedAt = pointer }
            } else if ev.kind == "mouse_up" {
                held.button = nil
                pressedAt = nil
            }
            if let x = ev.x, let y = ev.y { pointer = (x, y) }
            prev = ev
        }
        if live && res.error != nil {
            // The CLI reports these events as posted. Omit the unsent tail.
            res.events.removeSubrange(posted...)
        }
    }

    /// `release_all()`: let go of every held key and button (Esc twice, a stop, a failed line, a lost screen or the end
    /// of a run). A held mouse button is dragged back to where it went down and let go there, since a button fires
    /// where it is released. Posts even after the kill switch: it only lets go.
    @discardableResult
    open func releaseAll() -> [OSEvent] {
        let back = held.button.map { $0.isEmpty ? nil : pressedAt } ?? nil
        pressedAt = nil
        var evs = STActEvents.releaseAll(held)
        if let back, let first = evs.first {
            let (x, y) = back
            evs = [OSEvent("mouse_drag", x, y, button: first.button)]
                + evs.map { $0.kind == "mouse_up" ? OSEvent("mouse_up", x, y, button: $0.button) : $0 }
            pointer = back
        }
        for ev in evs {
            try? backend.post(ev)
        }
        return evs
    }
}
