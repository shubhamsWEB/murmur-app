import Foundation

// Small decisions in how Murmur sees and clicks, kept apart from the Mac's own frameworks so they can be tested
// anywhere. Each is here because a real task went wrong without it (27 Dec: a job application form drawn on a canvas).

/// Pages drawn on a canvas (Flutter web: job portals, dashboards, admin panels) share nothing through Accessibility
/// until their hidden "Enable accessibility" button is pressed, as a screen reader presses it. Until then the page
/// reads as a couple of hundred characters and every spot on it is an unnamed "element".
public enum CanvasPage {
    /// The name Flutter gives that button, in every language.
    public static func isSleeper(_ name: String?) -> Bool {
        name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "enable accessibility"
    }
}

/// Whether a click is "the same thing again": the guard that stops a third click on something that did nothing twice.
public enum ClickRepeat {
    /// What a click is counted under. A thing with a name ("button “Send”") is itself wherever it's clicked. A thing
    /// without one ("element", "group": all a canvas page has) is only the same thing near the same spot: counted by
    /// name alone, two clicks anywhere on such a page blocked every other spot on it.
    public static func key(what: String, x: Double, y: Double, window: String) -> String {
        let named = what.contains("“")
        let spot = named ? "" : " @\(Int((x / 24).rounded(.down))),\(Int((y / 24).rounded(.down)))"
        return what + spot + " · " + window
    }
}

/// Whether two small grey pictures of a window differ enough to say something changed on screen: for pages where
/// Accessibility can't tell (a canvas looks the same to it before and after a menu opens).
public enum PixelChange {
    /// More than `share` of the pixels moved by more than `step` of 255. A blinking caret or a hover tint stays
    /// under it; a menu, a picker, a dialog or a new page goes well over.
    public static func differs(_ a: [UInt8], _ b: [UInt8], step: Int = 24, share: Double = 0.008) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return a.count != b.count }
        var moved = 0
        for index in a.indices where abs(Int(a[index]) - Int(b[index])) > step { moved += 1 }
        return Double(moved) / Double(a.count) > share
    }
}

/// How well a control's words match what was asked for.
public enum LabelMatch {
    /// 4 the same, 3 starting with it as a word ("sent 3" for "sent"), 2 starting with it, 1 containing it as a
    /// word, or containing it at all when it's long enough to be nothing else (part of an address: "verifyemail
    /// mode=verifyemail" inside a link whose next character is "&"); 0 not at all.
    public static func score(_ words: String, _ want: String) -> Int {
        guard !words.isEmpty, !want.isEmpty else { return 0 }
        if words == want { return 4 }
        if words.hasPrefix(want + " ") { return 3 }
        if words.hasPrefix(want) { return 2 }
        if (" " + words + " ").contains(" " + want + " ") { return 1 }
        if want.count >= 12, words.contains(want) { return 1 }
        return 0
    }
}
