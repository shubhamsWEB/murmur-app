// Keeps the Mac's own sound out of Live's microphone. While another app plays through speakers the microphone can
// hear (a film, a video, music), Live's microphone runs with macOS's voice processing, which takes that sound out as
// it does on a call; the rest of the time it's the plain microphone, which a speech model hears a quiet voice
// better on. Headphones need none of it: the microphone doesn't hear them.

#if canImport(AVFoundation)
import AVFoundation
import Foundation
import StarlingClient

@MainActor
public final class EchoGuard {
    /// What the Mac is playing now, as the app sees it.
    public struct Sound: Equatable, Sendable {
        /// Another app is playing sound.
        public var playing: Bool
        /// It comes out where the microphone can hear it (speakers, a monitor), not headphones.
        public var audible: Bool
        /// Voice processing can take it out (not with a Bluetooth microphone or speaker, where it costs sound quality).
        public var cancellable: Bool

        public init(playing: Bool = false, audible: Bool = true, cancellable: Bool = true) {
            self.playing = playing
            self.audible = audible
            self.cancellable = cancellable
        }

        public var reachesMicrophone: Bool { playing && audible }
    }

    private let mic: MicStreamer
    private let sound: () -> Sound
    private let log: (String) -> Void
    private var timer: Timer?
    private var quietSince: Date?
    /// Looks in a row that found another app playing, and when voice processing last went on.
    private var playingLooks = 0
    private var switchedOn: Date?
    /// Voice processing didn't start on this microphone: not tried again this session.
    private var failed = false
    /// The microphone has been stopping: no switching until then.
    private var plainUntil = Date.distantPast
    /// The microphone hasn't started again for `giveUpAfter` seconds.
    public var lost: () -> Void = {}
    /// Whether this starts a stopped microphone again itself (Sarvam's Live watches its own with `MicWatch`).
    public var restartsMic = true
    private var stoppedLooks = 0
    private var pace = LookPace()
    /// Whether the Mac's own sound is being taken out now.
    public var cancelling: Bool { mic.cancelsEcho }
    /// Whether another app's sound reaches the microphone now (by the last look).
    public private(set) var hearsTheMac = false

    /// Seconds of quiet before going back to the plain microphone (a pause between two videos keeps it on).
    static let quietBeforePlain = 8.0
    /// Seconds without switching after the microphone didn't come back.
    static let plainFor = 60.0

    public init(mic: MicStreamer, sound: @escaping () -> Sound, log: @escaping (String) -> Void) {
        self.mic = mic
        self.sound = sound
        self.log = log
    }

    public func start() {
        guard timer == nil else { return }
        look()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.look() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// The microphone keeps stopping: leave it plain for a minute.
    public func leavePlain() {
        plainUntil = Date().addingTimeInterval(Self.plainFor)
        switchedOn = nil
        playingLooks = 0
    }

    private func look() {
        guard pace.due() else { return }
        let now = sound()
        hearsTheMac = now.reachesMicrophone
        // It didn't come back after a switch (another app was taking the device): tried again, not given up.
        guard mic.running else {
            guard restartsMic else { return }
            stoppedLooks += 1
            guard stoppedLooks % 3 == 0 else { return }
            if mic.restart(echoCancelling: false) {
                log("live: the microphone is back after \(stoppedLooks) s")
                stoppedLooks = 0
            } else if stoppedLooks >= MicWatch.giveUpAfter {
                stop()
                lost()
            }
            return
        }
        stoppedLooks = 0
        // Voice processing went on and no sound has come since: this microphone goes silent with it. Back to the plain one.
        if mic.cancelsEcho, let since = switchedOn, Date().timeIntervalSince(since) >= 2 {
            switchedOn = nil
            if mic.buffers == 0 {
                failed = true
                log("live: the microphone went silent with the Mac's sound taken out; back to the plain microphone")
                change(to: false)
                return
            }
        }
        if now.reachesMicrophone, now.cancellable {
            quietSince = nil
            playingLooks += 1
            // Two looks running: a notification's ping isn't worth a second of lost speech.
            if playingLooks >= 2, !mic.cancelsEcho, !failed, Date() >= plainUntil { change(to: true) }
        } else {
            playingLooks = 0
            guard mic.cancelsEcho else { return }
            let since = quietSince ?? Date()
            quietSince = since
            if Date().timeIntervalSince(since) >= Self.quietBeforePlain { change(to: false) }
        }
    }

    private func change(to on: Bool) {
        quietSince = nil
        var back = mic.restart(echoCancelling: on)
        // The device can be busy for a moment as it changes hands: once more, on the plain microphone.
        if !back { back = mic.restart(echoCancelling: false) }
        guard back else {
            log("live: the microphone (\(mic.inputName)) didn't start again after switching "
                + "(\(mic.echoProblem ?? "no reason given")); trying again")
            leavePlain()
            return
        }
        if on, !mic.cancelsEcho {
            failed = true
            log("live: the Mac is playing sound, but this microphone can't take it out "
                + "(\(mic.echoProblem ?? "voice processing didn't start")); listening goes by voice and wording alone")
        } else if on {
            switchedOn = Date()
            log("live: the Mac is playing sound; taking it out of the microphone")
        } else {
            switchedOn = nil
            log("live: back to the plain microphone")
        }
    }
}

/// A few seconds of someone's voice, for Live to know them by ("Teach Murmur my voice", "Add a person").
@MainActor
public enum VoiceSample {
    /// Records the microphone for `seconds`, at 16 kHz. Empty when the microphone couldn't start.
    public static func record(seconds: Double, level: @escaping (Float) -> Void = { _ in }) async -> [Float] {
        let mic = MicStreamer()
        let tape = HeardTape()
        mic.onChunk = { chunk in tape.append(SarvamRealtime.resample24to16(chunk)) }
        mic.onLevel = { value in Task { @MainActor in level(Float(value)) } }
        do { try mic.start() } catch { return [] }
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        mic.stop()
        return tape.last(seconds) ?? []
    }
}
#endif
