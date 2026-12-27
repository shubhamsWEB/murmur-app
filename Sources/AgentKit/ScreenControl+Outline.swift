import AppKit
import ApplicationServices
import Foundation

/// The window in front as one list in reading order (`ScreenOutline`), read through Accessibility.
extension ScreenControl {
    /// Asked of every element in one go: one message to the app instead of eight.
    private static let asked = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue",
        kAXValueAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute,
    ] as [String]

    /// What an element answered; a question it has no answer to is nil.
    private static func answers(_ element: AXUIElement) -> [CFTypeRef?] {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, asked as CFArray, AXCopyMultipleAttributeOptions(), &values)
                == .success, let list = values as? [AnyObject], list.count == asked.count
        else { return asked.map { value(element, $0) } }
        return list.map { item in
            if CFGetTypeID(item) == AXValueGetTypeID(), AXValueGetType(item as! AXValue) == .axError { return nil }
            return item is NSNull ? nil : item
        }
    }

    /// Reads `window` from the top down. `glance`: only what's in view, in a third of a second.
    static func outline(of window: AXUIElement, glance: Bool, budget: Int, seconds: Double? = nil)
        -> (outline: ScreenOutline.Outline<AXUIElement>, sleeper: AXUIElement?, areas: [(area: AXUIElement, size: CGFloat)]) {
        let started = Date()
        var sleeper: AXUIElement?
        var areas: [(area: AXUIElement, size: CGFloat)] = []
        var kids: [AXUIElement] = []   // of the element asked about last: they came with its answers

        func info(_ node: AXUIElement) -> ScreenOutline.Info {
            let got = answers(node)
            func words(_ index: Int) -> String? {
                let text = (got[index] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return text?.isEmpty == false ? String(text!.prefix(2000)) : nil
            }
            kids = got[8] as? [AXUIElement] ?? []
            let role = words(0) ?? ""
            let subrole = words(1)
            var box: CGRect?
            if let at = got[6], let size = got[7], CFGetTypeID(at) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() {
                var point = CGPoint.zero
                var extent = CGSize.zero
                AXValueGetValue(at as! AXValue, .cgPoint, &point)
                AXValueGetValue(size as! AXValue, .cgSize, &extent)
                box = CGRect(origin: point, size: extent)
            }
            var name = words(2) ?? words(3) ?? words(4)
            let field = role == "AXTextField" || role == "AXTextArea" || role == "AXComboBox"
            // A button or link without a name of its own is called by the words in it.
            if name == nil, !field, ScreenOutline.kinds[role] != nil || role == "AXHeading" { name = label(node, role: role) }
            var state: String?
            if ["AXCheckBox", "AXRadioButton"].contains(role) || ["AXSwitch", "AXToggle"].contains(subrole ?? "") {
                state = PageLines.toggleState((got[5] as? NSNumber)?.intValue)
            }
            let secret = subrole == "AXSecureTextField"
            if role == "AXButton", sleeper == nil, CanvasPage.isSleeper(name) { sleeper = node }
            if role == "AXScrollArea", let box, box.width > 80, box.height > 80 { areas.append((node, box.width * box.height)) }
            return ScreenOutline.Info(role: role, subrole: subrole, name: name,
                                      value: secret ? "(a password, not read)" : field || role == "AXStaticText" ? words(5) : nil,
                                      state: state, frame: box)
        }

        let view = frame(of: window)
        let read = ScreenOutline.read(
            window, view: view, budget: budget, onlyInView: glance,
            hurry: { Date().timeIntervalSince(started) > 1.6 },
            stop: { Date().timeIntervalSince(started) > (seconds ?? (glance ? 0.35 : 4)) },
            info: info, children: { _ in kids })
        return (read, sleeper, areas.sorted { $0.size > $1.size })
    }

    /// What the last read found that `words` name (`near`: words close to it), read afresh.
    static func choose(_ words: String, near: String = "", fields: Bool = false) async -> ScreenOutline.Pick<AXUIElement> {
        _ = await read()
        return ScreenOutline.pick(words, near: near, in: listed, eligible: { !fields || ($0.editable && $0.inPage) })
    }

    /// Clicks what `words` name on the screen. When several things fit, none is clicked: the model is given them all,
    /// each with what it belongs to, and clicks one by its number.
    public static func click(named words: String, near: String = "") async -> String {
        guard AXIsProcessTrusted() else { return "Murmur needs Accessibility permission to click." }
        switch await choose(words, near: near) {
        case .one(let control): return await click(control.number)
        case .several(let controls): return ScreenOutline.choices(words, controls)
        case .none: return await click(labeled: words)
        }
    }

    /// Puts the cursor in the page's field that `name` names. Nil when it's there; else why not, for the model. Of
    /// several with one name (a post's comment box and a reply's), the one being typed in; else the model chooses.
    public static func enterField(_ name: String, near: String = "") async -> String? {
        if !name.trimmingCharacters(in: .whitespaces).isEmpty {
            switch await choose(name, near: near, fields: true) {
            case .one(let control):
                return await focus(control.number) ? nil : "Couldn't type: the field “\(name)” didn't take the cursor. Nothing was typed."
            case .several(let controls):
                if let focused = focusedNumber(), controls.contains(where: { $0.number == focused }) { return nil }
                return "Nothing was typed: \(controls.count) fields here are called “\(name)”. Use type_text with into set to "
                    + "the right one's number:\n" + controls.prefix(12).map(ScreenOutline.line).joined(separator: "\n")
            case .none: break
            }
        }
        if await focusField(named: name) { return nil }
        let fields = pageFieldNames()
        return "Couldn't type: there's no field called “\(name)” on this page"
            + (fields.isEmpty ? "." : " (it has: \(fields.map { "“\($0)”" }.joined(separator: ", "))).") + " Nothing was typed."
    }

    /// The number, in the last read, of what has the keyboard focus.
    static func focusedNumber() -> Int? {
        guard let app = workingApp(),
              let focused = value(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedUIElementAttribute) else { return nil }
        return listed.first { CFEqual($0.node, focused) }?.number
    }

    // MARK: Pointing at things

    /// What the window in front says and is in view, each with the thing that says it. Nil when it says little through
    /// Accessibility. The numbers are the last read's, which stays as it is.
    static func placesInView() async -> [ScreenOutline.Place<AXUIElement>]? {
        guard AXIsProcessTrusted(), let app = workingApp(), ScreenGate.refusal(for: app) == nil,
              let window = viewedWindow(of: app) else { return nil }
        AXUIElementSetMessagingTimeout(AXUIElementCreateApplication(app.processIdentifier), 0.4)
        let found = outline(of: window, glance: true, budget: 1, seconds: 1.5).outline
        guard found.wordsInView >= 200 else { return nil }
        let numbers = listed
        return found.places.map { place in
            guard place.number != nil else { return place }
            let number = numbers.first { CFEqual($0.node, place.node) }?.number
            return ScreenOutline.Place(text: place.text, number: number, around: place.around, inPage: place.inPage, node: place.node)
        }
    }

    /// Follows a place: where its words are now, inside the part of the window that shows it.
    static func track(_ place: ScreenOutline.Place<AXUIElement>, range: Range<String.Index>) -> ScreenTrack {
        let node = place.node
        AXUIElementSetMessagingTimeout(node, 0.15)
        var pid: pid_t = 0
        AXUIElementGetPid(node, &pid)
        // The part that scrolls it (a page's, a list's), else the window: outside that it isn't seen.
        var pane: AXUIElement?
        var up = value(node, kAXParentAttribute)
        for _ in 0..<60 {
            guard let found = up, CFGetTypeID(found) == AXUIElementGetTypeID() else { break }
            let parent = found as! AXUIElement
            let role = string(parent, kAXRoleAttribute)
            if role == "AXScrollArea" || role == "AXWindow" { pane = parent; break }
            up = value(parent, kAXParentAttribute)
        }
        // A few words of a paragraph: their own place in it, as far from its corner as they are now.
        var part: CGRect?
        if let whole = frame(of: node), range != place.text.startIndex..<place.text.endIndex,
           let words = bounds(of: String(place.text[range]), in: node), whole.insetBy(dx: -2, dy: -2).contains(words) {
            part = words.offsetBy(dx: -whole.minX, dy: -whole.minY)
        }
        return ScreenTrack {
            guard workingApp()?.processIdentifier == pid, let whole = frame(of: node), whole.width > 1, whole.height > 1
            else { return nil }
            let rect = part.map { $0.offsetBy(dx: whole.minX, dy: whole.minY) } ?? whole
            guard let pane, let shows = frame(of: pane) else { return rect }
            let seen = rect.intersection(shows)
            // Half of it at least: a sliver at the edge isn't worth an outline.
            return !seen.isNull && seen.height >= rect.height * 0.5 && seen.width >= rect.width * 0.5 ? seen : nil
        }
    }

    /// Where `words` are in a text element, when it can say.
    private static func bounds(of words: String, in node: AXUIElement) -> CGRect? {
        guard let text = value(node, kAXValueAttribute) as? String else { return nil }
        let at = (text as NSString).range(of: words, options: [.caseInsensitive, .diacriticInsensitive])
        guard at.location != NSNotFound else { return nil }
        var range = CFRange(location: at.location, length: at.length)
        guard let asked = AXValueCreate(.cfRange, &range) else { return nil }
        var answer: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(node, kAXBoundsForRangeParameterizedAttribute as CFString, asked, &answer)
                == .success, let answer, CFGetTypeID(answer) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        return AXValueGetValue(answer as! AXValue, .cgRect, &rect) && rect.width > 2 && rect.height > 2 ? rect : nil
    }
}
