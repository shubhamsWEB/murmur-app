import XCTest
#if canImport(VoiceKit)
@testable import VoiceKit
#else
@testable import Meet
#endif

/// Any language (Phase 4): telling a line's language, settling and switching a side's, picking who transcribes it,
/// checking that an AI's reply is a translation, and showing translated lines.
final class MeetingLanguageTests: XCTestCase {
    func testScriptsAndCodes() {
        XCTAssertEqual(MeetingLanguage.script("नमस्ते, आप कैसे हैं?"), .devanagari)
        XCTAssertEqual(MeetingLanguage.script("வணக்கம் எப்படி இருக்கிறீர்கள்"), .tamil)
        XCTAssertEqual(MeetingLanguage.script("こんにちは、元気ですか"), .kana, "kana with kanji is Japanese")
        XCTAssertEqual(MeetingLanguage.script("你好，你今天好吗"), .han)
        XCTAssertEqual(MeetingLanguage.script("안녕하세요 반갑습니다"), .hangul)
        XCTAssertEqual(MeetingLanguage.script("Hello there, 2026"), .latin)
        XCTAssertNil(MeetingLanguage.script("1234 ?!"))
        XCTAssertEqual(MeetingLanguage.detect("வணக்கம் எப்படி இருக்கிறீர்கள் நண்பரே"), "ta")
        XCTAssertEqual(MeetingLanguage.detect("안녕하세요 오늘 회의를 시작하겠습니다"), "ko")
        XCTAssertNil(MeetingLanguage.detect("ठीक है"), "two words: too short to tell")
        XCTAssertEqual(MeetingLanguage.base("hi-IN"), "hi")
        XCTAssertEqual(MeetingLanguage.base("od-IN"), "or")
        XCTAssertEqual(MeetingLanguage.sarvamCode("or"), "od-IN")
        XCTAssertEqual(MeetingLanguage.sarvamCode("ta"), "ta-IN")
        XCTAssertNil(MeetingLanguage.sarvamCode("es"))
        XCTAssertEqual(MeetingLanguage.name("hi-IN"), "Hindi")
    }

    func testThreeLinesSettleAndTwoSwitch() {
        var side = MeetingLanguage.Tracker()
        XCTAssertNil(side.observe("hi-IN"))
        XCTAssertNil(side.observe(nil), "a line too short to tell changes nothing")
        XCTAssertNil(side.observe("hi"))
        XCTAssertNil(side.observe("en"), "not three in a row")
        XCTAssertNil(side.observe("hi"))
        XCTAssertNil(side.observe("hi"))
        XCTAssertEqual(side.observe("hi"), .settled("hi"))
        XCTAssertEqual(side.settled, "hi")
        XCTAssertNil(side.observe("en"), "one line in English doesn't switch")
        XCTAssertNil(side.observe("hi"), "and a Hindi line after it starts again")
        XCTAssertNil(side.observe("en"))
        XCTAssertNil(side.observe("ta"), "two lines that disagree with each other don't switch")
        XCTAssertEqual(side.observe("ta"), .switched(from: "hi", to: "ta"))
        XCTAssertEqual(side.settled, "ta")
    }

    func testWhoTranscribesALanguage() {
        let all = MeetingLanguage.Available(sarvam: true, openai: true, multilingual: true, hinglish: true)
        let none = MeetingLanguage.Available(sarvam: false, openai: false, multilingual: false, hinglish: false)
        XCTAssertNil(MeetingLanguage.engine(for: "en", current: .english, available: all))
        XCTAssertEqual(MeetingLanguage.engine(for: "hi", current: .english, available: all), .sarvam)
        XCTAssertEqual(MeetingLanguage.engine(for: "hi", current: .english,
                                              available: .init(sarvam: false, openai: true, multilingual: true, hinglish: true)),
                       .hinglish)
        XCTAssertEqual(MeetingLanguage.engine(for: "ta", current: .english,
                                              available: .init(sarvam: false, openai: true, multilingual: true, hinglish: true)),
                       .openai, "Tamil without Sarvam: OpenAI, not Hinglish")
        XCTAssertEqual(MeetingLanguage.engine(for: "es", current: .english, available: all), .otherLanguages)
        XCTAssertNil(MeetingLanguage.engine(for: "es", current: .otherLanguages, available: all))
        XCTAssertNil(MeetingLanguage.engine(for: "hi", current: .sarvam, available: all))
        XCTAssertEqual(MeetingLanguage.engine(for: "ja", current: .english, available: all), .openai)
        XCTAssertNil(MeetingLanguage.engine(for: "ja", current: .english, available: none), "nothing on hand: stays")
        XCTAssertNil(MeetingLanguage.engine(for: "ja", current: .openai, available: all))
    }

    func testRepliesThatArentTranslationsAreTurnedDown() {
        let line = "क्या आप कल तक बिलिंग टेस्ट पूरा कर सकते हैं?"
        XCTAssertEqual(MeetingTranslate.cleaned("Can you finish the billing test by tomorrow?", source: line),
                       "Can you finish the billing test by tomorrow?")
        XCTAssertEqual(MeetingTranslate.cleaned("\"Can you finish the billing test by tomorrow?\"", source: line),
                       "Can you finish the billing test by tomorrow?")
        XCTAssertEqual(MeetingTranslate.cleaned("Translation: Can you finish it by tomorrow?", source: line),
                       "Can you finish it by tomorrow?")
        XCTAssertNil(MeetingTranslate.cleaned("I'm sorry, I can't translate that.", source: line))
        XCTAssertNil(MeetingTranslate.cleaned("Here is the translation: Can you finish it?", source: line))
        XCTAssertNil(MeetingTranslate.cleaned("Sure! The line means: can you finish the billing test by tomorrow? It is a polite request asking a colleague about their schedule for the billing work and whether it can be done.", source: line))
        XCTAssertNil(MeetingTranslate.cleaned(line, source: line), "the line itself back isn't a translation")
        XCTAssertNil(MeetingTranslate.cleaned("Can you finish it?\nAlternatively: Could you complete it?", source: line))
        XCTAssertNil(MeetingTranslate.cleaned("  ", source: line))
        XCTAssertTrue(MeetingTranslate.system("Hello there", from: "en", to: "hi", terms: "Acme: the customer")
            .hasSuffix("The line:\nHello there"))
        XCTAssertTrue(MeetingTranslate.sarvamTakes(from: "hi", to: "en"))
        XCTAssertFalse(MeetingTranslate.sarvamTakes(from: "es", to: "en"))
        XCTAssertFalse(MeetingTranslate.sarvamTakes(from: "en", to: "en"))
    }

    func testTranslatedLinesShowAsChosen() {
        let start = Date(timeIntervalSince1970: 1_795_510_805)
        let record = MeetingRecord(id: "r", started: start, ended: start.addingTimeInterval(20), lines: [
            .init(id: 0, t: 0, end: 3, side: "them", voice: 1, text: "नमस्ते, आप कैसे हैं?", lang: "hi",
                  translation: "Hello, how are you?"),
            .init(id: 1, t: 4, end: 6, side: "you", text: "I'm well, thanks.", lang: "en"),
        ], voices: [.init(voice: 1, number: 1, name: "Priya")])
        let zone = TimeZone(identifier: "Asia/Kolkata")!
        let both = MeetingExport.markdown(record, timeZone: zone, show: .both)
        XCTAssertTrue(both.contains("**14:30:05 Priya:** नमस्ते, आप कैसे हैं?\n↳ *Hello, how are you?*"), both)
        XCTAssertTrue(both.contains("**14:30:09 You:** I'm well, thanks."))
        XCTAssertTrue(MeetingExport.markdown(record, timeZone: zone, show: .translation).contains("**14:30:05 Priya:** Hello, how are you?"))
        XCTAssertTrue(MeetingExport.markdown(record, timeZone: zone, show: .original).contains("**14:30:05 Priya:** नमस्ते, आप कैसे हैं?\n\n"))
        XCTAssertEqual(MeetingExport.srt(record, show: .both).components(separatedBy: "\n").prefix(4).joined(separator: "\n"),
                       "1\n00:00:00,000 --> 00:00:03,000\nPriya: नमस्ते, आप कैसे हैं?\nHello, how are you?")
        XCTAssertTrue(record.matches("how are you"), "translations are searched too")
        let data = try! MeetingRecord.encoder.encode(record)
        XCTAssertEqual(try! MeetingRecord.decoder.decode(MeetingRecord.self, from: data), record)
    }

    func testTheMeasuredEchoGate() {
        // Headphones: the microphone is as quiet while the call speaks as when it doesn't.
        var headphones = EchoMeter()
        for i in 0..<200 { headphones.add(micLevel: 0.12 + Float(i % 3) * 0.01, callSpeaking: i % 2 == 0) }
        XCTAssertEqual(headphones.ratio ?? 0, 1, accuracy: 0.15)
        XCTAssertFalse(headphones.speakersReach)
        // Speakers: 0.2 on the meter's scale is 10 dB, about three times louder, while they speak.
        var speakers = EchoMeter()
        for i in 0..<200 { speakers.add(micLevel: i % 2 == 0 ? 0.32 : 0.12, callSpeaking: i % 2 == 0) }
        XCTAssertGreaterThan(speakers.ratio ?? 0, 2.5)
        XCTAssertTrue(speakers.speakersReach)
        XCTAssertNil(EchoMeter().ratio, "nothing to say before ten seconds of each")
        // Half their words, said back by the microphone: kept normally, the call's on speakers.
        let theirs = ["We should move the launch to the first of February and tell the customers next week"]
        let mine = "move the launch to the first of February okay sounds right to me then"
        XCTAssertNotNil(MeetingText.withoutEcho(mine, theirs: theirs))
        XCTAssertNil(MeetingText.withoutEcho(mine, theirs: theirs, strict: true))
    }
}
