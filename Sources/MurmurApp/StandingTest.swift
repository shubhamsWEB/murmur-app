import AppKit
import AgentKit
import ApplicationServices
import VoiceKit

/// The standing test of everyday tasks (`-debugTasks FILE`, scripts/agent-tasks): each task's setup is run, its command
/// goes through the agent as if spoken with the command key held, and what it was meant to do is checked against the
/// real apps (a file made, the app or window in front, the answer, the log, a shell check). Results go to
/// FILE.results.txt and to the log as "tasks: …" lines, so a change to the harness is measured on the same thirty tasks
/// every time, not on the one task that prompted it.
///
/// A task is one line, `id ‖ setup ‖ command ‖ checks ‖ approve ‖ after:tidy-up`, the checks separated by ` ;; `
/// (separators a shell line never uses, so a setup or a check can be any shell line):
///   file:GLOB      a file matching GLOB was made during the task (~ is the home folder)
///   front:NAME     the app in front is NAME (contains, any case)
///   title:TEXT     the window in front's title contains TEXT
///   answer:TEXT    the answer shown contains TEXT;  answer!:TEXT  it doesn't
///   log:TEXT       the agent's log for the task contains TEXT;  log!:TEXT  it doesn't
///   clipboard:TEXT the clipboard's text contains TEXT
///   sh:COMMAND     the shell command succeeds (exit 0)
/// `approve`: yes answers the task's approvals yes (default no: nothing is sent, deleted or granted). Lines starting
/// with # are notes. `after:COMMAND` runs after the checks (to tidy up). A setup of `-` is none.
enum StandingTest {
    struct Item {
        let id: String
        let setup: String
        let command: String
        let checks: [String]
        let approve: Bool
        let after: String
    }

    static func parse(_ text: String) -> [Item] {
        text.split(separator: "\n").compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
            let fields = line.components(separatedBy: " ‖ ").map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count >= 4 else { return nil }
            return Item(id: fields[0], setup: fields[1], command: fields[2],
                        checks: fields[3].components(separatedBy: " ;; ").map { $0.trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty },
                        approve: fields.count > 4 && fields[4].lowercased() == "yes",
                        after: fields.count > 5 ? fields[5].replacingOccurrences(of: "after:", with: "") : "")
        }
    }

    static func run(file: String, _ app: AppController) {
        guard let text = try? String(contentsOfFile: (file as NSString).expandingTildeInPath, encoding: .utf8) else {
            log("tasks: can't read \(file)")
            return
        }
        var only = UserDefaults.standard.string(forKey: "debugTasksOnly")?.split(separator: ",").map(String.init) ?? []
        only = only.map { $0.trimmingCharacters(in: .whitespaces) }
        let tasks = parse(text).filter { only.isEmpty || only.contains($0.id) }
        log("tasks: \(tasks.count) to run; trusted for Accessibility: \(AXIsProcessTrusted())")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            var lines: [String] = ["Murmur standing test, \(Date())", ""]
            var passed = 0
            for task in tasks {
                let (ok, detail, seconds, steps) = await runOne(task, app)
                if ok { passed += 1 }
                let row = "\(ok ? "PASS" : "FAIL") \(task.id) (\(String(format: "%.0f", seconds)) s, \(steps) steps)\(ok ? "" : ": " + detail)"
                log("tasks: \(row)")
                lines.append(row)
            }
            let summary = "\(passed) of \(tasks.count) passed"
            log("tasks: \(summary)")
            lines += ["", summary]
            let out = (file as NSString).expandingTildeInPath + ".results.txt"
            try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
            if UserDefaults.standard.bool(forKey: "debugQuit") { NSApp.terminate(nil) }
        }
    }

    @MainActor
    private static func runOne(_ task: Item, _ app: AppController) async -> (Bool, String, Double, Int) {
        log("tasks: — \(task.id): \"\(task.command)\"")
        if !task.setup.isEmpty, task.setup != "-" { _ = shell(task.setup) }
        try? await Task.sleep(nanoseconds: 1_800_000_000)
        let started = Date()
        AppLog.shared.startCapture()
        let (answer, trace) = await app.dictation.runTestCommand(task.command, approve: task.approve)
        try? await Task.sleep(nanoseconds: 800_000_000)
        let logged = AppLog.shared.endCapture().joined(separator: "\n")
        var failures: [String] = []
        for check in task.checks where !passes(check, started: started, answer: answer ?? "", logged: logged) {
            failures.append(check)
        }
        if !task.after.isEmpty { _ = shell(task.after) }
        let detail = failures.isEmpty ? "" : "failed " + failures.joined(separator: ", ")
            + (answer.map { " · answer: \(String($0.prefix(160)).replacingOccurrences(of: "\n", with: " "))" } ?? "")
        return (failures.isEmpty, detail, Date().timeIntervalSince(started), trace.steps.count)
    }

    @MainActor
    private static func passes(_ check: String, started: Date, answer: String, logged: String) -> Bool {
        guard let colon = check.firstIndex(of: ":") else { return false }
        let kind = String(check[..<colon]).lowercased()
        let value = String(check[check.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        func has(_ text: String) -> Bool { text.range(of: value, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        switch kind {
        case "file": return madeSince(started, matching: (value as NSString).expandingTildeInPath)
        case "front": return has(NSWorkspace.shared.frontmostApplication?.localizedName ?? "")
        case "title": return has(frontWindowTitle())
        case "answer": return has(answer)
        case "answer!": return !has(answer)
        case "log": return has(logged)
        case "log!": return !has(logged)
        case "clipboard": return has(NSPasteboard.general.string(forType: .string) ?? "")
        case "sh": return shell(value) == 0
        default: return false
        }
    }

    private static func frontWindowTitle() -> String {
        guard let app = NSWorkspace.shared.frontmostApplication else { return "" }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window else { return "" }
        var title: CFTypeRef?
        AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &title)
        return title as? String ?? ""
    }

    /// A file matching the pattern (a * matches anything) made since the task started.
    private static func madeSince(_ started: Date, matching pattern: String) -> Bool {
        let folder = (pattern as NSString).deletingLastPathComponent
        let name = (pattern as NSString).lastPathComponent
        let regex = "^" + NSRegularExpression.escapedPattern(for: name).replacingOccurrences(of: "\\*", with: ".*") + "$"
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return files.contains { file in
            guard file.range(of: regex, options: .regularExpression) != nil,
                  let made = (try? FileManager.default.attributesOfItem(atPath: folder + "/" + file))?[.creationDate] as? Date
            else { return false }
            return made >= started.addingTimeInterval(-1)
        }
    }

    /// Runs a line in zsh (30 s at most); its exit status.
    @discardableResult
    private static func shell(_ line: String) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", line]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return -1 }
        let deadline = Date().addingTimeInterval(30)
        while process.isRunning, Date() < deadline { usleep(100_000) }
        if process.isRunning { process.terminate(); return -1 }
        return process.terminationStatus
    }
}
