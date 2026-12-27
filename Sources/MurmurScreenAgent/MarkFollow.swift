import Foundation

/// Where to draw a mark whose thing can move: on it while it stands still, not at all while it moves or is out of
/// view. Until 27 Dec a mark was drawn once, where the thing had been when the screen was read, and stayed there while
/// the page moved on under it.
public struct MarkFollow: Equatable, Sendable {
    /// Where it is drawn now; nil: not drawn.
    public private(set) var shown: CGRect?
    private var last: CGRect?
    private var still = 0

    /// Looks in a row at the same place before it's drawn there (at fifteen a second: an eighth of a second).
    public static let settled = 2

    public init(_ rect: CGRect? = nil) {
        shown = rect
        last = rect
        still = rect == nil ? 0 : Self.settled
    }

    /// One look at where the thing is (nil: gone or out of view). True when what's drawn changed.
    @discardableResult
    public mutating func look(_ now: CGRect?) -> Bool {
        let before = shown
        guard let now else {
            last = nil
            still = 0
            shown = nil
            return before != nil
        }
        if let last, Self.same(last, now) { still += 1 } else { still = 0 }
        last = now
        if let shown, Self.same(shown, now) { return false }
        shown = still >= Self.settled ? now : nil
        return shown != before
    }

    public static func same(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 1.5 && abs(a.minY - b.minY) < 1.5 && abs(a.width - b.width) < 1.5 && abs(a.height - b.height) < 1.5
    }
}
