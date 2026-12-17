// Audio/Utterance.swift held to the fixture audio_utterance.json (recorded from the Python's audio/utterance.py by
// docs/starling-port/recorders/audio_utterance.py: the Python tests' texts and recordings, every stop word, 2,500
// random texts and every code point alone), plus test_voice_e2e.py's unit checks.

import Foundation
import XCTest
@testable import StarlingBrain

final class AudioUtteranceTests: XCTestCase {
    typealias S = AudioSupport
    typealias U = STAudioUtterance

    func testHeardSpeechMatchesPython() throws {
        let f = try S.load("audio_utterance")
        XCTAssertEqual(f["silence_dbfs"]!.number!, U.silenceDbfs)
        let cases = f["heard_speech"]!.array!
        XCTAssertGreaterThan(cases.count, 500)
        for c in cases {
            let a = c.array!
            XCTAssertEqual(U.heardSpeech(S.build(a[0], f["signals"]), a[1].int!), a[2].bool!, "\(S.label(a[0])) at \(a[1])")
        }
        for s in f["steps"]!.array! {
            XCTAssertEqual(U.heardSpeechStep(s.array![0].int!), s.array![1].int!, "rate \(s.array![0])")
        }
    }

    func testTextsMatchPython() throws {
        let f = try S.load("audio_utterance")
        let rows = f["texts"]!.array!
        XCTAssertGreaterThan(rows.count, 2500)
        var stops = 0
        for r in rows {
            let a = r.array!, t = a[0].string!
            XCTAssertTrue(STPy.eq(U.cleanTranscript(t), a[1].string!), "clean_transcript(\(STPy.repr(t)))")
            XCTAssertTrue(STPy.eq(U._norm(t), a[2].string!), "_norm(\(STPy.repr(t))): \(STPy.repr(U._norm(t)))")
            XCTAssertEqual(U.isStop(t), a[3].bool!, "is_stop(\(STPy.repr(t)))")
            if a[3].bool! { stops += 1 }
        }
        XCTAssertGreaterThan(stops, 200)
        XCTAssertEqual(U.cleanTranscript(nil), f["none"]!.array![0].string!)
        XCTAssertEqual(U.isStop(nil), f["none"]!.array![1].bool!)
    }

    func testStopWordsMatchPython() throws {
        let f = try S.load("audio_utterance")
        let theirs = f["stop_words"]!.array!.map { $0.string! }
        XCTAssertEqual(U.stopWords.count, theirs.count)
        for (a, b) in zip(U.stopWords, theirs) { XCTAssertTrue(STPy.eq(a, b), "\(a) vs \(b)") }
    }

    func testEveryCodePointMatchesPython() throws {
        let f = try S.load("audio_utterance")
        var diff: [UInt32: String] = [:]
        for d in f["norm_diff"]!.array! { diff[UInt32(d.array![0].int!)] = d.array![1].string! }
        let keeps = f["clean_keeps"]!.array!.map { (UInt32($0.array![0].int!), UInt32($0.array![1].int!)) }
        var failures = 0, k = 0
        for cp in Array(UInt32(0)..<0xD800) + Array(UInt32(0xE000)..<0x110000) {
            let s = String(Unicode.Scalar(cp)!)
            let want = diff[cp] ?? s
            while k < keeps.count && keeps[k].1 < cp { k += 1 } // the ranges are sorted
            let kept = k < keeps.count && keeps[k].0 <= cp
            if !STPy.eq(U._norm(s), want) || !STPy.eq(U.cleanTranscript(s), kept ? s : "") {
                failures += 1
                if failures < 20 { XCTFail(String(format: "U+%04X: _norm %@ vs %@", cp, STPy.repr(U._norm(s)), STPy.repr(want))) }
            }
        }
        XCTAssertEqual(failures, 0)
    }

    // MARK: test_voice_e2e.py

    func testSilenceIsNotSpeechButACoughAndAWordAre() throws {
        let f = try S.load("audio_utterance")
        func get(_ name: String) -> [UInt8] { S.b64(f["signals"]![name]!.string!) }
        XCTAssertFalse(U.heardSpeech(get("silence"), 24000))
        XCTAssertFalse(U.heardSpeech([], 24000))
        XCTAssertTrue(U.heardSpeech(get("cough"), 24000)) // loud: left to the transcript check
        XCTAssertTrue(U.heardSpeech(get("en_stop"), 24000))
    }

    func testNoiseTagsAreNotARequest() {
        for t in ["[BLANK_AUDIO]", " [ Silence ] ", "(coughing)", "[gunshot]", "*cough*", "♪ ♪", "...", ""] {
            XCTAssertEqual(U.cleanTranscript(t), "", t)
        }
        XCTAssertEqual(U.cleanTranscript(nil), "")
        XCTAssertEqual(U.cleanTranscript(" Open the notes. [BLANK_AUDIO]"), "Open the notes.")
        XCTAssertEqual(U.cleanTranscript("افتح الملاحظات"), "افتح الملاحظات")
    }

    func testStopWords() {
        for t in ["Stop.", "stop", "STOP!", "Stop, stop.", "please stop", "Starling, stop.", "stop it", "Cancel.",
                  "never mind", "Arrête.", "arrête !", "Arrêtez.", "arrête-toi", "annule", "para", "Stopp!", "pare",
                  "وقف.", "توقف", "توقّف", "قف!", "كفى", "停止。", "やめて", "멈춰", "Стоп!", "रुको"] {
            XCTAssertTrue(U.isStop(t), t)
        }
    }

    func testNotStopWords() {
        for t in ["stop the timer", "open the stopwatch", "type stop", "cancel my subscription", "para el correo",
                  "arrête la musique", "توقف عن التشغيل الآن واغلق النافذة", "[BLANK_AUDIO]", "", "Open the notes fixture"] {
            XCTAssertFalse(U.isStop(t), t)
        }
    }
}
