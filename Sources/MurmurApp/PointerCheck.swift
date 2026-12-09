import AgentKit
import AppKit

/// `-debugPointer YES`: checks Murmur's hands on a real web page, with no model involved. A test page opens in
/// Chrome (or the default browser) and Murmur, through the same code its commands use, clicks a button that only
/// accepts real clicks (`isTrusted`), opens a menu that only shows on hover and clicks inside it, drags a handle onto
/// a drop zone, double- and triple-clicks, ⌘-clicks, and clicks a button by its name through Accessibility; then the
/// safety checks: a button under a cookie banner (the banner must never be clicked), a drag stopped part-way (the
/// button must be let go), and the mouse moved while Murmur glides (Murmur must stop). The
/// page records each one in its title; the log gets "pointer: …" lines and a pass or fail for each, then Murmur
/// quits with -debugQuit YES. The pointer moves on the screen while it runs (about 20 seconds).
@MainActor
enum PointerCheck {
    static let page = #"""
    <!doctype html><html><head><meta charset="utf-8"><title>PTR</title>
    <style>
      body { font: 18px -apple-system, sans-serif; margin: 40px; }
      button { font: inherit; padding: 10px 18px; margin: 8px; }
      #menu { display: inline-block; position: relative; }
      #sub { display: none; position: absolute; left: 100%; top: -6px; background: #eef; padding: 6px; white-space: nowrap; }
      #menu:hover #sub { display: block; }
      #zone { display: inline-block; width: 260px; height: 90px; border: 3px dashed #888; margin-left: 260px; }
      #para { width: 520px; }
    </style></head><body>
    <h1>Murmur pointer check</h1>
    <p><button id="trusted">Trusted button</button> <button id="ax">Accessibility button</button></p>
    <p><span id="menu"><button id="opener">Hover menu</button><span id="sub"><button id="item">Submenu item</button></span></span></p>
    <p><button id="handle">Drag handle</button><button id="zone" aria-label="Drop zone">Drop zone</button></p>
    <p><button id="double">Double target</button> <button id="cmd">Command target</button></p>
    <p style="position: relative"><button id="covered">Covered button</button>
      <span id="banner" style="position: absolute; left: 0; top: 0; width: 360px; height: 48px; background: #fde;">
        <button id="accept">Accept all cookies</button></span></p>
    <p id="para" role="button" aria-label="Triple paragraph">Triple click selects this whole paragraph of words for the check.</p>
    <script>
      // Short names, so the window title (where Murmur reads them) isn't cut: t trusted click, a Accessibility click,
      // h hover, i item in the hover menu, g drag distance, d double, r triple (words selected), c ⌘-click; then
      // what the drag and the triple-click did: pd pm pu pc pointer down/move/up/cancel, dt most clicks in a row.
      // v covered button clicked (by any means), k the banner's "Accept all" clicked (must stay 0).
      const r = { t: 0, a: 0, h: 0, i: 0, g: 0, d: 0, r: 0, c: 0, v: 0, k: 0, pd: 0, pm: 0, pu: 0, pc: 0, dt: 0 };
      const show = () => document.title = 'P|' + Object.entries(r).map(([k, v]) => k + '=' + v).join('|');
      show();
      const on = (id, ev, f) => document.getElementById(id).addEventListener(ev, e => { f(e); show(); });
      on('trusted', 'click', e => { r.t = e.isTrusted ? 1 : -1; });
      on('ax', 'click', e => { r.a = e.isTrusted ? 1 : -1; });
      on('opener', 'mouseenter', e => { r.h = e.isTrusted ? 1 : -1; });
      on('item', 'click', e => { r.i = e.isTrusted ? 1 : -1; });
      on('double', 'dblclick', e => { r.d = 1; });
      on('cmd', 'click', e => { r.c = e.metaKey ? 1 : -1; e.preventDefault(); });
      on('covered', 'click', e => { r.v = 1; });
      on('accept', 'click', e => { r.k = 1; });
      on('para', 'mousedown', e => { r.dt = Math.max(r.dt, e.detail); });
      on('para', 'click', e => { if (e.detail >= 3) setTimeout(() => { r.r = String(getSelection()).trim().split(/\s+/).length; show(); }, 50); });
      let start = null;
      on('handle', 'pointerdown', e => { r.pd += 1; start = [e.clientX, e.clientY]; });
      document.addEventListener('pointermove', e => { if (start && e.buttons) { r.pm += 1; } });
      document.addEventListener('pointercancel', e => { r.pc += 1; show(); });
      document.addEventListener('pointerup', e => {
        r.pu += 1;
        if (!start) return;
        const z = document.getElementById('zone').getBoundingClientRect();
        const inside = e.clientX >= z.left && e.clientX <= z.right && e.clientY >= z.top && e.clientY <= z.bottom;
        // The first full drag counts (the stopped one later lets go outside the zone).
        if (r.g <= 0) r.g = inside && e.isTrusted ? Math.round(Math.hypot(e.clientX - start[0], e.clientY - start[1])) : -1;
        start = null; show();
      });
    </script></body></html>
    """#

    static func run(log: @escaping (String) -> Void) {
        Task { @MainActor in
            log("pointer: Accessibility \(AXIsProcessTrusted() ? "on" : "OFF (nothing will work)")")
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-pointer-check.html")
            try? page.write(to: file, atomically: true, encoding: .utf8)
            let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome")
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            if let chrome {
                _ = try? await NSWorkspace.shared.open([file], withApplicationAt: chrome, configuration: configuration)
            } else {
                NSWorkspace.shared.open(file)
            }
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            @MainActor func state() -> [String: Int] {
                let title = ScreenControl.frontWindowTitle() ?? ""
                var values: [String: Int] = [:]
                for part in title.split(separator: "|").dropFirst() {
                    let pair = part.split(separator: "=")
                    if pair.count == 2 { values[String(pair[0])] = Int(pair[1].prefix { $0.isNumber || $0 == "-" }) }
                }
                return values
            }
            func pause() async { try? await Task.sleep(nanoseconds: 700_000_000) }
            log("pointer: page open: \(ScreenControl.frontWindowTitle() ?? "no window")")

            // 1. browser_click's path: found by the page, clicked with the pointer.
            if let browser = BrowserControl.inFront() {
                let said = await BrowserControl.click("Trusted button", in: browser)
                log("pointer: browser click: " + said)
                if said.hasPrefix("Can't") || said.hasPrefix("Couldn't") {
                    // As browser_click does when the page can't be scripted: by name, with the pointer.
                    log("pointer: browser click without page access: " + (await ScreenControl.click(labeled: "Trusted button")))
                }
            } else {
                log("pointer: browser click: no browser in front")
            }
            await pause()
            // 2. click by name through Accessibility (click_on's first try, and browser_click without page access).
            log("pointer: accessibility click: " + (await ScreenControl.click(labeled: "Accessibility button")))
            await pause()
            // 3. hover, then click inside what opened.
            if let opener = await ScreenControl.locate(labeled: "Hover menu") {
                await Pointer.hover(at: opener.point)
                log("pointer: hovered " + opener.what + "; submenu: "
                    + (await ScreenControl.click(labeled: "Submenu item")))
                // Away from the menu, as a person would, so it closes.
                await Pointer.glide(to: CGPoint(x: opener.point.x, y: max(0, opener.point.y - 90)))
            } else {
                log("pointer: couldn't find the hover menu")
            }
            await pause()
            // 4. drag the handle onto the drop zone.
            if let handle = await ScreenControl.locate(labeled: "Drag handle"),
               let zone = await ScreenControl.locate(labeled: "Drop zone") {
                await Pointer.drag(from: handle.point, to: zone.point)
                log("pointer: dragged \(handle.what) at \(Int(handle.point.x)),\(Int(handle.point.y)) to \(zone.what) at "
                    + "\(Int(zone.point.x)),\(Int(zone.point.y))")
            } else {
                log("pointer: couldn't find the drag handle or the drop zone")
            }
            await pause()
            // 5. double-click, ⌘-click.
            if let double = await ScreenControl.locate(labeled: "Double target") {
                let done = await ScreenControl.click(at: double.point, double: true)
                log("pointer: double-click on \(double.what): \(done ? "done" : Pointer.problem ?? "didn't happen")")
            } else {
                log("pointer: couldn't find the double-click target")
            }
            // Apart from the double-click, so the two don't count as one run of clicks.
            try? await Task.sleep(nanoseconds: 600_000_000)
            if let cmd = await ScreenControl.locate(labeled: "Command target") {
                let done = await ScreenControl.click(at: cmd.point, modifiers: Pointer.modifiers("cmd"))
                log("pointer: ⌘-click on \(cmd.what) at \(Int(cmd.point.x)),\(Int(cmd.point.y)): "
                    + (done ? "done" : Pointer.problem ?? "didn't happen"))
            } else {
                log("pointer: couldn't find the ⌘-click target")
            }
            await pause()
            // 6. triple-click the paragraph.
            if let paragraph = await ScreenControl.locate(labeled: "Triple paragraph") {
                log("pointer: triple-clicking \(paragraph.what) at \(Int(paragraph.point.x)),\(Int(paragraph.point.y))")
                await ScreenControl.click(at: paragraph.point, triple: true)
            } else {
                log("pointer: couldn't find the paragraph")
            }
            await pause()
            // 7. a button with a cookie banner over it: never the banner's "Accept all".
            log("pointer: covered button: " + (await ScreenControl.click(labeled: "Covered button")))
            await pause()
            // 8. stopped mid-drag: the button is let go, and it says it stopped.
            var stoppedCleanly = false
            if let handle = await ScreenControl.locate(labeled: "Drag handle"),
               let zone = await ScreenControl.locate(labeled: "Drop zone") {
                let drag = Task { await Pointer.drag(from: handle.point, to: zone.point) }
                try? await Task.sleep(nanoseconds: 450_000_000)
                drag.cancel()
                let finished = await drag.value
                let down = CGEventSource.buttonState(.combinedSessionState, button: .left)
                stoppedCleanly = !finished && !down
                log("pointer: stopped mid-drag: drag finished \(finished), button still down \(down)")
            }
            await pause()
            // 9. the user moves the mouse while Murmur glides: Murmur stops.
            let start = Pointer.position
            let glide = Task { await Pointer.glide(to: CGPoint(x: start.x + 500, y: start.y + 200)) }
            try? await Task.sleep(nanoseconds: 60_000_000)
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: start.x - 300, y: start.y - 150),
                    mouseButton: .left)?.post(tap: .cghidEventTap)
            let glided = await glide.value
            let noticed = !glided && Pointer.userTookOver
            log("pointer: user moved the mouse mid-glide: glide finished \(glided), noticed \(Pointer.userTookOver)")
            Pointer.acknowledge()
            await pause()

            let found = state()
            log("pointer: page says \(found.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
            let checks: [(String, Bool)] = [
                ("real click on a page (isTrusted)", found["t"] == 1),
                ("click by name through Accessibility, real (isTrusted)", found["a"] == 1),
                ("hover opens a menu", found["h"] == 1),
                ("click inside the hover menu", found["i"] == 1),
                ("drag and drop", (found["g"] ?? -1) > 100),
                ("double-click", found["d"] == 1),
                ("⌘-click", found["c"] == 1),
                ("triple-click selects the paragraph", (found["dt"] ?? 0) >= 3 && (found["r"] ?? 0) >= 8),
                ("a covered button never clicks the banner over it", found["k"] == 0),
                ("stopping mid-drag lets the button go", stoppedCleanly),
                ("moving the mouse stops Murmur", noticed),
            ]
            for (name, passed) in checks { log("pointer: \(passed ? "PASS" : "FAIL") \(name)") }
            log("pointer: \(checks.filter { $0.1 }.count) of \(checks.count) passed")
            try? FileManager.default.removeItem(at: file)
            if UserDefaults.standard.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
        }
    }
}
