import XCTest
@testable import MurmurVoice

/// What's said of an answer, in which language, and how its numbers are read.
final class SpokenTextTests: XCTestCase {
    private func said(_ answer: String) -> String? { SpokenText.line(for: answer)?.text }

    func testOnlyWhatsForTheEarIsSaid() {
        XCTAssertEqual(said("**Done.** I saved it as `notes.md` 🎉"), "Done. I saved it as notes.md.")
        XCTAssertEqual(said("## Three things\n- First one\n- Second one.\n1. Third"), "Three things. First one. Second one. Third.")
        XCTAssertEqual(said("See [the pull request](https://github.com/a/b/pull/3) or https://www.example.com/a/b?c=1"),
                       "See the pull request or example.com.")
        XCTAssertEqual(said("Here's the table:\n\n| a | b |\n|---|---|\n| 1 | 2 |"), "Here's the table. 1: 2.")
        XCTAssertEqual(said("Run this:\n```\nrm -rf build\n```\nThen open it."), "Run this. Then open it.")
        XCTAssertEqual(said("It's 3 * 4 * 5, and snake_case_name stays"), "It's 3 * 4 * 5, and snake_case_name stays.")
        XCTAssertNil(said("```\nlet a = 1\n```"))
        XCTAssertNil(said("🎉"))
        XCTAssertEqual(said("Press ⇧⌘Space, or ⌘C."), "Press Shift Command Space, or Command C.")
        XCTAssertNil(said("  \n"))
    }

    /// 29 Dec 2026: of a heading over a long paragraph, only the heading was said.
    func testAllOfALongAnswerIsSaid() throws {
        let paragraph = "The new rules change how small firms report their income, " + String(repeating: "with a simpler form and a later deadline, ", count: 12) + "from January."
        let line = try XCTUnwrap(SpokenText.line(for: "**Top story today**\n\n\(paragraph)\n\n- Fees are lower.\n- A helpline opens.\n\nShould I save it?"))
        XCTAssertEqual(line.text, "Top story today. \(paragraph) Fees are lower. A helpline opens. Should I save it?")
        XCTAssertFalse(line.shortened)
        let endless = try XCTUnwrap(SpokenText.line(for: String(repeating: "This is a sentence of a very long report. ", count: 400) + "Shall I go on?"))
        XCTAssertTrue(endless.shortened)
        XCTAssertLessThan(endless.text.count, SpokenText.longest + 40)
        XCTAssertTrue(endless.text.hasSuffix("Shall I go on?"))
    }

    func testATableIsReadRowByRow() {
        XCTAssertEqual(said("Best phones\n| Phone | Price | Battery |\n|:--|--:|---|\n| Pixel 9 | ₹64,999 | 4,700 mAh |\n| **Galaxy** | | 4,000 mAh |\nThat's all."),
                       "Best phones. Pixel 9: Price ₹64,999, Battery 4,700 mAh. Galaxy: Battery 4,000 mAh. That's all.")
        XCTAssertEqual(said("| Day | Sky |\n|---|---|\n| Monday | Rain |"), "Monday: Rain.")
    }

    func testPartsForAVoiceService() {
        let text = (1...50).map { "Sentence number \($0) is here." }.joined(separator: " ")
        let parts = SpokenText.parts(text, most: 200)
        XCTAssertEqual(parts.joined(separator: " "), text)
        XCTAssertTrue(parts.allSatisfy { $0.count <= 200 })
        XCTAssertEqual(SpokenText.parts(String(repeating: "word ", count: 100) + "end.", most: 90).joined(separator: " "), String(repeating: "word ", count: 100) + "end.")
    }

    func testWhatWasWrittenOnScreenIsPartOfTheAnswer() {
        XCTAssertEqual(SpokenText.together("The battery is at 80%.", "Battery level"), "The battery is at 80%.\nBattery level")
        XCTAssertEqual(SpokenText.together("**It's 24 degrees** and cloudy.", "It's 24 degrees and cloudy."), "It's 24 degrees and cloudy.")
        XCTAssertEqual(SpokenText.together("It's 24 degrees.", "It's 24 degrees. Rain later."), "It's 24 degrees. Rain later.")
        XCTAssertEqual(SpokenText.together("", "Done."), "Done.")
        XCTAssertEqual(SpokenText.together("Three files.", ""), "Three files.")
    }

    func testAbbreviationsDontEndASentence() {
        XCTAssertEqual(SpokenText.sentences("Dr. Rao called at 4 p.m. today. Rs. 500 is due."), ["Dr. Rao called at 4 p.m. today.", "Rs. 500 is due."])
    }

    func testTheLanguage() {
        for english in ["Your meeting is at 4.", "The main door is to the left, so go in.", "I sent it to Aaj Tak's news desk and the team.",
                        "Hi, are the logs so big?", "Done.", "Order one plate of bahut good biryani for the party."] {
            XCTAssertEqual(SpokenText.language(of: english), "en", english)
        }
        for hindi in ["आपकी मीटिंग चार बजे है।", "Aapki meeting char baje hai.", "Kya main mail bhej doon?", "Maine file save kar di hai.",
                      "Priya ka message aaya hai, reply karna hai kya?", "Ho gaya."] {
            XCTAssertEqual(SpokenText.language(of: hindi), "hi", hindi)
        }
        XCTAssertEqual(SpokenText.language(of: "உங்கள் கூட்டம் நான்கு மணிக்கு"), "ta")
        XCTAssertEqual(SpokenText.language(of: "ನಿಮ್ಮ ಸಭೆ ನಾಲ್ಕು ಗಂಟೆಗೆ"), "kn")
    }

    func testNumbersAsAPersonReadsThem() {
        let read: [(String, String)] = [
            ("₹1,50,000", "one lakh fifty thousand rupees"),
            ("$20", "twenty dollars"),
            ("1,284 players", "one thousand two hundred eighty four players"),
            ("18%", "eighteen percent"),
            ("99.5%", "ninety nine point five percent"),
            ("3 files", "three files"),
        ]
        for (written, words) in read { XCTAssertEqual(SpokenNumbers.words(written), words) }
        XCTAssertEqual(SpokenNumbers.words("Nothing to change here."), "Nothing to change here.")
        // Whatever it is, no digit is left for the voice to stumble over.
        for text in ["at 4:30 PM on 5 January 2027", "version 1.13.3 (build 42)", "+91 98765 43210", "OTP 481920", "2/3 of 10 km/h", "0x1F", "a1b2c3"] {
            let words = SpokenNumbers.words(text)
            XCTAssertNil(words.rangeOfCharacter(from: .decimalDigits), "\(text) → \(words)")
        }
    }
}
