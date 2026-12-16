import AppKit
import ApplicationServices
import Vision

/// A screenshot as a file, and a file put into what's in front: the two halves of "screenshot this and share it".
///
/// Before, the `screenshot` tool only opened macOS's screenshot toolbar, which captures nothing by itself, and there
/// was no tool that attaches a file: the model reached for `screencapture` in a shell, then fought the file chooser
/// with pasted paths, single key presses and clicks found by sight. Here the picture is taken, saved and named in one
/// step (with anything private on it covered), and the file is put where it's wanted in one more.
@MainActor
public enum ScreenCapture {
    public enum Target: String, Sendable {
        /// The window the user is looking at (the working app's).
        case window
        /// The whole screen, every window on it.
        case screen
        /// macOS's toolbar: the user picks.
        case choose

        /// What the model said, generously: "window", "screen" / "full screen" / "desktop", "select" / "area".
        public init(_ said: String) {
            let said = said.lowercased()
            if said.contains("screen") || said.contains("desktop") || said.contains("display") || said.contains("everything") {
                self = .screen
            } else if said.contains("select") || said.contains("area") || said.contains("choose") || said.contains("toolbar")
                        || said.contains("region") || said.contains("record") {
                self = .choose
            } else {
                self = .window
            }
        }
    }

    /// Takes the screenshot and saves it as a PNG (where the user's screenshots go, else the Desktop), with each of
    /// `hide` covered on it. The result says where it is, in words for the model.
    public static func save(_ target: Target, hide: [String] = [], log: (String) -> Void = { _ in }) async -> String {
        let taken: ScreenControl.Shot?
        switch target {
        case .choose: return MacActions.screenshotToolbar()
        case .window: taken = await ScreenControl.shoot(maxSide: 100_000, remember: false)
        case .screen: taken = await ScreenControl.shootScreen()
        }
        guard let shot = taken else {
            let why = ScreenControl.shotProblem ?? "nothing came back"
            log("command: no screenshot: \(why)")
            if why.contains("Screen Recording") {
                return "Couldn't take the screenshot: Murmur needs Screen Recording permission (System Settings → "
                    + "Privacy & Security → Screen Recording). Tell the user; don't try another way."
            }
            return "Couldn't take the screenshot (\(why))."
        }
        var image = trimmed(shot.image)
        var note = ""
        let wanted = hide.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !wanted.isEmpty {
            let covered = cover(wanted, on: image)
            image = covered.image
            if covered.count > 0 { note += " \(covered.count) place\(covered.count == 1 ? "" : "s") covered on it." }
            // Read the covered picture again: a number asked to be hidden that can still be read there is said
            // plainly, so it's never reported as hidden (16 Dec, 01:08: "I hid the ₹1,50,000", and it showed).
            let showing = stillShowing(wanted, on: image)
            let missed = covered.missed.filter { !showing.contains($0) }
            if !showing.isEmpty {
                note += " STILL VISIBLE on it, NOT covered: " + showing.map { "“\($0)”" }.joined(separator: ", ")
                    + ". Tell the user these show; never say they're hidden. Try once more with each as its digits "
                    + "alone (\"150000\"), then hand over with that said."
            }
            if !missed.isEmpty {
                note += " Couldn't find on it: " + missed.map { "“\($0)”" }.joined(separator: ", ")
                    + ". If one of these shows on screen in this window, it is NOT covered: say so, don't call it hidden."
            }
            log("command: screenshot: covered \(covered.count), not found \(covered.missed.count), still readable \(showing.count)")
        }
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            return "Couldn't make a picture of the screenshot."
        }
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let name = "Murmur Screenshot \(stamp.string(from: Date())).png"
        var written: URL?
        for folder in folders() {
            let url = folder.appendingPathComponent(name)
            if (try? png.write(to: url, options: .atomic)) != nil { written = url; break }
        }
        guard let url = written else { return "Took the screenshot, but couldn't save it to the Desktop or Pictures." }
        latest = url
        let what = target == .screen ? "the whole screen"
            : "\(shot.app)'s window" + (shot.window.isEmpty || shot.window == "untitled" ? "" : " “\(String(shot.window.prefix(70)))”")
        log("command: screenshot of \(what) saved to \(url.path) (\(image.width)×\(image.height), \(png.count / 1024) KB)")
        return "Saved a screenshot of \(what) to \(url.path) (\(image.width)×\(image.height)).\(note) "
            + "To put it in a post, message, mail or upload: attach_file with this path."
    }

    /// The last screenshot saved in this run of Murmur: "attach it" with no path means this.
    public private(set) static var latest: URL?

    /// Where the user's screenshots go (`defaults read com.apple.screencapture location`), then the Desktop, then
    /// Pictures, then a temporary folder.
    private static func folders() -> [URL] {
        var folders: [URL] = []
        if let set = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location"), !set.isEmpty {
            folders.append(URL(fileURLWithPath: (set as NSString).expandingTildeInPath, isDirectory: true))
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        folders += [home.appendingPathComponent("Desktop"), home.appendingPathComponent("Pictures"),
                    FileManager.default.temporaryDirectory]
        return folders
    }

    /// The picture without the empty, see-through margin a window's capture can come with (15 Dec: a 1372-point
    /// window came back on a 1512-point canvas, the rest blank on the right and below). Only whole blank edges go.
    static func trimmed(_ image: CGImage) -> CGImage {
        let width = image.width, height = image.height
        let opaqueKinds: [CGImageAlphaInfo] = [.none, .noneSkipFirst, .noneSkipLast]
        guard width > 8, height > 8, !opaqueKinds.contains(image.alphaInfo),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return image }
        // The bitmap's rows run from the top, as CGImage.cropping's do.
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        func shows(_ x: Int, _ y: Int) -> Bool { pixels[(y * width + x) * 4 + 3] > 8 }
        let rows = Array(stride(from: 0, to: height, by: max(1, height / 48)))
        var left = 0, right = width
        while right - left > 8, !rows.contains(where: { shows(right - 1, $0) }) { right -= 1 }
        while right - left > 8, !rows.contains(where: { shows(left, $0) }) { left += 1 }
        let columns = Array(stride(from: left, to: right, by: max(1, (right - left) / 48)))
        var top = 0, bottom = height
        while bottom - top > 8, !columns.contains(where: { shows($0, bottom - 1) }) { bottom -= 1 }
        while bottom - top > 8, !columns.contains(where: { shows($0, top) }) { top += 1 }
        guard left > 0 || top > 0 || right < width || bottom < height else { return image }
        return image.cropping(to: CGRect(x: left, y: top, width: right - left, height: bottom - top)) ?? image
    }

    /// The `wanted` numbers whose digits can still be read on the picture.
    static func stillShowing(_ wanted: [String], on image: CGImage) -> [String] {
        let numbers = wanted.compactMap { item in CoverText.digits(of: item).map { (item, $0) } }
        guard !numbers.isEmpty else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return [] }
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string.filter(\.isNumber) }
        return numbers.filter { item in lines.contains { $0.contains(item.1) } }.map(\.0)
    }

    // MARK: Covering what's private

    /// The picture with every place one of `texts` shows covered by a plain box, how many were covered, and the
    /// texts that weren't found. The words are found by reading the picture (Vision, on this Mac), so a text is
    /// matched as it's shown, on one line. "email addresses", "phone numbers" and "amounts" cover every one of those.
    static func cover(_ texts: [String], on image: CGImage) -> (image: CGImage, count: Int, missed: [String]) {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return (image, 0, texts) }
        var boxes: [CGRect] = []
        var found: Set<String> = []
        for observation in request.results ?? [] {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let line = candidate.string
            for text in texts {
                for range in CoverText.ranges(of: text, in: line) {
                    // The words' own box; the whole line's when Vision can't say.
                    let box = (try? candidate.boundingBox(for: range))?.boundingBox ?? observation.boundingBox
                    boxes.append(box)
                    found.insert(text)
                }
            }
        }
        let missed = texts.filter { !found.contains($0) }
        guard !boxes.isEmpty else { return (image, 0, missed) }
        let width = image.width, height = image.height
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return (image, 0, texts) }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(gray: 0.16, alpha: 1))
        for box in boxes {
            // Vision's boxes are 0–1 from the bottom-left, as the context is. A little larger than the letters.
            let rect = CGRect(x: box.minX * CGFloat(width), y: box.minY * CGFloat(height),
                              width: box.width * CGFloat(width), height: box.height * CGFloat(height))
            let pad = max(3, rect.height * 0.18)
            let padded = rect.insetBy(dx: -pad, dy: -pad)
            context.addPath(CGPath(roundedRect: padded, cornerWidth: min(6, padded.height / 3),
                                   cornerHeight: min(6, padded.height / 3), transform: nil))
            context.fillPath()
        }
        return (context.makeImage() ?? image, boxes.count, missed)
    }

    // MARK: Putting a file where it's wanted

    /// Puts the file into what's in front. With a file chooser open there (the page's Attach, Upload or Media
    /// button was clicked), it's chosen in it: the "Go to" field, the path typed, Return, Open. Otherwise it's
    /// pasted where the keyboard is, as a person pastes a copied file or picture (a post, a chat, a mail, a doc):
    /// the clipboard is put back afterwards. `way`: "chooser" or "paste" to say which; anything else finds out.
    /// `button`: the words on the place's own Attach / Upload / Photo / Media button. Given, and with no chooser up
    /// yet, it's pressed first (by its name, through Accessibility: a click placed by sight landed beside it) and
    /// the chooser it brings up is waited for.
    public static func attach(_ url: URL, way: String = "", button: String = "",
                              log: (String) -> Void = { _ in }) async -> String {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return "There's no file at \(url.path). Give the full path (screenshot says where it saved; search_files finds others)."
        }
        guard let app = ScreenControl.workingApp() else { return "No app is in front to put it in." }
        let name = url.lastPathComponent
        let appName = app.localizedName ?? "the app"
        let wantsPaste = way.lowercased().contains("paste")
        let wantsChooser = way.lowercased().contains("choos") || way.lowercased().contains("picker")
        let named = button.trimmingCharacters(in: .whitespacesAndNewlines)
        var chooserUp = ScreenControl.fileChooserIsOpen(in: app)
        var pressed = ""
        if !chooserUp, !wantsPaste {
            // The button that brings the chooser up, when it was named.
            if !named.isEmpty {
                pressed = await ScreenControl.click(labeled: named)
                log("command: attach \(name): \(pressed)")
            }
            // A chooser takes a moment to come up after the click that asked for it (this one, or the model's).
            let patience = named.isEmpty && !wantsChooser ? 5 : 12
            for _ in 0..<patience where !chooserUp {
                try? await Task.sleep(nanoseconds: 300_000_000)
                chooserUp = ScreenControl.fileChooserIsOpen(in: app)
            }
            // No button named and no chooser: the page's own upload button, by the words such buttons carry. A
            // chooser works on every site; pasting a picture doesn't (LinkedIn's post box ignored it, 15 Dec).
            if !chooserUp, named.isEmpty {
                for words in uploadButtons {
                    guard let result = await ScreenControl.click(labeled: words, atLeast: 3) else { continue }
                    pressed = result
                    log("command: attach \(name): no button named; \(result)")
                    for _ in 0..<12 where !chooserUp && result.hasPrefix("Clicked") {
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        chooserUp = ScreenControl.fileChooserIsOpen(in: app)
                    }
                    break
                }
            }
        }
        // Asked to use the chooser, and there's none: nothing is typed anywhere (Go to Folder's keys are Find
        // Previous in a browser: a path once went into Chrome's Find bar, and was reported as chosen).
        if !chooserUp, wantsChooser || !named.isEmpty || pressed.hasPrefix("Clicked") {
            log("command: attach \(name): no file chooser came up in \(appName)" + (named.isEmpty ? "" : " after “\(named)”"))
            let clicked = pressed.hasPrefix("Clicked") ? "\(pressed) No file chooser opened after it. "
                : named.isEmpty ? "No file chooser is open in \(appName). " : "\(pressed) "
            return clicked + "Nothing was attached. read_screen to find the control that uploads a file here (it may "
                + "be inside a menu the first button opens: “Upload from computer”, “Photo”, “Browse”), then "
                + "attach_file again with button set to its exact words; or click in the text box and attach_file "
                + "with way paste."
        }
        if chooserUp {
            app.activate()
            try? await Task.sleep(nanoseconds: 300_000_000)
            // The chooser gets the keyboard, and the keys come as a keyboard's (see `keysFromKeyboard`).
            ScreenControl.focusFileChooser(in: app)
            MacActions.keysFromKeyboard = true
            defer { MacActions.keysFromKeyboard = false }
            try? await Task.sleep(nanoseconds: 300_000_000)
            // "Go to the folder": the field takes typing, and a full path there selects the file itself.
            _ = ScreenControl.press("cmd+shift+g")
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let atField = ScreenControl.focusSignature()
            MacActions.typeCharacters(url.path)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let typed = ScreenControl.focusSignature()
            _ = ScreenControl.press("return")
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            // Some macOS versions open it with that Return; others only select it, and Open takes one more. Never
            // a Return once the chooser is gone: that would press whatever the page's default button is.
            if ScreenControl.fileChooserIsOpen(in: app) {
                _ = ScreenControl.press("return")
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
            let stillUp = ScreenControl.fileChooserIsOpen(in: app)
            log("command: attach \(name): file chooser in \(appName) (seen: \(chooserUp), still up: \(stillUp)); focus after "
                + "Go to: \(atField.prefix(60)); after the path: \(typed.prefix(90))")
            if stillUp {
                // Not left open: nothing else can be done in the app while it is.
                let closed = ScreenControl.cancelFileChooser(in: app)
                try? await Task.sleep(nanoseconds: 500_000_000)
                log("command: attach \(name): the chooser didn't take the path; cancelled it: \(closed)")
                return "The file chooser in \(appName) didn't take \(name)'s path"
                    + (closed ? ", so I closed it" : " and is still open (press_keys escape closes it)")
                    + ". Put the file in by pasting instead: click the box the file belongs in (the post or message "
                    + "text), then attach_file with way paste."
            }
            return "Chose \(name) in \(appName)'s file chooser. It can take a moment to upload: read_screen (or look) to "
                + "check it shows before going on."
        }
        // Pasted: the file itself, and for a picture its pixels too (a page takes the first it understands).
        let pasteboard = NSPasteboard.general
        let before = snapshot(pasteboard)
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        if let image = NSImage(contentsOf: url), let tiff = image.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
            if url.pathExtension.lowercased() == "png", let png = try? Data(contentsOf: url) { item.setData(png, forType: .png) }
        }
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
        app.activate()
        try? await Task.sleep(nanoseconds: 250_000_000)
        _ = ScreenControl.press("cmd+v")
        // The app reads the clipboard when it handles the paste: only then is the user's own put back.
        try? await Task.sleep(nanoseconds: 1_800_000_000)
        restore(before, to: pasteboard)
        log("command: attach \(name): pasted in \(appName) (chooser seen: \(chooserUp))")
        return "Pasted \(name) where the keyboard is in \(appName). read_screen (or look) to check it shows there. If "
            + "it doesn't: click the place's own Attach, Upload, Photo or Media button, then attach_file again (it "
            + "then chooses the file in the file chooser that opens)."
    }

    /// The words a page's own upload button carries, most particular first.
    static let uploadButtons = [
        "Add media", "Media", "Add a photo", "Add photos", "Add photo", "Upload photo", "Upload image", "Insert image",
        "Attach files", "Attach file", "Attach", "Upload file", "Upload files", "Upload", "Choose file", "Choose files",
        "Browse files", "Browse", "Photo", "Image",
    ]

    private static func snapshot(_ pasteboard: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (pasteboard.pasteboardItems ?? []).map { item in
            var kept: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types { if let data = item.data(forType: type) { kept[type] = data } }
            return kept
        }
    }

    private static func restore(_ items: [[NSPasteboard.PasteboardType: Data]], to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !items.isEmpty else { return }
        pasteboard.writeObjects(items.map { kept in
            let item = NSPasteboardItem()
            for (type, data) in kept { item.setData(data, forType: type) }
            return item
        })
    }
}
