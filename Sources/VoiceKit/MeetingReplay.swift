import AVFoundation
import Combine
import Foundation

/// Plays a saved meeting back: both sides together (the call and your microphone), from any line, at the speed you
/// choose, saying which line is being said so the transcript can follow along.
@MainActor
public final class MeetingReplay: ObservableObject {
    @Published public private(set) var playing = false
    /// Seconds into the meeting.
    @Published public private(set) var time: Double = 0
    @Published public private(set) var duration: Double = 0
    /// The meeting loaded (its id), when it has sound.
    @Published public private(set) var loaded: String?
    @Published public var speed: Float = 1 {
        didSet { if playing { player.rate = speed } }
    }

    /// How loud, 0…1 (checks play silently).
    public var volume: Float {
        get { player.volume }
        set { player.volume = newValue }
    }

    /// Starting a line this much before its first word, so the word isn't clipped.
    public static let leadIn = 0.2

    private let player = AVPlayer()
    private var observer: Any?
    private var ended: AnyCancellable?

    public init() {
        player.actionAtItemEnd = .pause
    }

    /// Loads a meeting's sound (both sides mixed); false when it has none.
    @discardableResult
    public func load(_ record: MeetingRecord) async -> Bool {
        if loaded == record.id { return true }
        stop()
        guard let root = MeetingRecord.folder else { return false }
        let composition = AVMutableComposition()
        var longest = CMTime.zero
        for side in ["call", "you"] {
            guard let url = record.audioURL(side, under: root) else { continue }
            let asset = AVURLAsset(url: url)
            guard let source = try? await asset.loadTracks(withMediaType: .audio).first,
                  let length = try? await asset.load(.duration),
                  let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { continue }
            try? track.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: source, at: .zero)
            longest = CMTimeMaximum(longest, length)
        }
        guard longest > .zero else { return false }
        let item = AVPlayerItem(asset: composition)
        // Speech stays clear when faster or slower.
        item.audioTimePitchAlgorithm = .timeDomain
        player.replaceCurrentItem(with: item)
        duration = longest.seconds
        time = 0
        loaded = record.id
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] now in
            MainActor.assumeIsolated { self?.time = now.seconds }
        }
        ended = NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.playing = false } }
        return true
    }

    /// Plays from a line (a moment before its first word).
    public func play(_ line: MeetingRecord.Line) {
        play(from: line.t - Self.leadIn)
    }

    public func play(from seconds: Double) {
        let at = CMTime(seconds: max(0, min(seconds, duration)), preferredTimescale: 600)
        time = at.seconds
        player.seek(to: at, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            // (A seek replaced by a newer one finishes false: the newer one plays.)
            guard finished else { return }
            Task { @MainActor in
                guard let self else { return }
                self.player.playImmediately(atRate: self.speed)
                self.playing = true
            }
        }
    }

    public func toggle() {
        if playing {
            pause()
        } else {
            play(from: time >= duration - 0.2 ? 0 : time)
        }
    }

    public func pause() {
        player.pause()
        playing = false
    }

    /// Moves to `seconds`, playing on if it was playing.
    public func seek(to seconds: Double) {
        if playing {
            play(from: seconds)
        } else {
            time = max(0, min(seconds, duration))
            player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    public func skip(_ seconds: Double) { seek(to: time + seconds) }

    public func stop() {
        player.pause()
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
        ended = nil
        player.replaceCurrentItem(with: nil)
        playing = false
        loaded = nil
        time = 0
        duration = 0
    }
}
