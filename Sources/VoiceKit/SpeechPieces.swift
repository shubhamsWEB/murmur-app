import Foundation

/// A long recording in pieces a speech model can hear whole, each cut at the quietest moment near its end: between
/// words, not in one. Sarvam takes up to 30 seconds a request (SarvamAudio); Parakeet hears 15 seconds at a time
/// (ParakeetTranscriber).
public enum SpeechPieces {
    /// The pieces of `samples` (at `rate`), in order, covering all of it: none longer than `longest` seconds, each
    /// cut at the quietest 100 ms between `earliest` and `longest` seconds into it. A recording no longer than
    /// `longest` is one piece.
    public static func cuts(_ samples: [Float], longest: Double, earliest: Double, rate: Double = 16_000) -> [Range<Int>] {
        let most = Int(longest * rate), least = Int(earliest * rate)
        guard samples.count > most else { return samples.isEmpty ? [] : [0..<samples.count] }
        let window = max(1, Int(0.1 * rate))   // quietness measured over 100 ms
        var pieces: [Range<Int>] = []
        var start = 0
        while samples.count - start > most {
            var best = start + most, quietest = Float.greatestFiniteMagnitude
            var position = start + least
            while position + window <= start + most {
                var energy: Float = 0
                for i in position..<(position + window) { energy += samples[i] * samples[i] }
                if energy < quietest { quietest = energy; best = position + window / 2 }
                position += window / 2
            }
            pieces.append(start..<best)
            start = best
        }
        pieces.append(start..<samples.count)
        return pieces
    }
}
