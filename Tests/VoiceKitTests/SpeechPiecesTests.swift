import Foundation
import Testing
@testable import VoiceKit

/// Long dictations in pieces a speech model hears whole: Parakeet's under its 15-second window, cut at pauses.
struct SpeechPiecesTests {
    /// Speech-like audio (loud) with a 0.4 s pause at each of `quietAt` seconds.
    func audio(seconds: Double, quietAt: [Double]) -> [Float] {
        var samples = (0..<Int(seconds * 16_000)).map { Float(sin(Double($0) * 0.05)) * 0.5 }
        for at in quietAt {
            for i in Int(at * 16_000)..<min(samples.count, Int((at + 0.4) * 16_000)) { samples[i] = 0 }
        }
        return samples
    }

    func parakeetPieces(_ samples: [Float]) -> [Range<Int>] {
        SpeechPieces.cuts(samples, longest: ParakeetTranscriber.pieceSeconds, earliest: ParakeetTranscriber.earliestCut)
    }

    @Test func aDictationUpTo14SecondsGoesWhole() {
        let samples = audio(seconds: 14, quietAt: [5])
        #expect(parakeetPieces(samples) == [0..<samples.count])
        #expect(parakeetPieces([]).isEmpty)
    }

    @Test func aLongDictationIsCutAtItsPauses() {
        let samples = audio(seconds: 40, quietAt: [9, 21, 33])
        let pieces = parakeetPieces(samples)
        #expect(pieces.count == 4)
        #expect(pieces.first?.lowerBound == 0 && pieces.last?.upperBound == samples.count)
        for (a, b) in zip(pieces, pieces.dropFirst()) { #expect(a.upperBound == b.lowerBound) }
        // Each cut lands inside a pause, never in speech.
        for (piece, pause) in zip(pieces.dropLast(), [9.0, 21.0, 33.0]) {
            let cut = Double(piece.upperBound) / 16_000
            #expect(cut > pause && cut < pause + 0.4)
        }
    }

    /// Every piece, with the silence before it and the half second after, fits Parakeet's one window (240,000
    /// samples), so FluidAudio never has to cut and stitch it.
    @Test func everyPieceFitsOneWindow() {
        let samples = audio(seconds: 95, quietAt: [])   // no pauses at all: cuts land wherever is quietest
        let pieces = parakeetPieces(samples)
        #expect(pieces.count >= 7)
        for piece in pieces {
            #expect(piece.count + ParakeetTranscriber.edgeSilence + ParakeetTranscriber.trailingSilence <= 240_000)
            #expect(Double(piece.count) / 16_000 >= ParakeetTranscriber.earliestCut || piece == pieces.last)
        }
    }

    /// Sarvam's pieces are the same cutter at its own sizes.
    @Test func sarvamCutsTheSameWay() {
        let samples = audio(seconds: 70, quietAt: [24, 49])
        #expect(SarvamAudio.pieces(samples) == SpeechPieces.cuts(samples, longest: 28, earliest: 15))
    }
}
