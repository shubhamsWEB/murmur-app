import AppKit
import ApplicationServices
import CoreGraphics

/// The mouse, moved the way a person moves it: the pointer glides to a place (pages see it pass over things and
/// arrive), rests, clicks, hovers or drags. Every event is a real one from the system (`cghidEventTap`), so web pages
/// treat it as the user's own (`isTrusted`), which a script's `element.click()` never is: React and Vue menus,
/// drop-downs and editors that ignore script clicks answer these.
///
/// The user stays in charge: moving the mouse while Murmur moves it stops the gesture (`userTookOver`), and so does
/// stopping the command. Once a button is pressed it is always let go, whatever happens. Keys the user is holding
/// don't ride along on Murmur's clicks; only the ones asked for do.
///
/// Positions are global screen points, top-left origin, as Accessibility gives them.
@MainActor
public enum Pointer {
    public enum Button: Sendable { case left, right }

    /// What the pointer is doing, for whoever shows it (the app draws Murmur's bird riding on the pointer while
    /// Murmur moves it). `finished` comes a moment after the last movement; `hidden` at once, before Murmur checks
    /// what's under a point (the bird mustn't be what's there).
    public enum Motion: Sendable, Equatable {
        case moving(CGPoint)
        case resting(CGPoint)
        case pressing(CGPoint)
        case finished
        case hidden
    }

    /// Told of every movement, press and rest Murmur makes with the pointer.
    public static var observer: (@MainActor (Motion) -> Void)?
    /// Why the last gesture didn't happen or stopped part-way, in words for the model; nil when it went through.
    public private(set) static var problem: String?
    /// The last gesture stopped because the user moved the mouse: the command should stop and wait for them.
    public private(set) static var userTookOver = false
    /// Marks Murmur's own events, so anything watching input can tell them from the user's.
    public static let eventMark: Int64 = 0x4D55_524D
    private static var lastNotice = Date.distantPast
    private static var finishing: Task<Void, Never>?

    private static func tell(_ motion: Motion) {
        guard observer != nil else { return }
        observer?(motion)
        lastNotice = Date()
        // One task watches for the end, not one per step.
        guard finishing == nil else { return }
        finishing = Task { @MainActor in
            while Date().timeIntervalSince(Pointer.lastNotice) < 1.4 {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            Pointer.finishing = nil
            Pointer.observer?(.finished)
        }
    }

    /// Clears `userTookOver` once the command has stopped for it (the next command starts afresh).
    public static func acknowledge() {
        userTookOver = false
        problem = nil
    }

    /// Takes the bird off the screen at once (before a check of what's under a point).
    public static func stepAside() {
        observer?(.hidden)
    }

    /// Where the pointer is now (top-left origin).
    public static var position: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    /// Whether Murmur may move the pointer (Accessibility, which lets it post events).
    public static var permitted: Bool { AXIsProcessTrusted() || CGPreflightPostEventAccess() }

    /// The points a glide from `start` to `end` passes, eased (slow, fast, slow) like a hand: about one every 12
    /// points, 6 at least and 40 at most, ending exactly at `end`.
    nonisolated public static func path(from start: CGPoint, to end: CGPoint) -> [CGPoint] {
        let distance = hypot(end.x - start.x, end.y - start.y)
        guard distance >= 2 else { return [end] }
        let steps = min(40, max(6, Int(distance / 12)))
        return (1...steps).map { step in
            let t = Double(step) / Double(steps)
            let eased = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
            return CGPoint(x: start.x + (end.x - start.x) * eased, y: start.y + (end.y - start.y) * eased)
        }
    }

    /// "cmd", "shift+option", "command, control": the keys held during a click or drag.
    nonisolated public static func modifiers(_ said: String) -> CGEventFlags {
        var flags: CGEventFlags = []
        for word in said.lowercased().split(whereSeparator: { " ,+-".contains($0) }) {
            switch word {
            case "cmd", "command", "⌘": flags.insert(.maskCommand)
            case "shift", "⇧": flags.insert(.maskShift)
            case "option", "opt", "alt", "⌥": flags.insert(.maskAlternate)
            case "ctrl", "control", "⌃": flags.insert(.maskControl)
            default: break
            }
        }
        return flags
    }

    /// Whether the pointer is where Murmur last put it (within `slack` points of one of `recent`): if not, the user
    /// moved the mouse.
    nonisolated static func stillOurs(_ now: CGPoint, recent: [CGPoint], slack: CGFloat = 12) -> Bool {
        recent.isEmpty || recent.contains { hypot($0.x - now.x, $0.y - now.y) <= slack }
    }

    // MARK: Gestures

    /// Moves the pointer to `point` through the points on the way. False when it couldn't (no permission), the
    /// command was stopped, or the user moved the mouse (`problem` says which).
    @discardableResult
    public static func glide(to point: CGPoint) async -> Bool {
        problem = nil
        userTookOver = false
        guard permitted else {
            problem = "Murmur can't move the pointer: it needs Accessibility permission (System Settings → Privacy & "
                + "Security → Accessibility)."
            return false
        }
        let source = CGEventSource(stateID: .combinedSessionState)
        var recent: [CGPoint] = []
        for step in path(from: position, to: point) {
            if Task.isCancelled { problem = "Stopped."; return false }
            if !stillOurs(position, recent: recent) { return tookOver() }
            post(.mouseMoved, at: step, source: source, flags: [])
            recent = Array((recent + [step]).suffix(2))
            tell(.moving(step))
            try? await Task.sleep(nanoseconds: 7_000_000)
        }
        tell(.resting(point))
        return true
    }

    /// Glides to `point` and clicks: `count` 2 is a double-click, 3 a triple-click (a paragraph or line selected);
    /// `modifiers` are held throughout (⌘-click opens a link in a new tab, ⇧-click extends a selection), and only
    /// those: keys the user happens to be holding are left out. False when it didn't click (`problem`).
    @discardableResult
    public static func click(at point: CGPoint, count: Int = 1, button: Button = .left,
                             modifiers: CGEventFlags = []) async -> Bool {
        guard await glide(to: point) else { return false }
        try? await Task.sleep(nanoseconds: 60_000_000)
        if Task.isCancelled { problem = "Stopped."; return false }
        if !stillOurs(position, recent: [point]) { return tookOver() }
        let source = CGEventSource(stateID: .combinedSessionState)
        let (down, up): (CGEventType, CGEventType) = button == .right ? (.rightMouseDown, .rightMouseUp)
            : (.leftMouseDown, .leftMouseUp)
        tell(.pressing(point))
        // Once pressed, the presses finish (a stop mid-way would leave a button down, or half a double-click).
        for click in 1...max(1, min(3, count)) {
            post(down, at: point, source: source, flags: modifiers, clicks: click, button: button)
            await hold(12_000_000)
            post(up, at: point, source: source, flags: modifiers, clicks: click, button: button)
            await hold(50_000_000)
        }
        tell(.resting(point))
        return true
    }

    /// Glides to `point` and rests there, so whatever opens on hover (a menu, a toolbar, a tooltip, reactions) opens.
    @discardableResult
    public static func hover(at point: CGPoint, rest seconds: Double = 0.8) async -> Bool {
        guard await glide(to: point) else { return false }
        // A small settle, as a hand never stops dead: some pages wait for a second movement before opening.
        let source = CGEventSource(stateID: .combinedSessionState)
        for nudge in [CGPoint(x: point.x + 1, y: point.y), point] {
            try? await Task.sleep(nanoseconds: 40_000_000)
            post(.mouseMoved, at: nudge, source: source, flags: [])
        }
        try? await Task.sleep(nanoseconds: UInt64(min(5, max(0.1, seconds)) * 1_000_000_000))
        if !stillOurs(position, recent: [point, CGPoint(x: point.x + 1, y: point.y)]) { return tookOver() }
        return true
    }

    /// Presses at `start`, moves to `end` with the button held (past the few points apps wait for before a drag
    /// begins, then the whole way in small steps) and lets go: drag and drop, a slider, a selection of text, a
    /// window or a file. One event source for the whole gesture, as Finder needs. Stopped part-way (the command,
    /// or the user moving the mouse), the button is let go where the pointer is, and it says so.
    @discardableResult
    public static func drag(from start: CGPoint, to end: CGPoint, modifiers: CGEventFlags = []) async -> Bool {
        guard await glide(to: start) else { return false }
        try? await Task.sleep(nanoseconds: 80_000_000)
        if Task.isCancelled { problem = "Stopped."; return false }
        if !stillOurs(position, recent: [start]) { return tookOver() }
        let source = CGEventSource(stateID: .combinedSessionState)
        post(.leftMouseDown, at: start, source: source, flags: modifiers, clicks: 1)
        tell(.pressing(start))
        var last = start
        func letGo(_ why: String?) async -> Bool {
            post(.leftMouseUp, at: last, source: source, flags: modifiers, clicks: 1)
            tell(.resting(last))
            await hold(300_000_000)
            if let why { problem = why; return false }
            return true
        }
        await hold(150_000_000)
        // Past the drag threshold first, toward the end.
        let distance = max(1, hypot(end.x - start.x, end.y - start.y))
        let lead = CGPoint(x: start.x + (end.x - start.x) / distance * 6, y: start.y + (end.y - start.y) / distance * 6)
        post(.leftMouseDragged, at: lead, source: source, flags: modifiers, clicks: 1)
        var recent = [start, lead]
        last = lead
        await hold(60_000_000)
        for step in path(from: lead, to: end) {
            if Task.isCancelled { return await letGo("Stopped part-way through the drag; the button was let go.") }
            if !stillOurs(position, recent: recent) {
                userTookOver = true
                return await letGo("Stopped: the user moved the mouse during the drag (the button was let go). Wait "
                    + "for them: say what happened and stop.")
            }
            post(.leftMouseDragged, at: step, source: source, flags: modifiers, clicks: 1)
            recent = Array((recent + [step]).suffix(2))
            last = step
            tell(.moving(step))
            await hold(14_000_000)
        }
        // Rest over the target before letting go: drop targets highlight and accept only once hovered.
        await hold(200_000_000)
        post(.leftMouseDragged, at: end, source: source, flags: modifiers, clicks: 1)
        last = end
        await hold(60_000_000)
        return await letGo(nil)
    }

    // MARK: Events

    private static func post(_ type: CGEventType, at point: CGPoint, source: CGEventSource?, flags: CGEventFlags,
                             clicks: Int = 0, button: Button = .left) {
        let mouseButton: CGMouseButton = button == .right ? .right : .left
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
                                  mouseButton: mouseButton) else { return }
        if clicks > 0 { event.setIntegerValueField(.mouseEventClickState, value: Int64(clicks)) }
        // Always set: otherwise the event takes the keys the user is holding right now (Option, Fn, the hotkey).
        event.flags = flags
        event.setIntegerValueField(.eventSourceUserData, value: eventMark)
        event.post(tap: .cghidEventTap)
    }

    private static func tookOver() -> Bool {
        userTookOver = true
        problem = "Stopped: the user moved the mouse, so they're using the Mac. Don't go on; say what's done so far "
            + "and that they can say \"continue\"."
        return false
    }

    /// A wait a stopped command can't cut short: inside a gesture, once a button is down.
    private static func hold(_ nanoseconds: UInt64) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(nanoseconds))) { done.resume() }
        }
    }
}
