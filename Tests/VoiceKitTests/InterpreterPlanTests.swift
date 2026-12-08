import XCTest
#if canImport(VoiceKit)
@testable import VoiceKit
#else
@testable import Meet
#endif

/// Speaking translated into the call (Phase 5): which voice speaks a language, what Sarvam's voice is sent, and how
/// the sound test judges what the call received.
final class InterpreterPlanTests: XCTestCase {
    func testWhichVoiceSpeaksALanguage() {
        XCTAssertEqual(InterpreterPlan.voice(for: "hi-IN", sarvamKey: true, openaiCompatible: true), .sarvam)
        XCTAssertEqual(InterpreterPlan.voice(for: "en", sarvamKey: true, openaiCompatible: false), .sarvam, "Indian English")
        XCTAssertEqual(InterpreterPlan.voice(for: "hi", sarvamKey: false, openaiCompatible: true), .openaiCompatible)
        XCTAssertEqual(InterpreterPlan.voice(for: "es", sarvamKey: true, openaiCompatible: false), .mac)
        XCTAssertEqual(InterpreterPlan.voice(for: "ur", sarvamKey: true, openaiCompatible: false), .mac,
                       "Urdu isn't one of Sarvam's voices")
        let body = InterpreterPlan.sarvamBody("नमस्ते", language: "hi", speaker: "priya")
        XCTAssertEqual(body["target_language_code"] as? String, "hi-IN")
        XCTAssertEqual(body["speaker"] as? String, "priya")
        XCTAssertEqual(body["speech_sample_rate"] as? Int, 16_000)
        XCTAssertNil(InterpreterPlan.sarvamBody("Hi", language: "en", speaker: nil)["speaker"])
    }

    func testTheSoundTest() {
        let silence = [Float](repeating: 0, count: 16_000)
        XCTAssertNil(InterpreterPlan.firstSound(silence))
        var voice = silence
        for i in 8_000..<16_000 { voice[i] = 0.2 * sin(Float(i) * 0.3) }
        XCTAssertEqual(InterpreterPlan.firstSound(voice), 8_000)
        XCTAssertFalse(InterpreterPlan.clips(voice))
        XCTAssertTrue(InterpreterPlan.clips(voice.map { $0 * 10 > 1 ? 1 : $0 * 10 }))
        XCTAssertEqual(InterpreterPlan.heard("क्या हम लॉन्च एक फरवरी को कर सकते हैं", sent: "क्या हम लॉन्च एक फरवरी को कर सकते हैं?"), 1)
        XCTAssertEqual(InterpreterPlan.heard("can we move the launch", sent: "can we move the launch to February"), 5.0 / 7, accuracy: 0.001)
        XCTAssertEqual(InterpreterPlan.verdict(heardShare: 0.92, delay: 1.84, clipped: false),
                       "The call heard 92% of it, starting 1.8 s after you let go.")
        XCTAssertTrue(InterpreterPlan.verdict(heardShare: 0, delay: nil, clipped: false).hasPrefix("The call heard nothing"))
    }
}
