import AppKit
import MurmurBrowser
import Quartz
import ServiceManagement
import SwiftUI
import VoiceKit
import AgentKit

/// Launch arguments for testing without clicks or keystrokes (the terminal has no Accessibility permission):
///
///     -debugOffscreen YES     build and draw windows and the panel but never show them or activate the app, so
///                             snapshot runs don't take the keyboard from whoever is at the Mac (no key tests then)
///     -debugMenu YES          log the menu once the index is open, then run Pause and Resume and log it again
///     -debugQuery "<text>"    open the panel and search for <text>, as if it had been typed ("": the empty panel)
///     -debugPointer YES       Murmur's pointer on a test page in Chrome: real clicks, hover, drag, double, triple
///                             and ⌘-clicks, each checked by the page (PointerCheck); "pointer: …" lines in the log
///     -debugSnapshot <png>    once the final results and their pictures are showing, draw the panel into <png>
///     -debugKeys "down,space,esc,cmd+c"   then press these keys (posted through the app's own event queue, so
///                             no Accessibility permission is needed) and log what each one did. ⌘C goes to a
///                             private pasteboard. Keys: down, up, left, right, space, esc, return, cmd+c,
///                             cmd+y, cmd+o, cmd+1, cmd+2, cmd+comma and letters; `settings`, `window` and `panel`
///                             open those, `wait` waits. Each goes to the window that has the keyboard. With
///                             -debugWindow search they test the window instead.
///     -debugType "a|b c"      then type each query (|-separated) into the field, one key every
///                             `-debugTypeInterval` seconds (default 0.09), waiting for its final results; the panel
///                             logs how long after the last keystroke they arrived
///     -debugCompose YES       then compose 사업자 the way a Korean input method does (marked text) while results
///                             arrive, and log whether the composition held
///     -debugSelect "<name>"   before the snapshot, select the first result whose name contains <name>
///     -debugPlay YES          after the snapshot, play the selected recording from its moment (muted) for 1.5 s and
///                             log where playback got to
///     -debugOpen dry|YES      then open the selected result: `dry` logs where and how it would open (the page's
///                             words for Preview, QuickTime Player at the moment…) without opening; YES opens it
///                             (another app comes forward, so only with someone at the Mac)
///     -debugQuickLook YES     then show Quick Look on the selected result for 2.5 s, log its display state and draw
///                             it into <snapshot>-quicklook.png (on screen: it takes the keyboard)
///     -debugLoginItem YES     turn open-at-login on, log what macOS says, then off again (a signed build in
///                             /Applications; macOS shows a notification)
///     -debugQuit YES          quit after that
///     -debugWrite BUNDLE      bring that app forward and write in its focused box, as a tap of the key does
///     -debugTasks FILE        the standing test: every task in FILE through the agent, checked against the real
///                             apps (StandingTest; scripts/agent-tasks). -debugTasksOnly id,id runs just those
///     -debugBrain FILE        every line of FILE (a request each) through the new agent brain, a dry run unless
///                             -debugBrainLive YES; answers to FILE.results.txt (scripts/brain-dryrun.command)
///     -debugWindows "a;b"     the pre-launch window check (scripts/check-windows.sh): each `;`-separated sentence as
///                             said, through the quick commands to arrange_windows, run with Murmur's own permissions;
///                             where every window ended up, read back, to -debugWindowsOut FILE ("RESULT: PASS" last)
///     -debugPauseAfter S / -debugResumeAfter S   press Pause / Resume S seconds after launch
///     -debugFolders a:b -debugFoldersAfter S     choose these folders S seconds after launch (as Settings would)
///     -debugCodeFolders a:b|off -debugCodeFoldersAfter S   the same for code search's folders ("off" turns it off)
///     -debugIcon <png>        draw the menubar icon idle, at 0%, 42% and 90%, paused, and with an update waiting
///     -debugHotkeyCheck a,b   log what the shortcut recorder would say about each combination ("cmd+space"…)
///     -debugMenuView <png>    draw the top of the menu (status, detail, progress) into <png>, after
///                             -debugMenuViewAfter seconds
///     -debugReshow N          after the query's final results, hide and show the panel N times (logs show times)
///     -debugWindow PAGE       open a window instead of the panel and snapshot it: search (with -debugQuery),
///                             settings:general|folders|code|storage, settings:add (Folders with Add Folders open),
///                             settings:addcode (Code with its folders' sheet open),
///                             onboarding:welcome|folders|code|shortcut|ready,
///                             tour (every stop of the tour, <snapshot>-tour-NN-<stop>.png, no flying) or
///                             tour:<stop> (one: hello, talk, ask, find, offer, live, notes, transcript,
///                             context, ended, memory, ai, yours, bye), or tour:live[:<stop>] (flying, as you'd see it)
///                             (-debugCloseWindow YES closes it afterwards, to measure what closing gives back;
///                             -debugWindowAfter S opens it S seconds after launch, once the helper has reported)
///     -debugChoices "open:real;click:real/videos;add:<path>"   before the snapshot, act on the folder list of
///                             onboarding's folder step or of Add Folders, then log what it would apply. Actions,
///                             `;`-separated: open:NAME (show a folder's subfolders), click:NAME (a folder's
///                             checkbox) or click:NAME/SUB (a subfolder's), add:PATH and skip:PATH (as picked in the
///                             open panel), unskip:PATH, types:heic,txt. NAME is the end of a listed folder's path.
///     -debugAdd YES           after the snapshot, press Add Folders' Add (or the code sheet's) and log what it applied
///     -debugFocus YES         with -debugWindow search: the field has the cursor (its ring shows) in the snapshot
///     -debugUpdateCheck YES   check for updates in the background a second after launch, as the daily check does
///     -debugUseModelFiles a:b take these files as the model, as Use Files… does, a second after launch
///     -debugHelperArgs "…"    more arguments for the indexing helper, in dev runs ("--time-limit 0")
///     -debugQuitAfter S       log the menu and quit S seconds after launch (a downloaded update installs on quit)
///     -debugWaitForIndex YES  wait for the model and an idle index with nothing waiting, then search for
///                             -debugQuery in the panel (<snapshot>-5-panel.png), as -debugOnboarding auto ends
///     -debugOnboarding auto   first launch, start to finish: snapshot each onboarding step (<snapshot>-1-welcome.png
///                             …), continue through it (the download starts, the folders apply), wait for the model
///                             and the first index, then search for -debugQuery in the panel (<snapshot>-N-panel.png)
///     -debugSearchCode YES    on onboarding's code step (or -debugWindow onboarding:code), turn code search on
///     -codeLocations a:b      the folders offered for code search (dev runs offer none without it)
///     -debugBackground "…"    do this request as a background task (Murmur's own browser, off the screen), wait for
///                             it, write how it went and its report to -debugBackgroundOut (default
///                             /tmp/murmur-background.txt) and quit. Anything it asks before doing is answered no,
///                             unless -debugBackgroundAnswer yes
enum DebugHooks {
    /// A debug run that decides what to show (the window a launch by hand opens would get in its way).
    static var drivesUI: Bool {
        ["debugOnboarding", "debugWindow", "debugQuery", "debugLoginItem", "debugWaitForIndex", "debugMenu",
         "debugMenuView", "debugIcon", "debugKeys", "debugType", "debugWrite", "debugTasks", "debugBackground", "debugBrain", "debugLive", "debugListen", "debugWindows", "debugLiveLook", "debugDictateFiles", "debugVoices", "debugMeeting", "debugSimulate", "debugRecords", "debugImport", "debugInterpret",
         "debugDumpWindow"].contains { UserDefaults.standard.object(forKey: $0) != nil }
            || UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["debugPointer"] != nil
    }

    /// -debugBackground: a background task from start to report, as the Scheduled page would start it.
    private static func background(_ request: String, out: String, yes: Bool) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let began = Date()
            let id = BackgroundRuns.shared.run(request).id
            var asked: [String] = []
            var last = ""
            while let run = BackgroundRuns.shared.runs.first(where: { $0.id == id }), run.isActive,
                  Date().timeIntervalSince(began) < 30 * 60 {
                if case .asking(let need) = run.state {
                    // A question has no yes or no: it goes unanswered here.
                    if case .question = need {
                        asked.append(need.line + " → no answer")
                        BackgroundRuns.shared.answer(id, .noAnswer)
                    } else {
                        asked.append(need.line + (yes ? " → yes" : " → no"))
                        BackgroundRuns.shared.answer(id, yes ? .allowed : .refused)
                    }
                }
                if run.progress != last {
                    last = run.progress
                    log("background test: \(last)")
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            var lines = ["request: \(request)", "took: \(Int(Date().timeIntervalSince(began))) s"]
            if let run = BackgroundRuns.shared.runs.first(where: { $0.id == id }) {
                lines += ["state: \(run.state)", "steps: \(run.steps)", "sites: \(run.sites.joined(separator: ", "))",
                          "files: \(run.files.joined(separator: ", "))", "asked: \(asked.joined(separator: "; "))",
                          "title: \(run.title)", "", run.report]
            } else {
                lines.append("state: the run is gone")
            }
            try? lines.joined(separator: "\n").write(toFile: (out as NSString).expandingTildeInPath, atomically: true, encoding: .utf8)
            log("background test: wrote \(out)")
            NSApp.terminate(nil)
        }
    }

    static func run(_ app: AppController) {
        _ = launched   // first-launch stamps count from here
        let defaults = UserDefaults.standard
        if defaults.string(forKey: "debugOnboarding") == "auto" {
            return runOnboarding(app)
        }
        if let page = defaults.string(forKey: "debugWindow") {
            return showWindow(page, app)
        }
        if let bundle = defaults.string(forKey: "debugWrite") {
            return write(in: bundle, app)
        }
        if let file = defaults.string(forKey: "debugTasks") {
            return StandingTest.run(file: file, app)
        }
        if let request = defaults.string(forKey: "debugBackground") {
            BackgroundAgent.logsWords = true   // a run you're debugging yourself: the log has the words too
            return background(request, out: defaults.string(forKey: "debugBackgroundOut") ?? "/tmp/murmur-background.txt",
                              yes: defaults.string(forKey: "debugBackgroundAnswer")?.lowercased() == "yes")
        }
        if let out = defaults.string(forKey: "debugLiveLook") {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                let lines = await app.dictation.debugLiveLook()
                try? lines.joined(separator: "\n").write(toFile: (out as NSString).expandingTildeInPath, atomically: true,
                                                         encoding: .utf8)
                NSApp.terminate(nil)
            }
            return
        }
        if let sentences = defaults.string(forKey: "debugWindows") {
            return windowsCheck(sentences, out: defaults.string(forKey: "debugWindowsOut") ?? "/tmp/murmur-check-windows.txt")
        }
        if let file = defaults.string(forKey: "debugLive") {
            return liveTest(file: file, app)
        }
        if let file = defaults.string(forKey: "debugListen") {
            return listenTest(file: file, app)
        }
        if let file = defaults.string(forKey: "debugBrain") {
            return brainTest(file: file, live: defaults.bool(forKey: "debugBrainLive"), app)
        }
        if let folder = defaults.string(forKey: "debugDictateFiles") {
            return dictateFiles(in: folder, app)
        }
        if let folder = defaults.string(forKey: "debugVoices") {
            return voices(in: folder)
        }
        if defaults.string(forKey: "debugRecords") != nil || defaults.string(forKey: "debugImport") != nil
            || defaults.string(forKey: "debugInterpret") != nil {
            return records(app)
        }
        if let folder = defaults.string(forKey: "debugMeeting") {
            return meetingScript(in: folder, app)
        }
        if let folder = defaults.string(forKey: "debugSimulate") {
            return simulate(in: folder, app)
        }
        // Only as a launch argument (scripts/dev-run.sh), never from saved settings: it moves the pointer and clicks.
        if UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["debugPointer"] != nil {
            return DispatchQueue.main.asyncAfter(deadline: .now() + 2) { PointerCheck.run(log: { log($0) }) }
        }
        if let bundle = defaults.string(forKey: "debugDumpWindow") {
            return dumpWindow(of: bundle, to: defaults.string(forKey: "debugDumpTo") ?? "/tmp/murmur-window")
        }
        if defaults.bool(forKey: "debugLoginItem") {
            return loginItem(app)
        }
        if defaults.bool(forKey: "debugWaitForIndex") {
            return waitForFirstIndex(app)
        }
        if defaults.object(forKey: "debugPauseAfter") != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + defaults.double(forKey: "debugPauseAfter")) {
                log("debug: Pause")
                app.engine.setPaused(true)
            }
        }
        if defaults.object(forKey: "debugResumeAfter") != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + defaults.double(forKey: "debugResumeAfter")) {
                log("debug: Resume")
                app.engine.setPaused(false)
            }
        }
        if let folders = defaults.string(forKey: "debugFolders") {
            DispatchQueue.main.asyncAfter(deadline: .now() + defaults.double(forKey: "debugFoldersAfter")) {
                log("debug: folders → \(folders)")
                app.applyFolders(folders.split(separator: ":").map { AppSettings.folderURL(String($0)) })
            }
        }
        if let folders = defaults.string(forKey: "debugCodeFolders") {
            DispatchQueue.main.asyncAfter(deadline: .now() + defaults.double(forKey: "debugCodeFoldersAfter")) {
                log("debug: code folders → \(folders)")
                app.applyCodeFolders(folders == "off" ? [] : folders.split(separator: ":").map {
                    AppSettings.folderURL(String($0))
                }, excluded: [])
            }
        }
        if let files = defaults.string(forKey: "debugUseModelFiles") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                log("debug: model files chosen: \(files)")
                app.model.download.use(files.split(separator: ":").map { URL(fileURLWithPath: String($0)) })
            }
        }
        if defaults.bool(forKey: "debugUpdateCheck") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                log("debug: checking for updates in the background")
                app.updates.checkInBackground()
            }
        }
        if defaults.object(forKey: "debugQuitAfter") != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + defaults.double(forKey: "debugQuitAfter")) {
                log("debug: menu \(app.statusMenu.describeMenu())")
                log("debug: quitting")
                NSApp.terminate(nil)
            }
        }
        if let path = defaults.string(forKey: "debugIcon") {
            drawIcons(to: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
        }
        if let list = defaults.string(forKey: "debugHotkeyCheck") {
            // What the shortcut recorder would say about each combination (nothing is saved or kept registered).
            for spec in list.split(separator: ",").map(String.init) {
                guard let combo = KeyCombo(spec) else {
                    log("hotkey check: \(spec): not a usable combination")
                    continue
                }
                let free = combo == app.model.hotkey || GlobalHotkey(combo, action: {}) != nil
                log("hotkey check: \(combo.display): " + (combo.systemConflict ?? (free ? "free" : "taken by another app")))
            }
        }
        if let path = defaults.string(forKey: "debugMenuView") {
            DispatchQueue.main.asyncAfter(deadline: .now() + defaults.double(forKey: "debugMenuViewAfter")) {
                drawMenuHeader(app, to: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
            }
        }
        if defaults.bool(forKey: "debugMenu") {
            let menu = app.statusMenu!
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                log("menu: \(menu.describeMenu())")
                menu.performItem(titled: "Pause Indexing")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    log("menu after Pause: \(menu.describeMenu())")
                    menu.performItem(titled: "Resume Indexing")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        log("menu after Resume: \(menu.describeMenu())")
                    }
                }
            }
        }
        if let text = defaults.string(forKey: "debugQuery") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                searchInPanel(text, app, snapshot: snapshotPath()) {
                    if AppController.offscreen { app.panel.hide() }   // as Esc would: its pictures are dropped
                    if defaults.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
                }
            }
        }
    }

    /// The tour, step by step: each drawn once its spotlight has moved and its page has scrolled, with where its
    /// target was logged.
    private static func runTour(_ app: AppController, only: String?) {
        let home = app.home!
        let tour = home.tour
        tour.frozen = true
        home.startTour()
        let all = Array(tour.steps.indices)
        let indices = only.flatMap { name in tour.steps.firstIndex { $0.id == name } }.map { [$0] } ?? all
        func shoot(_ k: Int) {
            guard k < indices.count else {
                tour.finish()
                log("tour: \(indices.count) snapshots")
                if UserDefaults.standard.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
                return
            }
            let i = indices[k]
            tour.go(to: i)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) {
                let step = tour.steps[i]
                let frame = step.target.flatMap { tour.frame(of: $0) }
                log("tour: \(step.id) → \(step.target.map { "\($0)" } ?? "the middle")"
                    + (frame.map { " drawn at \(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))×\(Int($0.height))" } ?? "")
                    + " (shift \(Int(tour.shift.x)),\(Int(tour.shift.y)))")
                save("tour \(step.id)", { try home.snapshot(to: $0) },
                     to: snapshotPath(String(format: "tour-%02d-", i + 1) + step.id))
                shoot(k + 1)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5 + UserDefaults.standard.double(forKey: "debugWindowAfter")) {
            shoot(0)
        }
    }

    private static func snapshotPath(_ suffix: String? = nil) -> URL? {
        guard let path = UserDefaults.standard.string(forKey: "debugSnapshot") else { return nil }
        let full = (path as NSString).expandingTildeInPath
        guard let suffix else { return URL(fileURLWithPath: full) }
        return URL(fileURLWithPath: (full as NSString).deletingPathExtension + "-\(suffix).png")
    }

    private static func save(_ name: String, _ draw: (URL) throws -> Void, to url: URL?) {
        guard let url else { return }
        do {
            try draw(url)
            log("snapshot: \(name) → \(url.path)")
        } catch {
            log("snapshot of \(name) failed: \(error)")
        }
    }

    /// Opens the panel with `text`, waits for its final results and pictures, snapshots it, runs the key and typing
    /// tests, then `done`.
    private static func searchInPanel(_ text: String, _ app: AppController, snapshot: URL?,
                                      then done: @escaping () -> Void) {
        let defaults = UserDefaults.standard
        let panel = app.panel!
        if text.isEmpty {   // the panel as the hotkey opens it: nothing to wait for
            panel.show()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                save("panel", { try panel.snapshot(to: $0) }, to: snapshot)
                done()
            }
            return
        }
        let keys = defaults.string(forKey: "debugKeys")?.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        } ?? []
        if !keys.isEmpty {
            panel.pasteboard = NSPasteboard(name: NSPasteboard.Name("com.copico.Murmur.debug"))
            panel.pasteboard.clearContents()
        }
        let typed = defaults.string(forKey: "debugType")?.split(separator: "|").map(String.init) ?? []
        let interval = defaults.object(forKey: "debugTypeInterval") == nil
            ? 0.09 : defaults.double(forKey: "debugTypeInterval")
        panel.onFinalResults = {
            panel.onFinalResults = nil
            if let name = defaults.string(forKey: "debugSelect") {
                if let row = panel.rows.first(where: { $0.name.localizedCaseInsensitiveContains(name) }) {
                    panel.select(row)
                    log("debug: selected \(row.name) (\(row.place ?? "no page or moment"), \(row.reason))")
                } else {
                    log("debug: no result named like \"\(name)\"")
                }
            }
            whenPicturesSettle {
                save("panel", { try panel.snapshot(to: $0) }, to: snapshot)
                let row = panel.selectedRow
                play(row) {
                    openSelected(row, app) {
                        quickLook(row, panel: panel, snapshot: snapshotPath("quicklook")) {
                            press(keys, app, describe: { panelState(panel) }) {
                                type(typed, in: panel, every: interval) {
                                    compose(in: panel) {
                                        reshow(panel, times: defaults.integer(forKey: "debugReshow"), then: done)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        panel.show()
        panel.query = text
    }

    /// `-debugPlay`: plays `row` from its moment, muted, and logs where playback is 1.5 s later.
    private static func play(_ row: ResultRow?, then done: @escaping () -> Void) {
        guard UserDefaults.standard.bool(forKey: "debugPlay"), let row else { return done() }
        let playback = PreviewPlayback.shared
        playback.muted = true
        playback.play(row)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            let at = playback.player?.currentTime().seconds ?? -1
            log("debug: playback of \(row.name) from \(ResultRow.clock(row.moment ?? 0)) is at "
                + String(format: "%.2f s", at) + " after 1.5 s (\(playback.isPlaying ? "playing" : "stopped"))")
            playback.stop()
            done()
        }
    }

    /// `-debugOpen dry|YES`: opens `row` as ↩ would (dry: only logs how).
    private static func openSelected(_ row: ResultRow?, _ app: AppController, then done: @escaping () -> Void) {
        guard let mode = UserDefaults.standard.string(forKey: "debugOpen"), let row else { return done() }
        Opener.dryRun = mode == "dry"
        app.engine.open(row)
        // A real open waits for the other app to report back (QuickTime Player says where it is).
        let wait = Opener.dryRun ? 0.5 : 6.0
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            done()
        }
    }

    /// `-debugQuickLook`: Space on `row`, then what Quick Look shows (it's on screen, and takes the keyboard).
    private static func quickLook(_ row: ResultRow?, panel: SearchPanelController, snapshot: URL?,
                                  then done: @escaping () -> Void) {
        guard UserDefaults.standard.bool(forKey: "debugQuickLook"), row != nil else { return done() }
        panel.toggleQuickLook()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            let preview = QLPreviewPanel.shared()!
            log("debug: Quick Look \(preview.isVisible ? "open" : "closed") on "
                + "\(preview.currentPreviewItem?.previewItemURL?.lastPathComponent ?? "nothing"), state "
                + "\(String(describing: preview.displayState).replacingOccurrences(of: "\n", with: " "))")
            if let snapshot { save("quick look", { try Snapshot.capture(preview, to: $0) }, to: snapshot) }
            preview.orderOut(nil)
            done()
        }
    }

    /// Thumbnails and previews load asynchronously; give them a moment (and up to 5 s) before drawing.
    private static func whenPicturesSettle(_ body: @escaping () -> Void) {
        Thumbnails.shared.whenIdle(timeout: 5) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { body() }
        }
    }

    // MARK: Windows

    private static func showWindow(_ page: String, _ app: AppController) {
        let defaults = UserDefaults.standard
        let started = Date()
        let parts = page.split(separator: ":").map(String.init)
        if parts.first == "tour", parts.count > 1, parts[1] == "live" {
            // The tour as you'd see it, flying; tour:live:<stop> starts at that stop.
            let home = app.home!
            home.startTour()
            if parts.count > 2, let i = home.tour.steps.firstIndex(where: { $0.id == parts[2] }) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { home.tour.go(to: i) }
            }
            return
        }
        if parts.first == "tour" { return runTour(app, only: parts.count > 1 ? parts[1] : nil) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5 + defaults.double(forKey: "debugWindowAfter")) {
            let loaded: () -> Bool
            let draw: (URL) throws -> Void
            let close: () -> Void
            var choices: () -> FolderChoices? = { nil }
            switch parts[0] {
            case "settings" where parts.count > 1 && parts[1] == "addcode":
                app.showSettings(.code)
                app.settingsWindow.addCodeFolders()
                let sheet = app.settingsWindow.codeSheet
                choices = { sheet.choices }
                loaded = { app.settingsWindow.state.isLoaded && sheet.choices?.estimatesDone ?? false }
                draw = { try sheet.snapshot(to: $0) }
                close = { sheet.end() }
            case "settings" where parts.count > 1 && parts[1] == "add":
                app.showSettings(.folders)
                app.settingsWindow.addFolders()
                let sheet = app.settingsWindow.addSheet
                choices = { sheet.choices }
                loaded = { app.settingsWindow.state.isLoaded && sheet.choices?.estimatesDone ?? false }
                draw = { try sheet.snapshot(to: $0) }
                close = { sheet.end() }
            case "settings":
                let tab = SettingsTab(rawValue: parts.count > 1 ? parts[1] : "general") ?? .general
                app.showSettings(tab)
                loaded = { app.settingsWindow.state.isLoaded }
                draw = { try app.settingsWindow.snapshot(to: $0) }
                close = {}
            case "onboarding":
                app.showOnboarding()
                let onboarding = app.onboarding!
                if parts.count > 1, let step = OnboardingState.Step.allCases.first(where: { "\($0)" == parts[1] }) {
                    onboarding.state.go(to: step)
                }
                if onboarding.state.step == .code, defaults.bool(forKey: "debugSearchCode") {
                    onboarding.state.searchCode = true
                }
                choices = {
                    switch onboarding.state.step {
                    case .folders: onboarding.state.folders
                    case .code: onboarding.state.searchCode ? onboarding.state.codeFolders : nil
                    default: nil
                    }
                }
                loaded = { onboarding.state.isLoaded }
                draw = { try onboarding.snapshot(to: $0) }
                close = { onboarding.close() }
            default:
                app.showSearchWindow(query: defaults.string(forKey: "debugQuery") ?? "")
                let search = app.searchWindow.search
                // The field with the cursor, as on screen (an offscreen window doesn't take it by itself).
                if defaults.bool(forKey: "debugFocus") { DispatchQueue.main.async { search.focusField() } }
                loaded = { search.query.isEmpty || search.hasResults }
                draw = { try app.searchWindow.snapshot(to: $0) }
                close = { app.searchWindow.close() }
            }
            let keys = defaults.string(forKey: "debugKeys")?.split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespaces)
            } ?? []
            waitUntil(loaded, deadline: Date().addingTimeInterval(30)) {
                log("window: \(page) loaded in \(ms(since: started)) (after a 0.5 s launch delay)")
                if let list = choices() { act(on: list) }
                waitUntil({ choices()?.estimatesDone ?? true }, deadline: Date().addingTimeInterval(30)) {
                    whenPicturesSettle {
                        save(page, draw, to: snapshotPath())
                        if let list = choices() { log("choices: \(describe(list))") }
                        if defaults.bool(forKey: "debugAdd"), app.settingsWindow.addSheet.isOpen {
                            app.settingsWindow.addSheet.add()
                            let settings = app.model.settings
                            log("debug: added; folders \(settings.roots.map { tildePath($0.path) }) · skipping "
                                + "\(settings.excludedFolders.map { tildePath($0.path) })")
                        }
                        if defaults.bool(forKey: "debugAdd"), app.settingsWindow.codeSheet.isOpen {
                            app.settingsWindow.codeSheet.add()
                            let settings = app.model.settings
                            log("debug: added; code folders \(settings.codeRoots.map { tildePath($0.path) }) · "
                                + "skipping \(settings.codeExcluded.map { tildePath($0.path) })")
                        }
                        press(keys, app, describe: { windowState(app) }) {
                            if defaults.bool(forKey: "debugCloseWindow") {
                                close()
                                log("window: closed")
                            }
                            if defaults.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
                        }
                    }
                }
            }
        }
    }

    // MARK: Open at login

    /// `-debugWrite BUNDLE`: brings that app forward and writes in the box that has the focus there, as a tap of
    /// the key does, logging what was read, what was written and what the box reads afterwards; then quits with
    /// -debugQuit YES.
    /// `-debugDictateFiles FOLDER`: each recording in it (.wav, .aiff, .m4a, by name) through dictation as it would
    /// go after you let go of the key, with the speech model and cleanup as set; nothing typed. Logs
    /// "dictfile: NAME │ SECONDS │ heard │ typed" for each, then quits with -debugQuit YES.
    private static func dictateFiles(in folder: String, _ app: AppController) {
        let url = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath)
        let files = ((try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["wav", "aiff", "aif", "m4a", "caf"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        Task { @MainActor in
            // The speech model loads first (as at launch).
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            log("dictfile: \(files.count) recordings, speech model \(app.dictation.speechModel.rawValue), "
                + "cleanup \(app.dictation.aiCleanup ? "on" : "off"), grammar \(app.dictation.grammarFix ? "on" : "off")")
            for file in files {
                let name = file.deletingPathExtension().lastPathComponent
                guard let result = await app.dictation.dictateFile(file) else {
                    log("dictfile: \(name) │ couldn't read it")
                    continue
                }
                let line = { (text: String) in text.replacingOccurrences(of: "\n", with: " ⏎ ") }
                log(String(format: "dictfile: %@ │ %.1f s │ %@ │ %@", name, result.seconds, line(result.heard),
                           line(result.typed)))
            }
            log("dictfile: done")
            if UserDefaults.standard.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
        }
    }

    /// `-debugVoices FOLDER`: its recordings (by name, each one person speaking) through the meeting's telling voices
    /// apart, as one call: logs "voices: NAME │ SECONDS │ voice N" for each, then quits with -debugQuit YES.
    private static func voices(in folder: String) {
        let url = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath)
        let files = ((try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["wav", "aiff", "aif", "m4a", "caf"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        Task { @MainActor in
            let started = Date()
            // `-debugVoiceExport PATH`: every recording's voiceprint written to a file, instead.
            if let path = UserDefaults.standard.string(forKey: "debugVoiceExport") {
                let count = await MeetingVoicesCheck.export(
                    files, to: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
                log(String(format: "voices: %d voiceprints written; done in %.1f s", count, Date().timeIntervalSince(started)))
                if UserDefaults.standard.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
                return
            }
            // `-debugVoiceTurns YES`: how well a stretch is cut where the speaker changes, instead.
            if UserDefaults.standard.bool(forKey: "debugVoiceTurns") {
                for line in await MeetingVoicesCheck.turns(files) { log("turns: \(line)") }
                log(String(format: "turns: done in %.1f s", Date().timeIntervalSince(started)))
                if UserDefaults.standard.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
                return
            }
            // `-debugVoicePairs YES`: how far apart the recordings' voiceprints are, by person, instead.
            if UserDefaults.standard.bool(forKey: "debugVoicePairs") {
                for line in await MeetingVoicesCheck.distances(files) { log("voices: \(line)") }
                log(String(format: "voices: done in %.1f s", Date().timeIntervalSince(started)))
                if UserDefaults.standard.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
                return
            }
            let results = await MeetingVoicesCheck.run(files)
            for result in results {
                log(String(format: "voices: %@ │ %.1f s │ %@", result.name, result.seconds,
                           result.voice.map { "voice \($0)" } ?? "none"))
            }
            log(String(format: "voices: done in %.1f s", Date().timeIntervalSince(started)))
            if UserDefaults.standard.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
        }
    }

    /// `-debugMeeting FOLDER`: its recordings (by name, in order; "NN-you-…" as your microphone, the rest as the call)
    /// through meeting notes as one meeting: transcribed, voices told apart, names found, notes written and the
    /// record saved. Logs "meeting script: …" lines, then quits with -debugQuit YES.
    private static func meetingScript(in folder: String, _ app: AppController) {
        let url = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath)
        let files = ((try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["wav", "aiff", "aif", "m4a", "caf"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        Task { @MainActor in
            // The speech model loads first (as at launch).
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            log("meeting script: \(files.count) recordings")
            let started = Date()
            let defaults = UserDefaults.standard
            let keep = (defaults.string(forKey: "debugMeetingRemember") ?? "").split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            await app.dictation.meeting.runScript(files, nameRest: defaults.bool(forKey: "debugMeetingNameRest"),
                                                  remember: keep)
            log(String(format: "meeting script: finished in %.1f s", Date().timeIntervalSince(started)))
            if defaults.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
        }
    }

    /// Meeting records (Phase 2). `-debugRecords FOLDER`: its recordings through meeting notes as one scripted meeting
    /// (as -debugMeeting), its sound kept, then the saved meeting checked (`MeetingMode.checkRecord`): sound, line
    /// times, renaming, exports, playing back, transcribing again. `-debugRecords ID` (a saved meeting's id, such as
    /// 2026-11-24T14-30-05): only the check, for a real meeting. `-debugImport FILE[|FILE…]`: recordings imported (on
    /// the second MeetingMode, as from the Meetings page), at the same time as the scripted meeting when both are given,
    /// then checked too. The notes are checked as well (`MeetingMode.checkNotes`), against expected-notes.json in the
    /// scripted meeting's folder when there is one, and its languages and translations against
    /// expected-languages.json (`MeetingMode.checkLanguages`); `-debugLiveNotes YES` updates them live along the way, and
    /// `-debugNotesPartMinutes N` writes the final notes of anything longer than N minutes in parts of N minutes.
    /// Logs "record check: …" lines; quits with -debugQuit YES.
    private static func records(_ app: AppController) {
        let defaults = UserDefaults.standard
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            var checks: [String] = []
            // Several recordings, one after another: "a.m4a|b.m4a".
            let files = (defaults.string(forKey: "debugImport") ?? "").split(separator: "|").map(String.init)
            let importing = Task { @MainActor () -> [String] in
                var ids: [String] = []
                let worker = app.dictation.makeMeetingWorker()
                for file in files {
                    let url = URL(fileURLWithPath: (file as NSString).expandingTildeInPath)
                    let started = Date()
                    do {
                        let record = try await worker.importRecording(url) { _ in }
                        log(String(format: "record check: import of %@ took %.0f s for %.0f s of sound (%.1f× real time), %d lines, %d speakers",
                                   url.lastPathComponent, Date().timeIntervalSince(started), record.duration,
                                   record.duration / max(1, Date().timeIntervalSince(started)), record.lines.count,
                                   record.speakers.count))
                        ids.append(record.id)
                    } catch {
                        log("record check: FAIL import of \(url.lastPathComponent): \(error.localizedDescription)")
                    }
                }
                return ids
            }
            if let target = defaults.string(forKey: "debugRecords") {
                let url = URL(fileURLWithPath: (target as NSString).expandingTildeInPath)
                var isFolder: ObjCBool = false
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue {
                    let files = ((try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? [])
                        .filter { ["wav", "aiff", "aif", "m4a", "caf"].contains($0.pathExtension.lowercased()) }
                        .sorted { $0.lastPathComponent < $1.lastPathComponent }
                    // What it must come to, when the folder says (expected-notes.json, expected-languages.json).
                    if let saved = await app.dictation.meeting.runScript(files) {
                        checks += await app.dictation.meeting.checkRecord(saved.deletingLastPathComponent().lastPathComponent,
                                                                          expected: url)
                    }
                } else {
                    checks += await app.dictation.meeting.checkRecord(target)
                }
            }
            for id in await importing.value {
                checks += await app.dictation.meeting.checkRecord(id)
            }
            // `-debugInterpret FILE -debugInterpretInto hi`: one press through the interpreter (Phase 5).
            if let press = defaults.string(forKey: "debugInterpret") {
                checks += await app.dictation.meeting.checkInterpreter(
                    URL(fileURLWithPath: (press as NSString).expandingTildeInPath),
                    into: defaults.string(forKey: "debugInterpretInto") ?? "hi")
            }
            let failed = checks.filter { $0.hasPrefix("FAIL") }.count
            log("record check: done, \(checks.filter { $0.hasPrefix("PASS") }.count) passed, \(failed) failed")
            if defaults.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
        }
    }

    /// `-debugSimulate FOLDER`: fourteen meetings between twenty Sarvam voices (`MeetingSimulation`), made once with
    /// your Sarvam key and kept in FOLDER, then run through meeting notes' voice telling-apart and voice library, one
    /// after the other: each person is named by hand in their first meeting and remembered, and should be recognised
    /// in every later one. Logs "simulate: …" and "meeting script: …" lines.
    private static func simulate(in folder: String, _ app: AppController) {
        let url = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath, isDirectory: true)
        Task { @MainActor in
            guard let meetings = await MeetingSimulation.prepare(in: url, log: { log($0) }) else {
                log("simulate: stopped")
                if UserDefaults.standard.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
                return
            }
            for (index, meeting) in meetings.enumerated() {
                let files = ((try? FileManager.default.contentsOfDirectory(at: meeting, includingPropertiesForKeys: nil)) ?? [])
                    .filter { $0.pathExtension == "wav" && !$0.lastPathComponent.hasPrefix(".") }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                log("simulate: meeting \(index + 1) starts, \(files.count) recordings")
                let people = Set(files.compactMap { $0.deletingPathExtension().lastPathComponent.split(separator: "-").last.map(String.init) })
                await app.dictation.meeting.runScript(files, voicesOnly: true, nameRest: true, remember: Array(people))
            }
            log("simulate: done")
            if UserDefaults.standard.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
        }
    }

    /// `-debugDumpWindow BUNDLE -debugDumpTo PATH`: what that app's windows show through Accessibility (each element's
    /// role, name, description, value and place), four times three seconds apart, to PATH-1.txt … PATH-4.txt: to find
    /// where a call app says who's speaking. Then quits with -debugQuit YES.
    private static func dumpWindow(of bundle: String, to path: String) {
        let base = (path as NSString).expandingTildeInPath
        Task { @MainActor in
            log("window: Accessibility \(AXIsProcessTrusted() ? "allowed" : "NOT allowed")")
            for round in 1...4 {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else {
                    log("window: \(bundle) isn't running")
                    break
                }
                let app = AXUIElementCreateApplication(running.processIdentifier)
                AXUIElementSetMessagingTimeout(app, 1)
                // Chrome, Edge, Teams and other web-built apps show what's inside the page only once asked.
                if round == 1 {
                    AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                    AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                }
                var lines: [String] = []
                // Its windows, asked for directly (an app's children can be only its menu bar), every one: the call
                // can be in any of them.
                var windowsValue: CFTypeRef?
                AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsValue)
                let windows = (windowsValue as? [AXUIElement]) ?? []
                lines.append("windows: \(windows.count)")
                var queue: [(AXUIElement, Int)] = windows.map { ($0, 0) }
                var visited = 0
                func text(_ element: AXUIElement, _ name: String) -> String {
                    var value: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success, let value else { return "" }
                    if let string = value as? String { return string }
                    if let number = value as? NSNumber { return number.stringValue }
                    if CFGetTypeID(value) == AXValueGetTypeID() {
                        let ax = value as! AXValue
                        var point = CGPoint.zero, size = CGSize.zero
                        if AXValueGetValue(ax, .cgPoint, &point) { return "\(Int(point.x)),\(Int(point.y))" }
                        if AXValueGetValue(ax, .cgSize, &size) { return "\(Int(size.width))×\(Int(size.height))" }
                    }
                    return ""
                }
                while !queue.isEmpty, visited < 8000 {
                    let (element, depth) = queue.removeFirst()
                    visited += 1
                    let parts = [("role", kAXRoleAttribute), ("sub", kAXSubroleAttribute), ("title", kAXTitleAttribute),
                                 ("desc", kAXDescriptionAttribute), ("value", kAXValueAttribute), ("help", kAXHelpAttribute),
                                 ("id", "AXIdentifier"), ("at", kAXPositionAttribute), ("size", kAXSizeAttribute),
                                 ("selected", kAXSelectedAttribute)]
                        .map { ($0.0, text(element, $0.1)) }.filter { !$0.1.isEmpty }
                        .map { "\($0.0)=\($0.1.prefix(120).replacingOccurrences(of: "\n", with: " "))" }
                    lines.append(String(repeating: "  ", count: depth) + parts.joined(separator: " · "))
                    var children: CFTypeRef?
                    let role = text(element, kAXRoleAttribute)
                    if role == "AXMenuBar" || role == "AXMenu" { continue }
                    if depth < 40, AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children) == .success,
                       let list = children as? [AXUIElement] {
                        queue.append(contentsOf: list.prefix(300).map { ($0, depth + 1) })
                    }
                }
                let file = "\(base)-\(round).txt"
                try? lines.joined(separator: "\n").write(toFile: file, atomically: true, encoding: .utf8)
                log("window: round \(round): \(visited) elements → \(file)")
            }
            log("window: done")
            if UserDefaults.standard.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
        }
    }

    private static func write(in bundle: String, _ app: AppController) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            log("write: trusted for Accessibility: \(AXIsProcessTrusted())")
            NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first?.activate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                Task { @MainActor in
                    await app.dictation.writeNow(echo: true)
                    log("write: finished")
                    if UserDefaults.standard.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
                }
            }
        }
    }

    private static func loginItem(_ app: AppController) {
        func status() -> String {
            switch SMAppService.mainApp.status {
            case .enabled: "enabled"
            case .requiresApproval: "requires approval (System Settings → Login Items)"
            case .notRegistered: "not registered"
            case .notFound: "not found"
            @unknown default: "unknown"
            }
        }
        log("login item: \(status()) at first · app at \(Bundle.main.bundlePath)")
        let on = app.setLaunchAtLogin(true)
        log("login item: turned on → \(on ?? "ok"), now \(status())")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            let off = app.setLaunchAtLogin(false)
            log("login item: turned off → \(off ?? "ok"), now \(status())")
            if UserDefaults.standard.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
        }
    }

    // MARK: First launch, start to finish

    private static let launched = Date()

    private static func stamp(_ what: String) {
        log("first launch: \(what) at \(String(format: "%.1f s", Date().timeIntervalSince(launched)))")
    }


    private static func runOnboarding(_ app: AppController) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard let onboarding = app.onboarding else {
                log("first launch: onboarding didn't open (folders or onboarded already set?)")
                return NSApp.terminate(nil)
            }
            stamp("onboarding open")
            onboardingStep(0, onboarding, app)
        }
    }

    /// How many steps the onboarding just run had (the panel's snapshot is numbered after them).
    private static var onboardingStepCount = 4

    /// Snapshots step `index` (of the steps this Mac gets), then presses its Continue (Get Started, Continue…, Done).
    /// On the folder step, `-debugChoices` acts on the list first; on the code step, `-debugSearchCode` turns it on.
    private static func onboardingStep(_ index: Int, _ onboarding: OnboardingController, _ app: AppController) {
        let state = onboarding.state
        onboardingStepCount = state.steps.count
        guard index < state.steps.count else { return waitForFirstIndex(app) }
        let name = "\(index + 1)-\(state.step)"
        if state.step == .code, UserDefaults.standard.bool(forKey: "debugSearchCode") { state.searchCode = true }
        waitUntil({ state.isLoaded }, deadline: Date().addingTimeInterval(60)) {
            if state.step == .folders { act(on: state.folders) }
            waitUntil({ state.isLoaded }, deadline: Date().addingTimeInterval(60)) {
                whenPicturesSettle {
                    save(name, { try onboarding.snapshot(to: $0) }, to: snapshotPath(name))
                    if state.step == .folders { log("choices: \(describe(state.folders))") }
                    stamp("step \(name) done")
                    state.next()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { onboardingStep(index + 1, onboarding, app) }
                }
            }
        }
    }

    // MARK: Folder lists

    /// `-debugChoices`: clicks and picks in a folder list, as described at the top.
    private static func act(on choices: FolderChoices) {
        guard let script = UserDefaults.standard.string(forKey: "debugChoices") else { return }
        func row(_ name: String) -> URL? { choices.rows.first { $0.path.hasSuffix("/" + name) } }
        for action in script.split(separator: ";").map(String.init) {
            let parts = action.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let (verb, name) = (parts[0], parts[1])
            switch verb {
            case "open":
                if let row = row(name) { choices.expanded.insert(row.path) } else { log("choices: no folder \(name)") }
            case "click":
                if let row = row(name) {
                    choices.toggle(row)
                } else if let row = row((name as NSString).deletingLastPathComponent) {
                    choices.toggle(subfolder: row.path + "/" + (name as NSString).lastPathComponent)
                } else {
                    log("choices: no folder \(name)")
                }
            case "add": choices.add([AppSettings.folderURL(name)])
            case "skip": choices.skip([AppSettings.folderURL(name)])
            case "unskip": choices.unskip(AppSettings.folderURL(name).path)
            case "types": choices.setTypes(name)
            default: log("choices: don't know \"\(verb)\"")
            }
            log("choices: \(action) → \(describe(choices))")
        }
    }

    /// What a folder list would apply, and how it shows.
    private static func describe(_ choices: FolderChoices) -> String {
        let marks = choices.rows.map { row in
            "\(row.lastPathComponent) \(choices.mark(row))"
                + (choices.searchedPart(of: row).map { String(format: " %.1f s", $0.seconds) } ?? "")
        }
        return "folders \(choices.roots.map { tildePath($0.path) }) · skipping \(choices.skipped.map { tildePath($0.path) })"
            + " · rows [\(marks.joined(separator: ", "))] · first pass ≈ \(roughDuration(choices.totalSeconds))"
            + (choices.note.map { " · note: \($0)" } ?? "")
    }

    private static func waitForFirstIndex(_ app: AppController) {
        var lastLog = Date()
        let finished = {
            if Date().timeIntervalSince(lastLog) > 10 {
                lastLog = Date()
                log("first launch: waiting · \(app.model.statusLine) · model \(app.download.progressText)")
            }
            guard app.download.isReady, case .idle = app.model.status.activity else { return false }
            return app.model.status.pending == 0 && app.model.status.searchable > 0
        }
        waitUntil(finished, deadline: Date().addingTimeInterval(45 * 60)) {
            stamp("model ready and first index done (\(app.model.statusLine))")
            let text = UserDefaults.standard.string(forKey: "debugQuery") ?? "zebra"
            searchInPanel(text, app, snapshot: snapshotPath("\(onboardingStepCount + 1)-panel")) {
                stamp("searched \"\(text)\"")
                if UserDefaults.standard.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
            }
        }
    }

    private static func waitUntil(_ condition: @escaping () -> Bool, deadline: Date, then body: @escaping () -> Void) {
        if condition() || Date() > deadline { return body() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { waitUntil(condition, deadline: deadline, then: body) }
    }

    // MARK: Panel keys

    private static func reshow(_ panel: SearchPanelController, times: Int, then done: @escaping () -> Void) {
        guard times > 0 else { return done() }
        panel.hide()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            panel.show()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                reshow(panel, times: times - 1, then: done)
            }
        }
    }

    /// Posts each key to the window that has the keyboard (the panel, Quick Look, a window), 0.5 s apart, and logs
    /// `describe()` after it. Not keys: `settings`, `window` and `panel` open those; `wait` just waits.
    private static func press(_ keys: [String], _ app: AppController, describe: @escaping () -> String,
                              then done: @escaping () -> Void) {
        guard let key = keys.first else { return done() }
        let next = { press(Array(keys.dropFirst()), app, describe: describe, then: done) }
        switch key {
        case "settings": app.showSettings()
        case "window": app.showSearchWindow()
        case "panel": app.panel.show()
        case "wait": break
        default:
            guard let event = keyEvent(key, window: NSApp.keyWindow?.windowNumber ?? app.panel.windowNumber) else {
                log("keys: don't know \"\(key)\"")
                return next()
            }
            NSApp.postEvent(event, atStart: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            let keyWindow = NSApp.keyWindow.map { window in
                window is QLPreviewPanel ? "Quick Look" : window is SearchPanelWindow ? "panel"
                    : window.title.isEmpty ? "\(Swift.type(of: window))" : window.title
            } ?? "none"
            log("keys: \(key) → \(describe()) · keyboard: \(keyWindow)" + (NSApp.isHidden ? " · app hidden" : ""))
            next()
        }
    }

    /// The panel's state, for key tests.
    private static func panelState(_ panel: SearchPanelController) -> String {
        let ids = panel.rowIDs
        let index = ids.firstIndex { $0 == panel.selection }.map { "\($0 + 1)" } ?? "-"
        let copied = panel.pasteboard.readObjects(forClasses: [NSURL.self])?.first as? URL
        let selected = panel.selection == SearchPanelController.weakerToggle ? "the weaker-matches fold"
            : panel.selectedRow?.name ?? "none"
        return "row \(index) of \(ids.count) (\(selected)) · weaker \(panel.showWeaker ? "shown" : "folded") · "
            + "query \"\(panel.query)\" · panel \(panel.isVisible ? "open" : "hidden") · "
            + "Quick Look \(panel.isPreviewing ? "open" : "closed")"
            + (copied.map { " · pasteboard: \($0.lastPathComponent)" } ?? "")
    }

    /// The search window's state, for key tests.
    private static func windowState(_ app: AppController) -> String {
        let search = app.searchWindow.search
        let rows = search.rows
        let index = rows.firstIndex { $0.id == search.selectedRow?.id }.map { "\($0 + 1)" } ?? "-"
        let previewing = QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
        return "cell \(index) of \(rows.count) (\(search.selectedRow?.name ?? "none")) · columns \(search.columns) · "
            + "filter \(search.filter?.title ?? "All") · query \"\(search.query)\" · "
            + "Quick Look \(previewing ? "open" : "closed")"
    }

    /// Selects the field's text (⌘A) and types `queries[0]` a key at a time, waits for its final results, then the rest.
    private static func type(_ queries: [String], in panel: SearchPanelController, every interval: Double,
                             then done: @escaping () -> Void) {
        guard let query = queries.first else { return done() }
        var events: [NSEvent] = []
        if let selectAll = characterEvent("a", modifiers: .command, window: panel.windowNumber) { events.append(selectAll) }
        events += query.compactMap { characterEvent(String($0), modifiers: [], window: panel.windowNumber) }
        panel.onFinalResults = {
            guard panel.query == query else { return }
            panel.onFinalResults = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                type(Array(queries.dropFirst()), in: panel, every: interval, then: done)
            }
        }
        for (index, event) in events.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + interval * Double(index)) {
                NSApp.postEvent(event, atStart: false)
            }
        }
    }

    /// -debugCompose YES: the calls a Korean input method makes while 사업자 is typed on the 2-Set keyboard (the syllable
    /// in progress is marked text, committed when the next one starts), one key every 0.25 s while results come in.
    /// Logs what the field ended with and how many keys found the composition cut short.
    private static func compose(in panel: SearchPanelController, then done: @escaping () -> Void) {
        guard UserDefaults.standard.bool(forKey: "debugCompose") else { return done() }
        guard let editor = panel.field?.currentEditor() as? NSTextView else {
            log("debug: compose: the field isn't being edited")
            return done()
        }
        editor.selectAll(nil)
        editor.delete(nil)
        // Each key: what it commits (the finished syllable), then the new marked text.
        let keys: [(commit: String, marked: String)] = [("", "ㅅ"), ("", "사"), ("", "상"), ("사", "어"), ("", "업"),
                                                          ("업", "ㅈ"), ("", "자")]
        let nowhere = NSRange(location: NSNotFound, length: 0)
        var cut = 0
        func press(_ index: Int) {
            guard index < keys.count else {
                log("debug: composed 사업자: the field says \"\(panel.field?.stringValue ?? "")\" (still marked: "
                    + "\(editor.hasMarkedText())); the composition was cut short before \(cut) of \(keys.count - 1) keys")
                return done()
            }
            if index > 0, !editor.hasMarkedText() { cut += 1 }
            let key = keys[index]
            if !key.commit.isEmpty { editor.insertText(key.commit, replacementRange: nowhere) }
            editor.setMarkedText(key.marked, selectedRange: NSRange(location: (key.marked as NSString).length, length: 0),
                                 replacementRange: nowhere)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { press(index + 1) }
        }
        press(0)
    }

    private static func characterEvent(_ character: String, modifiers: NSEvent.ModifierFlags, window: Int) -> NSEvent? {
        let code: UInt16 = character == " " ? 49 : letterCodes[character.lowercased()] ?? 0
        return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window, context: nil,
                                characters: character, charactersIgnoringModifiers: character, isARepeat: false,
                                keyCode: code)
    }

    private static func keyEvent(_ name: String, window: Int) -> NSEvent? {
        let table: [String: (UInt16, String, NSEvent.ModifierFlags)] = [
            "down": (125, "\u{F701}", []), "up": (126, "\u{F700}", []), "space": (49, " ", []),
            "esc": (53, "\u{1B}", []), "return": (36, "\r", []), "cmd+c": (8, "c", .command),
            "cmd+y": (16, "y", .command), "left": (123, "\u{F702}", []), "right": (124, "\u{F703}", []),
            "cmd+1": (18, "1", .command), "cmd+2": (19, "2", .command), "cmd+o": (31, "o", .command),
            "cmd+comma": (43, ",", .command),
        ]
        var entry = table[name]
        if entry == nil, name.count == 1, let code = letterCodes[name] { entry = (code, name, []) }
        guard let (code, characters, flags) = entry else { return nil }
        return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window, context: nil,
                                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
                                keyCode: code)
    }

    private static let letterCodes: [String: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45,
        "m": 46,
    ]

    /// The menu's header view, as it would show if the menu opened now.
    private static func drawMenuHeader(_ app: AppController, to url: URL) {
        let view = NSHostingView(rootView: MenuStatusView(model: app.model, dictation: app.dictation))
        view.frame.size = view.fittingSize
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        save("menu header", { try Snapshot.write(window, to: $0, cornerRadius: 6) }, to: url)
    }

    /// The menubar icon idle, at a few progress values, paused, and with an update waiting, scaled up, black on white
    /// (as a template it takes the bar's color).
    private static func drawIcons(to url: URL) {
        let states: [(Double?, Bool, Bool)] = [(nil, false, false), (0.0, false, false), (0.42, false, false),
                                               (0.9, false, false), (nil, true, false), (nil, false, true),
                                               (0.42, false, true)]
        let scale: CGFloat = 4, side: CGFloat = 18
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(side * scale) * states.count,
                                   pixelsHigh: Int(side * scale), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                   isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh).fill()
        for (index, (progress, paused, update)) in states.enumerated() {
            StatusIcon.image(progress: progress, paused: paused, update: update)
                .draw(in: NSRect(x: CGFloat(index) * side * scale, y: 0, width: side * scale, height: side * scale))
        }
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        log("icon: \(url.path)")
    }
}

extension DebugHooks {
    /// `-debugListen FILE`: every line of FILE through Live's listening rules, and through the model that judges the
    /// doubtful ones, for real; nothing is done with any of them. A line is a sentence, with what's around it in
    /// front ("film: open the door", "call owner: send me the file tonight"). A line's expected outcome can end it
    /// ("=> act", "=> pass"). Results to FILE.results.txt, and "listen test:" lines in the log.
    static func listenTest(file: String, _ app: AppController) {
        let path = (file as NSString).expandingTildeInPath
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            log("listen test: can't read \(file)")
            return
        }
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            var rows = ["Murmur listening test, \(Date())", ""]
            var right = 0, expected = 0
            for line in lines {
                let parts = line.components(separatedBy: "=>")
                let said = parts[0].trimmingCharacters(in: .whitespaces)
                let want = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces).lowercased() : ""
                let result = await app.dictation.listenTest(said)
                var mark = ""
                if !want.isEmpty {
                    expected += 1
                    let ok = result.hasPrefix(want.hasPrefix("act") ? "ACT" : "LET PASS")
                    if ok { right += 1 }
                    mark = ok ? "  [as expected]" : "  [EXPECTED \(want.uppercased())]"
                }
                log("listen test: \(said) → \(result)\(mark)")
                rows.append("\(said)\n    \(result)\(mark)\n")
            }
            if expected > 0 { rows.append("\(right) of \(expected) as expected") }
            log("listen test: done" + (expected > 0 ? ": \(right) of \(expected) as expected" : ""))
            try? rows.joined(separator: "\n").write(toFile: path + ".results.txt", atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
    }

    /// `-debugBrain FILE`: each non-empty line (not starting with #) through the new agent brain, one after another.
    /// `-debugLive FILE`: every line of FILE said in Live mode, in order, for real: the orb, the task ledger (a line
    /// can follow on from the one before), the model Live uses, Murmur's agent on the screen, split tasks. No
    /// microphone: each line is what Live would have heard. Answers and times to FILE.results.txt, "live test:" lines
    /// in the log (scripts/live-test.sh shows them as it runs).
    static func liveTest(file: String, _ app: AppController) {
        let path = (file as NSString).expandingTildeInPath
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            log("live test: can't read \(file)")
            return
        }
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        // A request's replies: the "reply: …" lines after it, said when it waits for the user (a sign-in, a code).
        var steps: [(request: String, replies: [String])] = []
        for line in lines {
            if line.lowercased().hasPrefix("reply:"), !steps.isEmpty {
                steps[steps.count - 1].replies.append(String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces))
            } else {
                steps.append((line, []))
            }
        }
        log("live test: \(steps.count) requests; Accessibility: \(AXIsProcessTrusted()), Screen Recording: "
            + "\(CGPreflightScreenCaptureAccess())")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            var rows = ["Murmur Live test, \(Date())", ""]
            let all = Date()
            for (index, step) in steps.enumerated() {
                log("live test: \(index + 1)/\(steps.count) \"\(step.request)\"")
                let start = Date()
                final class Box { var answer: String?; var done = false }
                let box = Box()
                Task { @MainActor in
                    box.answer = await app.dictation.runLiveTest(step.request)
                    box.done = true
                }
                var replies = step.replies
                var waitedSince: Date?
                while !box.done {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard app.dictation.isWaitingForUser else { waitedSince = nil; continue }
                    let since = waitedSince ?? Date()
                    waitedSince = since
                    // A moment for the card to be seen (and for you to do your part), then the next reply.
                    if !replies.isEmpty, Date().timeIntervalSince(since) > 4 {
                        let reply = replies.removeFirst()
                        log("live test: replying \"\(reply)\"")
                        app.dictation.replyForTest(reply)
                        waitedSince = nil
                    } else if replies.isEmpty, Date().timeIntervalSince(since) > 180 {
                        log("live test: nothing to reply after 3 minutes; ending the wait")
                        app.dictation.replyForTest("I can't do that now: stop here and say what's left.")
                        waitedSince = nil
                    }
                }
                let row = "\(index + 1). \"\(step.request)\" (\(String(format: "%.1f", Date().timeIntervalSince(start))) s): "
                    + (box.answer ?? "(no answer)")
                log("live test: done \(row.prefix(400))")
                rows.append(row)
                // Time to read the answer before the next request, as you would (a minute at most).
                var reading = 0
                while app.dictation.answerShowing, reading < 120 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    reading += 1
                }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
            app.dictation.endLiveTest()
            rows.append("")
            rows.append("All \(steps.count) in \(String(format: "%.1f", Date().timeIntervalSince(all))) s")
            log("live test: finished in \(String(format: "%.1f", Date().timeIntervalSince(all))) s")
            try? rows.joined(separator: "\n").write(toFile: path + ".results.txt", atomically: true, encoding: .utf8)
            if UserDefaults.standard.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
        }
    }

    static func brainTest(file: String, live: Bool, _ app: AppController) {
        let path = (file as NSString).expandingTildeInPath
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            log("brain test: can't read \(file)")
            return
        }
        let requests = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        log("brain test: \(requests.count) requests, \(live ? "live" : "dry run"); trusted for Accessibility: "
            + "\(AXIsProcessTrusted()), Screen Recording: \(CGPreflightScreenCaptureAccess())")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            var lines = ["Murmur new brain test (\(live ? "live" : "dry run")), \(Date())", ""]
            for request in requests {
                let start = Date()
                let answer = await app.dictation.runNewBrainTest(request, dryRun: !live)
                let row = "\"\(request)\" (\(String(format: "%.1f", Date().timeIntervalSince(start))) s): "
                    + (answer ?? "(no answer)")
                log("brain test: \(row.prefix(400))")
                lines.append(row)
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
            try? lines.joined(separator: "\n").write(toFile: path + ".results.txt", atomically: true, encoding: .utf8)
            if UserDefaults.standard.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
        }
    }
}

extension DebugHooks {
    /// `-debugWindows "open 4 tabs on the same screen in chrome;open two finder windows side by side"`: each sentence
    /// through the quick commands (it must reach arrange_windows), then the tool itself, in this app with its own
    /// Accessibility and Automation permissions. Every window is read back from where it actually is.
    static func windowsCheck(_ sentences: String, out: String) {
        let said = sentences.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            var lines = ["Murmur window check, \(Date())",
                         "Accessibility: \(AXIsProcessTrusted() ? "allowed" : "NOT allowed (System Settings → Privacy & Security → Accessibility → Murmur)")",
                         ""]
            var passed = AXIsProcessTrusted()
            // Each app is arranged once; its other sentences only have to reach the tool (each run opens new windows:
            // 17 Dec, three Chrome sentences left 16 windows open). Everything opened is closed at the end.
            var arranged: [String: WindowLayout.Tiled] = [:]
            for sentence in said {
                // "in the second window open instagram": the site in that window, read back from the browser.
                if let action = QuickCommands.parse(sentence), action.tool == "open_in_window" {
                    let request = action.arguments["request"] ?? ""
                    let result = WindowLayout.openInWindow(request)
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    let parts = request.split(separator: " ").map(String.init)
                    let site = WindowLayout.siteURL(parts.dropFirst().joined(separator: " ")).flatMap { URL(string: $0)?.host } ?? "?"
                    let tiled = WindowLayout.lastTiled
                    let n = tiled.flatMap { WindowLayout.position(parts.first ?? "", count: $0.ids.count, columns: $0.columns) } ?? 0
                    let now = WindowLayout.address(inWindow: n) ?? "(couldn't read it)"
                    let landed = now.contains(site.replacingOccurrences(of: "www.", with: ""))
                    lines.append("\(landed ? "✅" : "❌") \"\(sentence)\" → open_in_window \"\(request)\"")
                    lines.append("   \(result) Window \(n) shows \(now)")
                    if !landed { passed = false }
                    continue
                }
                guard let action = QuickCommands.parse(sentence), action.tool == "arrange_windows" else {
                    lines.append("❌ \"\(sentence)\" didn't reach arrange_windows (\(QuickCommands.parse(sentence)?.tool ?? "no quick command"))")
                    passed = false
                    continue
                }
                let request = action.arguments["windows"] ?? ""
                let key = WindowLayout.parse(request).app.replacingOccurrences(of: "google ", with: "")
                if arranged[key] != nil {
                    lines.append("✅ \"\(sentence)\" → arrange_windows \"\(request)\" (reaches the tool; not run again)")
                    continue
                }
                let r = await WindowLayout.arrangeReport(request)
                if let tiled = WindowLayout.lastTiled, r.ok { arranged[key] = tiled }
                lines.append("\(r.ok ? "✅" : "❌") \"\(sentence)\" → arrange_windows \"\(request)\"")
                lines.append("   \(r.app): wanted \(r.wanted), had \(r.before) on this screen, made \(r.made.isEmpty ? "none" : r.made.joined(separator: ", ")), tiled \(r.tiled), in place \(r.placed)")
                lines.append("   \(r.summary)")
                for note in r.notes { lines.append("   • \(note)") }
                if !r.ok { passed = false }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
            // A moment to see them, then the windows this check opened are closed.
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            for tiled in arranged.values {
                if let problem = WindowLayout.close(tiled) {
                    lines.append("   (couldn't close \(tiled.app)'s test windows: \(problem))")
                } else {
                    lines.append("Closed the \(tiled.ids.count) \(tiled.app) windows the check opened.")
                }
            }
            lines += ["", "RESULT: \(passed ? "PASS" : "FAIL")"]
            let text = lines.joined(separator: "\n")
            log("window check:\n\(text)")
            try? text.write(toFile: (out as NSString).expandingTildeInPath, atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
    }
}

