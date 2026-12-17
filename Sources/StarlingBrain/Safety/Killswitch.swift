// Port of starling/safety/killswitch.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): Esc twice within 1 s stops everything. Pure logic + flag, safe from any
// thread (the Python's threading.Event).

import Foundation
import StarlingCore

/// `safety.killswitch.KillSwitch`
public final class KillSwitch: @unchecked Sendable {
    public let windowS: Double
    private let lock = NSLock()
    private var lastEsc: Double?
    private var _stopped = false
    private var _reason: String?

    public init(windowS: Double = 1.0) {
        self.windowS = windowS
    }

    /// The reason given to the first `trigger` (nil until stopped).
    public var reason: String? {
        lock.lock()
        defer { lock.unlock() }
        return _reason
    }

    /// `on_escape(t)`: feed an Esc key-down at time t (seconds). True if this triggers the stop.
    @discardableResult
    public func onEscape(_ t: Double) -> Bool {
        lock.lock()
        if let last = lastEsc, 0 <= t - last, t - last <= windowS {
            lastEsc = nil
            lock.unlock()
            trigger("Esc pressed twice")
            return true
        }
        lastEsc = t
        lock.unlock()
        return false
    }

    /// `trigger(reason)`: stop; only the first reason is kept.
    public func trigger(_ reason: String) {
        lock.lock()
        defer { lock.unlock() }
        if !_stopped {
            _reason = reason
            _stopped = true
        }
    }

    /// `stopped`
    public var stopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _stopped
    }
}
