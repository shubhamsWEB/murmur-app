// Live's microphone, looked at once a second. Twice on 27 Dec Live went deaf without a word: the Mac stopped playing
// sound, the microphone went back from voice processing to the plain one, and nothing was heard again until Live was
// stopped (the audio engine stops by itself when the sound device's setup changes, and nothing was watching). What
// each look calls for is decided here, apart from the microphone itself.

import Foundation

/// What the microphone delivered since the last look. Written from the microphone's thread, read from the main one.
public final class MicPulse: @unchecked Sendable {
    public struct Seen: Equatable, Sendable {
        /// Buffers of sound that arrived.
        public var buffers = 0
        /// Every one of them was digital silence (not a quiet room: exactly nothing).
        public var onlySilence = true
        /// One of them was as loud as someone speaking.
        public var loud = false
        public init(buffers: Int = 0, onlySilence: Bool = true, loud: Bool = false) {
            self.buffers = buffers
            self.onlySilence = onlySilence
            self.loud = loud
        }
    }

    /// `AudioLevel.level` at about -28 dBFS: speech at the microphone measured -17 to -23, the room -52.
    public static let speaking = 0.44

    private let lock = NSLock()
    private var seen = Seen()

    public init() {}

    /// One buffer's level, 0 to 1 (0: digital silence).
    public func note(level: Double) {
        lock.lock()
        seen.buffers += 1
        if level > 0 { seen.onlySilence = false }
        if level >= Self.speaking { seen.loud = true }
        lock.unlock()
    }

    /// What arrived since the last take.
    public func take() -> Seen {
        lock.lock()
        defer { seen = Seen(); lock.unlock() }
        return seen
    }
}

/// Keeps looks a second apart. While a "Go ahead?" question is open the main thread is busy and the looks queue up; when
/// it's answered they all run at once. The first finds the sound that arrived meanwhile and the rest find nothing, which
/// read as a dead microphone: a question left open for nine seconds ended Live, and the task that had asked it (28 Dec).
public struct LookPace: Sendable {
    /// Less than this since the last look: one that was held up, with nothing to say.
    public static let least = 0.6
    private var last: Double?

    public init() {}

    /// Whether a look at `now` (seconds on a clock that doesn't jump) is one to act on.
    public mutating func due(_ now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
        if let last, now - last < Self.least { return false }
        last = now
        return true
    }
}

public struct MicWatch: Sendable {
    public enum Verdict: Equatable, Sendable {
        case fine
        /// Start the microphone again (as it is, voice processing or plain): why, for the log.
        case restart(String)
        /// Nothing has arrived for `giveUpAfter` seconds, however often it was started again.
        case lost
        /// Sound as loud as speech keeps arriving and the speech service has answered nothing: connect again.
        case reconnect
    }

    /// Looks in a row of nothing but digital silence from the plain microphone before one fresh start.
    public static let silentLooks = 4
    /// Looks without sound before each fresh start in turn (the last one from there on): the sound device can be busy
    /// for a while as it changes hands. Until 28 Dec three starts in a minute ended Live, and the task with it.
    public static let waits = [2, 2, 3, 5]
    /// Seconds without any sound at all before Live says the microphone is gone.
    public static let giveUpAfter = 120
    /// Fresh starts after which the microphone is left plain: voice processing may be what stops it.
    public static let plainAfter = 2
    /// Looks with speech-loud sound, and seconds without a word from the speech service, before connecting again.
    public static let loudLooks = 6
    public static let unansweredSeconds = 12.0
    public static let reconnectsAllowed = 2

    /// Looks without sound: since the last fresh start, and altogether.
    private var stalled = 0
    public private(set) var deaf = 0
    private var silent = 0
    private var silenceTried = false
    private var restarts = 0
    private var healthy = 0
    private var loud = 0
    private var reconnects = 0

    public init() {}

    /// `plain`: the plain microphone (voice processing gives exact silence between words by design).
    /// `answered`: the speech service sent something since the last look; `quietFor`: seconds since it last did.
    public mutating func look(_ seen: MicPulse.Seen, plain: Bool, answered: Bool, quietFor: Double) -> Verdict {
        if seen.buffers == 0 {
            healthy = 0
            silent = 0
            stalled += 1
            deaf += 1
            guard stalled >= Self.waits[min(restarts, Self.waits.count - 1)] else { return .fine }
            stalled = 0
            guard deaf < Self.giveUpAfter else { return .lost }
            return again("no sound arrived for \(deaf) s")
        }
        stalled = 0
        deaf = 0
        healthy += 1
        if healthy >= 60 { restarts = 0 }
        if plain, seen.onlySilence {
            silent += 1
            if silent >= Self.silentLooks, !silenceTried {
                silenceTried = true
                silent = 0
                return again("nothing but silence for \(Self.silentLooks) s")
            }
        } else {
            silent = 0
        }
        if answered { loud = 0 } else if seen.loud { loud += 1 }
        if loud >= Self.loudLooks, quietFor >= Self.unansweredSeconds, reconnects < Self.reconnectsAllowed {
            reconnects += 1
            loud = 0
            return .reconnect
        }
        return .fine
    }

    private mutating func again(_ why: String) -> Verdict {
        restarts += 1
        return .restart(why)
    }

    /// It has stopped more than once lately: start it plain, and leave it so for a while.
    public var keepPlain: Bool { restarts >= Self.plainAfter }
}
