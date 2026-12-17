// Port of starling/capture/ring.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): a thread-safe ring buffer of timestamped frames with async waiting.
//
// Frames may be pushed from any thread (capture runs on its own); readers wait in Swift concurrency. A waiter is
// registered under the same lock as the scan of the ring, so a frame cannot arrive in the gap and be missed. A waiting
// task that is cancelled stops waiting and gets nil (the Python raises CancelledError; check `Task.isCancelled`).

import Foundation
import StarlingCore

/// `capture.ring.FrameRing`
public final class FrameRing: @unchecked Sendable {
    public let size: Int
    private var frames: [Frame] = []
    private let lock = NSLock()
    private var _seq = 0
    private var _lastChangedT: Double?
    private var _changes = 0

    private enum Waiter {
        case pending
        case signalled
        case waiting(CheckedContinuation<Void, Never>)
    }

    private var waiters: [UInt64: Waiter] = [:]
    private var nextWaiter: UInt64 = 0

    /// Where `loop.time()` comes from (seconds, monotonic).
    public var time: @Sendable () -> Double = { STClock.monotonic() }

    public init(_ size: Int = 8) {
        self.size = size
    }

    /// `last_changed_t`: capture time of the newest frame marked changed.
    public var lastChangedT: Double? {
        lock.lock()
        defer { lock.unlock() }
        return _lastChangedT
    }

    /// `changes`: frames marked changed so far. Unlike `lastChangedT` it never ties with a clock reading taken just
    /// before (coarse clocks on Windows).
    public var changes: Int {
        lock.lock()
        defer { lock.unlock() }
        return _changes
    }

    /// `push(frame, seq=None)`: number the frame (the next number, or `seq`), keep it (dropping the oldest past `size`)
    /// and wake every reader.
    @discardableResult
    public func push(_ frame: Frame, seq: Int? = nil) -> Frame {
        lock.lock()
        _seq = seq ?? _seq + 1
        frame.seq = _seq
        frames.append(frame)
        if frames.count > max(size, 0) { frames.removeFirst(frames.count - max(size, 0)) }
        if frame.changed {
            _lastChangedT = frame.t
            _changes += 1
        }
        let woken = takeWaiters()
        lock.unlock()
        woken.forEach { $0.resume() }
        return frame
    }

    /// `notify()`: wake readers after a kept frame changed in place (its metadata arrived after the pixels): a predicate
    /// may match it now without a new push.
    public func notify() {
        lock.lock()
        let woken = takeWaiters()
        lock.unlock()
        woken.forEach { $0.resume() }
    }

    /// Under the lock: every registered reader is signalled once; the continuations to resume after unlocking.
    private func takeWaiters() -> [CheckedContinuation<Void, Never>] {
        var out: [CheckedContinuation<Void, Never>] = []
        for (id, w) in waiters {
            switch w {
            case .pending: waiters[id] = .signalled
            case .signalled: break
            case .waiting(let c):
                out.append(c)
                waiters.removeValue(forKey: id)
            }
        }
        return out
    }

    /// `latest(n)`: the newest `n` frames, oldest first.
    public func latest(_ n: Int = 1) -> [Frame] {
        lock.lock()
        defer { lock.unlock() }
        return n > 0 ? Array(frames.suffix(n)) : []
    }

    /// `newest()`
    public func newest() -> Frame? {
        lock.lock()
        defer { lock.unlock() }
        return frames.last
    }

    /// `seq`: the number of the newest frame.
    public var seq: Int {
        lock.lock()
        defer { lock.unlock() }
        return _seq
    }

    /// `changed_after(t)`: the first kept frame marked changed with capture time > t.
    public func changedAfter(_ t: Double) -> Frame? {
        lock.lock()
        defer { lock.unlock() }
        return frames.first { $0.changed && $0.t > t }
    }

    private enum Scan {
        case found(Frame)
        case timedOut
        case wait(UInt64, Double)
        case poll(Double)
    }

    /// Under the lock: a matching frame, or the time left (and, without `poll`, a waiter registered in the same hold
    /// of the lock, so a frame cannot arrive in the gap).
    private func scan(_ predicate: (Frame) -> Bool, _ deadline: Double, _ poll: Double?) -> Scan {
        lock.lock()
        defer { lock.unlock() }
        if let f = frames.first(where: predicate) { return .found(f) }
        let remaining = deadline - time()
        if remaining <= 0 { return .timedOut }
        if let poll { return .poll(min(poll, remaining)) }
        nextWaiter += 1
        waiters[nextWaiter] = .pending
        return .wait(nextWaiter, remaining)
    }

    /// `wait_for(predicate, timeout, poll)`: the first kept frame that matches, waiting up to `timeout` seconds for one.
    /// Pass `poll` for predicates that can change without a push.
    public func waitFor(_ predicate: @escaping (Frame) -> Bool, timeout: Double, poll: Double? = nil) async -> Frame? {
        let deadline = time() + timeout
        while true {
            if Task.isCancelled { return nil }
            switch scan(predicate, deadline, poll) {
            case .found(let f): return f
            case .timedOut: return nil
            case .poll(let s): try? await Task.sleep(nanoseconds: UInt64(s * 1e9))
            case .wait(let id, let remaining): await wait(id, remaining)
            }
        }
    }

    /// Hand waiter `id`'s continuation over, or resume it at once when it was signalled before it got here.
    private func install(_ id: UInt64, _ c: CheckedContinuation<Void, Never>) {
        lock.lock()
        if case .pending = waiters[id] {
            waiters[id] = .waiting(c)
            lock.unlock()
            return
        }
        waiters.removeValue(forKey: id)
        lock.unlock()
        c.resume()
    }

    /// Suspend until a push or notify signals waiter `id`, the time runs out, or the task is cancelled.
    private func wait(_ id: UInt64, _ remaining: Double) async {
        let timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, remaining) * 1e9))
            self?.fire(id)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in install(id, c) }
        } onCancel: {
            self.fire(id)
        }
        timer.cancel()
    }

    /// Wake waiter `id` if it is still waiting (its time ran out, or its task was cancelled).
    private func fire(_ id: UInt64) {
        lock.lock()
        let w = waiters[id]
        switch w {
        case .waiting(let c):
            waiters.removeValue(forKey: id)
            lock.unlock()
            c.resume()
        case .pending:
            waiters[id] = .signalled
            lock.unlock()
        default:
            lock.unlock()
        }
    }

    /// `wait_first(timeout)`: any frame.
    public func waitFirst(timeout: Double = 5.0) async -> Frame? {
        await waitFor({ _ in true }, timeout: timeout)
    }

    /// `wait_change_after(t, timeout, client_t)`: the first frame marked changed that shows the screen after an action.
    /// `t` is session time (for a client, when its acknowledgement arrived). With `clientT`, when the client posted the
    /// input on its own clock, a frame whose meta carries `captured` (same clock) is judged by that instead.
    public func waitChangeAfter(_ t: Double, timeout: Double, clientT: Double? = nil) async -> Frame? {
        await waitFor({ $0.changed && STCaptureRing.showsAfter($0, t, clientT) }, timeout: timeout)
    }
}

/// Module-level names of starling/capture/ring.py.
public enum STCaptureRing {
    /// `shows_after(f, t, client_t)`: with `clientT` and a numeric `meta["captured"]`, captured > clientT; else f.t > t.
    public static func showsAfter(_ f: Frame, _ t: Double, _ clientT: Double?) -> Bool {
        if let clientT, let captured = f.meta["captured"] {
            switch captured {
            case .int(let i): return Double(i) > clientT
            case .float(let d): return d > clientT
            default: break
            }
        }
        return f.t > t
    }
}
