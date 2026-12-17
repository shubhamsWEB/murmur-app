// Port of starling/brain/stream_guard.py (Starling @ e369e3e, MIT; scripts/licenses/screen-agent-LICENSE.txt): run each
// streamed line once.
//
// A planner's reply reaches the brain as text deltas, and the brain runs each command line as soon as it is complete.
// Transports can hand over the same text twice: a chunk delivered again, chunks out of order, a reconnect or a retried
// turn that starts the reply over. Without a guard the parser would see `click 10 20` twice and click twice.
//
// Providers that can see repeats yield `Delta`s (text plus its offset in the reply and the attempt it belongs to).
// `StreamGuard` turns them back into the reply's text, in order and once:
//
// - a chunk the brain already has (same offset, same text) is dropped;
// - a chunk that arrives ahead of a gap waits until the gap is filled;
// - a new attempt passes on only the text beyond what already ran, after checking that it starts with that text. A
//   new attempt that disagrees with lines that already ran is a different plan: the guard says so (`diverged`) and the
//   turn stops, so the planner looks at the screen again instead of running half of two plans.
//
// Plain text deltas carry no position and pass through unchanged: the model may write the same line twice on purpose.
// Offsets and lengths count code points, as Python counts a `str`.

import Foundation

public enum STBrainStreamGuard {
    /// MAX_PENDING: chunks waiting for a gap; beyond this the stream is broken.
    public static let MAX_PENDING = 256
}

public final class StreamGuard {
    private var passed: [Unicode.Scalar] = []
    public private(set) var attempt = 0
    private var got: [Unicode.Scalar] = []
    private var pending: [Int: [Unicode.Scalar]] = [:]
    /// Chunks dropped as already seen.
    public private(set) var repeats = 0
    /// Chunks that waited for an earlier one.
    public private(set) var reordered = 0
    /// Attempts after the first.
    public private(set) var restarts = 0
    /// Why the stream cannot be trusted.
    public private(set) var diverged: String?

    static let differentText = "the same part of the reply arrived with different text"
    static let startedOver = "the model started its reply over with different lines"

    public init() {}

    /// What was passed on: the reply as the parser sees it.
    public var text: String { String(String.UnicodeScalarView(passed)) }

    /// Chunks still waiting for a gap that was never filled.
    public var missing: Int { pending.count }

    /// The new text to pass on ("" when the chunk adds nothing yet).
    public func feed(_ chunk: StreamChunk) -> String {
        if diverged != nil { return "" }
        switch chunk {
        case .text(let t):
            got.append(contentsOf: t.unicodeScalars)
            return emit()
        case .delta(let d):
            return feed(d.text, offset: d.offset, attempt: d.attempt)
        }
    }

    /// `feed(Delta(text, offset, attempt))`.
    public func feed(_ text: String, offset o: Int, attempt a: Int) -> String {
        if diverged != nil { return "" }
        if a < attempt {
            repeats += 1  // a late chunk from an attempt that was replaced
            return ""
        }
        if a > attempt {
            attempt = a
            restarts += 1
            got = []
            pending.removeAll()
        }
        if o < 0 { return stop("a chunk with a negative offset") }
        let s = Array(text.unicodeScalars)
        let end = o + s.count
        let have = got.count
        if end <= have {
            if !got[o..<end].elementsEqual(s) { return stop(Self.differentText) }
            repeats += 1
            return ""
        }
        if o > have {
            if let p = pending[o] {
                if p != s { return stop(Self.differentText) }
                repeats += 1
                return ""
            }
            if pending.count >= STBrainStreamGuard.MAX_PENDING { return stop("too many chunks out of order") }
            pending[o] = s
            reordered += 1
            return ""
        }
        if !got[o...].elementsEqual(s[..<(have - o)]) { return stop(Self.differentText) }
        got.append(contentsOf: s[(have - o)...])
        drain()
        return emit()
    }

    private func drain() {
        while !pending.isEmpty {
            let have = got.count
            let ready = pending.keys.filter { $0 <= have }.sorted()
            if ready.isEmpty { return }
            for o in ready {
                let s = pending.removeValue(forKey: o) ?? []
                let n = got.count
                if o + s.count <= n {
                    if !got[o..<(o + s.count)].elementsEqual(s) {
                        _ = stop(Self.differentText)
                        return
                    }
                    continue
                }
                if !got[o...].elementsEqual(s[..<(n - o)]) {
                    _ = stop(Self.differentText)
                    return
                }
                got.append(contentsOf: s[(n - o)...])
            }
        }
    }

    /// The part of this attempt beyond what already ran, once this attempt agrees with everything that ran.
    private func emit() -> String {
        if diverged != nil { return "" }
        let n = passed.count
        if got.count <= n {
            if !passed[..<got.count].elementsEqual(got) { return stop(Self.startedOver) }
            return ""
        }
        if !got[..<n].elementsEqual(passed) { return stop(Self.startedOver) }
        let new = String(String.UnicodeScalarView(got[n...]))
        passed = got
        return new
    }

    private func stop(_ why: String) -> String {
        diverged = why
        pending.removeAll()
        return ""
    }
}
