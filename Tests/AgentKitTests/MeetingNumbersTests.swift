import XCTest
@testable import AgentKit

/// Numbers in a meeting's transcript, in Hindi and English.
final class MeetingNumbersTests: XCTestCase {
    private func check(_ pairs: [(String, String)], line: UInt = #line) {
        for (said, written) in pairs { XCTAssertEqual(MeetingNumbers.write(said), written, said, line: line) }
    }

    /// The lines of the 22 Dec call that came out as words.
    func testDigitsReadOutInHindi() {
        check([("सात, एक तीन।", "713।"), ("ज़ीरो सिक्स एट।", "068।"), ("सात नौ सात।", "797।"), ("छह डबल सात नौ।", "6779।"),
               ("एक, एक, तीन कहिए।", "1, 1, 3 कहिए।"), ("जीरो छह आठ।", "068।"), ("नौ शून्य आठ।", "908।"), ("७९७", "797")])
    }

    func testDigitsReadOutInEnglishAndHinglish() {
        check([("my number is nine eight double four five", "my number is 98445"), ("the code is seven one three.", "the code is 713."),
               ("mera number nau aath saat che", "mera number 9876")])
    }

    func testAmountsInHindi() {
        check([("पच्चीस लोग आए", "25 लोग आए"), ("दो लाख पचास हज़ार रुपये", "2,50,000 रुपये"), ("ढाई लाख", "2,50,000"),
               ("डेढ़ घंटे", "1.5 घंटे"), ("पांच सौ रुपये", "500 रुपये"), ("दस प्रतिशत", "10%"), ("साढ़े तीन बजे मिलते हैं", "3:30 बजे मिलते हैं"),
               ("पौने चार बजे", "3:45 बजे"), ("एक हज़ार दो सौ पचास", "1250"), ("पांच बजे", "5 बजे"), ("pachas hazaar", "50,000"),
               ("सवा लाख", "1,25,000")])
    }

    func testEnglishAsDictationWritesIt() {
        check([("twenty five people", "25 people"), ("version one point three", "version 1.3"), ("ten percent", "10%")])
    }

    func testWordsThatArentFiguresStay() {
        for text in ["एक आदमी आया था", "दो तीन लोग आएंगे", "मुझे दो", "I have two kids", "so what do we do", "no one knows",
                     "इंटरनेट एक्सेस टू द कार।", "let's do that", "the bees and the tees", "मैं आ रहा हूँ।"] {
            XCTAssertEqual(MeetingNumbers.write(text), text)
        }
    }
}
