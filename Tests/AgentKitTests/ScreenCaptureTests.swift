import Foundation
import Testing
@testable import AgentKit

/// "Screenshot this email, hide what's private, and put it in a LinkedIn post" (15 Dec, 19:02–19:11): the screenshot
/// tool only opened macOS's toolbar, no tool attached a file, and tabs couldn't be found by name. What can be checked
/// without a screen: what gets covered on the picture, and that the two tools are always offered.
struct ScreenCaptureTests {
    private func found(_ text: String, in line: String) -> [String] {
        CoverText.ranges(of: text, in: line).map { String(line[$0]) }
    }

    @Test func coversTheWordsAsShown() {
        #expect(found("shubhama664@gmail.com", in: "to shubhama664@gmail.com, 7:02 PM") == ["shubhama664@gmail.com"])
        // Case, and how a picture's reading spaces things.
        #expect(found("Shubham Agrawal", in: "Hi SHUBHAM  AGRAWAL, you're in") == ["SHUBHAM  AGRAWAL"])
        #expect(found("₹1,50,000", in: "credits worth ₹1,50,000 over 6 months") == ["₹1,50,000"])
        // Every place it shows.
        #expect(found("Murmur", in: "Murmur, welcome. Murmur is in.").count == 2)
        #expect(found("not there", in: "nothing of the kind").isEmpty)
        #expect(found("", in: "anything").isEmpty)
        // Punctuation in the text is itself, not a pattern.
        #expect(found("a.b (c)", in: "see a.b (c) here") == ["a.b (c)"])
        #expect(found("a.b", in: "axb").isEmpty)
    }

    /// 15 Dec, 20:26–20:28: the amounts in the Sarvam email were asked for three ways and none was covered.
    @Test func coversWhatAPictureReads() {
        let mail = "₹1,50,000 in API credits over 6 months (₹25,000/month, auto-disbursed with zero effort needed"
        let misread = "%1,50,000 in API credits over 6 months (*25,000/month, auto-disbursed"
        #expect(found("₹1,50,000 API credits", in: mail) == ["₹1,50,000"])
        #expect(found("₹1,50,000 in API credits", in: misread) == ["%1,50,000 in API credits"])
        #expect(found("₹25,000/month", in: mail) == ["₹25,000/month"])
        #expect(found("₹25,000 per month", in: mail) == ["₹25,000"])
        #expect(found("₹25,000/month", in: misread) == ["*25,000/month"])
        // A long phrase that wraps: the line that's all of one piece of it.
        #expect(found("₹1,50,000 in API credits over 6 months (₹25,000/month, auto-disbursed with zero effort needed from your side)",
                      in: "credits over 6 months (₹25,000/month, auto-disbursed") == ["credits over 6 months (₹25,000/month, auto-disbursed"])
        // A number isn't part of a longer one.
        #expect(found("98765", in: "ref 1987654").isEmpty)
        // 16 Dec, 01:08: the rupee sign read as a digit ("71,50,000"), so ₹1,50,000 was left showing.
        #expect(found("₹1,50,000", in: "• 71,50,000 in API credits over 6 months") == ["71,50,000"])
        #expect(found("1,50,000", in: "71,50,000 in API").isEmpty)
    }

    /// A lone sign or common word isn't covered everywhere it shows; amounts are checked by their digits.
    @Test func whatCountsAsAnItem() {
        #expect(CoverText.list("₹1,50,000\n₹\ncredits\nShubham Agrawal\n9617874449\nemail addresses")
                == ["₹1,50,000", "Shubham Agrawal", "9617874449", "email addresses"])
        #expect(CoverText.digits(of: "₹1,50,000") == "150000")
        #expect(CoverText.digits(of: "Shubham") == nil)
    }

    @Test func coversEveryOneOfAKind() {
        #expect(found("email addresses", in: "from ana@sarvam.ai to shubhama664@gmail.com")
                == ["ana@sarvam.ai", "shubhama664@gmail.com"])
        #expect(found("amounts", in: "₹1,50,000 in credits, or $2,000") == ["₹1,50,000", "$2,000"])
        #expect(found("phone numbers", in: "call +91 98765 43210 today") == ["+91 98765 43210"])
        #expect(found("email addresses", in: "no address here").isEmpty)
    }

    @Test func hideIsAList() {
        #expect(CoverText.list("shubhama664@gmail.com\n₹1,50,000") == ["shubhama664@gmail.com", "₹1,50,000"])
        #expect(CoverText.list("email addresses; amounts") == ["email addresses", "amounts"])
        #expect(CoverText.list("  ") == [])
        // A comma is part of an amount, not a separator.
        #expect(CoverText.list("₹1,50,000") == ["₹1,50,000"])
    }

    @MainActor @Test func whatToCapture() {
        #expect(ScreenCapture.Target("") == .window)
        #expect(ScreenCapture.Target("window") == .window)
        #expect(ScreenCapture.Target("the email") == .window)
        #expect(ScreenCapture.Target("screen") == .screen)
        #expect(ScreenCapture.Target("full screen") == .screen)
        #expect(ScreenCapture.Target("select") == .choose)
        #expect(ScreenCapture.Target("an area") == .choose)
    }

    /// Both are offered on every command, to the small local model too: a request rarely says "attach".
    @MainActor @Test func alwaysOffered() {
        #expect(ToolGroup.core.contains("screenshot"))
        #expect(ToolGroup.core.contains("attach_file"))
        #expect(ToolGroup.of("screenshot") == nil)
        let names = CommandAgent.tools(helpers: []).map(\.name)
        #expect(names.contains("screenshot"))
        #expect(names.contains("attach_file"))
    }
}
