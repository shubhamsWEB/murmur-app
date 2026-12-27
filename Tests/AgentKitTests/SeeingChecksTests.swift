import XCTest
@testable import AgentKit

/// The small decisions in how Murmur sees and clicks, each from a task that went wrong (27 Dec: a job application form
/// drawn on a canvas, where 14 of 16 clicks landed on an unnamed "element" and 10 more were refused as repeats).
final class SeeingChecksTests: XCTestCase {
    func testACanvasPagesWayInIsKnownByItsName() {
        XCTAssertTrue(CanvasPage.isSleeper("Enable accessibility"))
        XCTAssertTrue(CanvasPage.isSleeper(" enable accessibility\n"))
        XCTAssertFalse(CanvasPage.isSleeper("Enable notifications"))
        XCTAssertFalse(CanvasPage.isSleeper("Accessibility"))
        XCTAssertFalse(CanvasPage.isSleeper(nil))
    }

    func testAnUnnamedThingIsOnlyTheSameThingNearTheSameSpot() {
        func key(_ what: String, _ x: Double, _ y: Double) -> String { ClickRepeat.key(what: what, x: x, y: y, window: "Form") }
        // Two fields on a canvas, both "element": different things.
        XCTAssertNotEqual(key("element", 796, 745), key("element", 673, 459))
        XCTAssertNotEqual(key("element", 639, 371), key("element", 760, 371))
        // The same spot, give or take the pointer's wobble: the same thing.
        XCTAssertEqual(key("element", 796, 745), key("element", 800, 748))
        // A named thing is itself wherever it's clicked, and another window's is another thing.
        XCTAssertEqual(key("button “Send”", 100, 100), key("button “Send”", 900, 500))
        XCTAssertNotEqual(key("button “Send”", 100, 100), ClickRepeat.key(what: "button “Send”", x: 100, y: 100, window: "Other"))
    }

    func testWhetherAWindowLooksDifferent() {
        let before = [UInt8](repeating: 240, count: 128 * 72)
        XCTAssertFalse(PixelChange.differs(before, before))
        // A caret, a hover tint: a few pixels.
        var caret = before
        for index in 0..<6 { caret[4000 + index] = 20 }
        XCTAssertFalse(PixelChange.differs(before, caret))
        // A menu opening: a block of the window.
        var menu = before
        for row in 20..<50 { for column in 40..<70 { menu[row * 128 + column] = 60 } }
        XCTAssertTrue(PixelChange.differs(before, menu))
        // Slightly different shades everywhere (a video frame's noise) isn't a change; a different size is.
        XCTAssertFalse(PixelChange.differs(before, before.map { $0 - 10 }))
        XCTAssertTrue(PixelChange.differs(before, Array(before.dropLast(128))))
        XCTAssertFalse(PixelChange.differs([], []))
    }

    func testWhereScreenshotsGoWhenNothingWasChosen() {
        // On Murmur Cloud its vision model looks, unless the user chose otherwise; elsewhere, the Mac's own.
        XCTAssertEqual(VisionText.mode(stored: nil, onMurmurCloud: true), .cloud)
        XCTAssertEqual(VisionText.mode(stored: nil, onMurmurCloud: false), .local)
        XCTAssertEqual(VisionText.mode(stored: "local", onMurmurCloud: true), .local, "a choice is kept")
        XCTAssertEqual(VisionText.mode(stored: "off", onMurmurCloud: true), .off)
        XCTAssertEqual(VisionText.mode(stored: "cloud", onMurmurCloud: false), .cloud)
        XCTAssertEqual(VisionText.mode(stored: "nonsense", onMurmurCloud: true), .cloud)
    }

    func testAVisionModelsAnswerBecomesAPlaceOnTheScreenshot() {
        // Murmur Cloud's model and the Mac's are asked the same way: 0 to 1000 across and down.
        let point = VisionText.location(in: #"{"x": 251, "y": 238}"#)
        XCTAssertEqual(point?.x, 251)
        let pixels = VisionText.pixels(relativeX: 251, y: 238, width: 640, height: 400)
        XCTAssertEqual(pixels.x, 161)
        XCTAssertEqual(pixels.y, 95)
        XCTAssertNil(VisionText.location(in: #"{"none": true}"#))
        XCTAssertEqual(VisionText.inPixels("The Save button is at (888, 892).", width: 640, height: 400), "The Save button is at (568, 357).")
    }

    func testMurmurCloudsModelIsAskedInPixelsAndAnswersInPixels() {
        // What GLM 5.3 Flash said for "the Save & Next button" on a 1280×800 form whose button spans 1044–1224 by 680–744.
        let prompt = VisionText.locatePrompt("the Save & Next button", width: 1280, height: 800)
        XCTAssertTrue(prompt.contains("1280 pixels wide and 800 pixels tall"))
        XCTAssertFalse(prompt.contains("1000"))
        let said = VisionText.location(in: #"{"x": 1140, "y": 715}"#)
        let place = VisionText.inside(x: said?.x ?? 0, y: said?.y ?? 0, width: 1280, height: 800)
        XCTAssertEqual(place.x, 1140)
        XCTAssertEqual(place.y, 715)
        XCTAssertTrue((1044...1224).contains(place.x) && (680...744).contains(place.y))
        // A number past the edge is kept on the picture.
        XCTAssertEqual(VisionText.inside(x: 1400, y: -3, width: 1280, height: 800).x, 1279)
        XCTAssertEqual(VisionText.inside(x: 1400, y: -3, width: 1280, height: 800).y, 0)
        // The look's question says which scale to answer in.
        XCTAssertTrue(VisionText.answerPrompt(app: "Chrome", window: "Form", question: "Where is Save?", text: nil, pixels: (1280, 800))
            .contains("the image is 1280 wide and 800 tall"))
        XCTAssertTrue(VisionText.answerPrompt(app: "Chrome", window: "Form", question: "Where is Save?", text: nil)
            .contains("from 0 to 1000"))
    }

    func testWordsMatchAControl() {
        XCTAssertEqual(LabelMatch.score("sent", "sent"), 4)
        XCTAssertEqual(LabelMatch.score("sent 3", "sent"), 3)
        XCTAssertEqual(LabelMatch.score("sentiment", "sent"), 2)
        XCTAssertEqual(LabelMatch.score("all sent mail", "sent"), 1)
        XCTAssertEqual(LabelMatch.score("consent", "sent"), 0)
        // Part of an address, as a model quotes it from the page: found inside the link's words.
        XCTAssertEqual(LabelMatch.score("https //jobs example com/ verifyemail mode=verifyemail& oobcode=abc", "verifyemail mode=verifyemail"), 1)
        XCTAssertEqual(LabelMatch.score("", "sent"), 0)
    }
}
