import AgentKit
import AppKit
import MurmurBrowser
import SwiftUI
import VoiceKit

/// On the Scheduled page: what Murmur is doing and has done in the background (in its own browser, off the screen).
/// A task under way shows what it's on and can be stopped; one that wants a yes shows what for, with the answers; a
/// finished one opens to its report. Under them, Murmur's browser: whether it's ready, a button to open it in a
/// window (to sign in to the sites the tasks should use), and the sites it's signed in to.
struct BackgroundSection: View {
    let app: AppController

    @ObservedObject private var background = BackgroundRuns.shared
    @State private var draft = ""
    @State private var open: String?
    @State private var reply = ""
    @State private var problem: String?
    @State private var showSites = false
    @State private var confirmForget = false

    var body: some View {
        let _ = background.revision
        VStack(alignment: .leading, spacing: 28) {
            runsSection
            browserSection
        }
        .onChange(of: background.focus) { _, id in
            // A notification was clicked: its run opens.
            guard let id else { return }
            open = id
            background.markSeen(id)
            background.focus = nil
        }
        .onAppear {
            if let id = background.focus {
                open = id
                background.markSeen(id)
                background.focus = nil
            }
        }
    }

    // MARK: Runs

    private var runsSection: some View {
        let runs = background.runs
        let active = runs.filter(\.isActive).count
        return SettingsSection(active > 0 ? "In the background · \(active) running" : "In the background") {
            HStack(spacing: 8) {
                TextField("Do something in the background now: “find the cheapest flight to Raipur on Friday”…", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .lineLimit(1...4)
                    .onSubmit { start() }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.cardAlt))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.control))
                Button {
                    start()
                } label: {
                    Image(systemName: "arrow.up").font(.system(size: 12, weight: .bold))
                }
                .buttonStyle(.murmurPrimaryCompact)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help("Start it now, off the screen")
            }
            .padding(14)
            if runs.isEmpty {
                Rectangle().fill(Theme.hairline).frame(height: 1)
                Text("Tasks that only need websites, your calendar or your connected apps can run here: in Murmur’s own "
                     + "browser, with nothing on your screen, and a report when they’re done. Type one above, say "
                     + "“…in the background” to Murmur, or schedule one and set it to run in the background.")
                    .font(.system(size: 13)).foregroundStyle(Theme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(14)
            } else {
                ForEach(runs) { run in
                    Rectangle().fill(Theme.hairline).frame(height: 1)
                    row(run)
                }
            }
        }
    }

    private func start() {
        let said = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !said.isEmpty else { return }
        draft = ""
        background.run(said)
    }

    private func row(_ run: BackgroundRun) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: symbol(run))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.accentText)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Theme.accentTint))
                VStack(alignment: .leading, spacing: 3) {
                    Text(run.name)
                        .font(.system(size: 13.5, weight: run.seen || run.isActive ? .medium : .semibold))
                        .foregroundStyle(Theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(detail(run))
                        .font(.system(size: 12)).foregroundStyle(Theme.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                pill(run)
                if run.isActive {
                    Button("Stop") { background.stop(run.id) }
                        .buttonStyle(.murmurSecondaryCompact)
                } else {
                    Button(open == run.id ? "Close" : "Open") {
                        open = open == run.id ? nil : run.id
                        background.markSeen(run.id)
                    }
                    .buttonStyle(.murmurSecondaryCompact)
                }
            }
            if case .asking(let need) = run.state { asking(run, need) }
            if open == run.id, !run.isActive { report(run) }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private func symbol(_ run: BackgroundRun) -> String {
        switch run.state {
        case .queued: "clock"
        case .running: "sparkles"
        case .asking, .needsYou: "hand.raised"
        case .done: "checkmark"
        case .failed: "exclamationmark.triangle"
        case .stopped: "stop"
        }
    }

    @ViewBuilder
    private func pill(_ run: BackgroundRun) -> some View {
        switch run.state {
        case .queued: Pill(text: "Waiting", tone: .neutral)
        case .running: Pill(text: "Working", tone: .busy)
        case .asking(.question): Pill(text: "Has a question", tone: .attention)
        case .asking: Pill(text: "Needs your yes", tone: .attention)
        case .needsYou: Pill(text: "Needs you", tone: .attention)
        case .done: if !run.seen { Pill(text: "New", tone: .good) }
        case .failed: Pill(text: "Didn’t finish", tone: .attention)
        case .stopped: Pill(text: "Stopped", tone: .neutral)
        }
    }

    private func detail(_ run: BackgroundRun) -> String {
        var parts: [String] = []
        switch run.state {
        case .queued:
            parts.append("Waiting its turn")
        case .running:
            parts.append(run.progress.isEmpty ? "Working" : run.progress)
        case .asking:
            parts.append("Waiting for you")
        default:
            if let finished = run.finished { parts.append(finished.formatted(date: .abbreviated, time: .shortened)) }
            if !run.title.isEmpty { parts.append(run.request) }
        }
        if run.jobID != nil { parts.append("scheduled") }
        return parts.joined(separator: " · ")
    }

    /// What a run is asking, with the answers.
    @ViewBuilder
    private func asking(_ run: BackgroundRun, _ need: Need) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // What kind of thing it's asking to do, said by Murmur; the line under it can quote a page's words.
            if case .approval(let kind, _, _) = need {
                Text(kind.name)
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.ink3)
            }
            Text(need.line)
                .font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
            if case .question = need {
                HStack(spacing: 8) {
                    TextField("Your answer", text: $reply)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.cardAlt))
                        .onSubmit { send(run) }
                    Button("Answer") { send(run) }
                        .buttonStyle(.murmurPrimaryCompact)
                        .disabled(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else {
                HStack(spacing: 8) {
                    Button("Yes, this once") { background.answer(run.id, .allowed) }
                        .buttonStyle(.murmurPrimaryCompact)
                    if run.jobID != nil {
                        Button("Always for this task") { background.answer(run.id, .always) }
                            .buttonStyle(.murmurSecondaryCompact)
                            .help("Don’t ask again for this kind of thing (for a site: on that site) when this scheduled task runs")
                    }
                    Button("No") { background.answer(run.id, .refused) }
                        .buttonStyle(.murmurSecondaryCompact)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.accentTint))
        .padding(.leading, 34)
    }

    private func send(_ run: BackgroundRun) {
        let said = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !said.isEmpty else { return }
        reply = ""
        background.answer(run.id, .answer(said))
    }

    /// A finished run, opened: the report, what it saved, where it looked, and what can be done next.
    @ViewBuilder
    private func report(_ run: BackgroundRun) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if case .needsYou(let need) = run.state {
                Text(need.line)
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.accentText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(text(run.report))
                .font(.system(size: 13)).foregroundStyle(Theme.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if !run.files.isEmpty {
                HStack(spacing: 8) {
                    Text("Saved:").font(.system(size: 12)).foregroundStyle(Theme.ink2)
                    ForEach(run.files, id: \.self) { path in
                        Button((path as NSString).lastPathComponent) {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                        }
                        .buttonStyle(.murmurSecondaryCompact)
                        .help("Show it in Finder")
                    }
                }
            }
            if !run.sites.isEmpty {
                Text("Looked at: " + run.sites.joined(separator: ", "))
                    .font(.system(size: 12)).foregroundStyle(Theme.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                switch run.need {
                case .signIn(let site, _) where site.contains("."):
                    Button("Sign in to \(site)…") { openBrowser(at: "https://" + site) }
                        .buttonStyle(.murmurPrimaryCompact)
                        .help("Opens Murmur’s browser in a window on that site. Sign in, close the window, then run this again.")
                case .botCheck(let site) where site.contains("."):
                    Button("Open \(site)…") { openBrowser(at: "https://" + site) }
                        .buttonStyle(.murmurPrimaryCompact)
                        .help("Opens Murmur’s browser in a window on that site, for you to get past its check. Then run this again.")
                default:
                    EmptyView()
                }
                Button("Run again") {
                    if let again = background.again(run.id) { open = again.id }
                }
                .buttonStyle(.murmurSecondaryCompact)
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(run.report, forType: .string)
                }
                .buttonStyle(.murmurSecondaryCompact)
                Spacer()
                Button("Remove") {
                    open = nil
                    background.remove(run.id)
                }
                .buttonStyle(.murmurSecondaryCompact)
                .help("Remove this report and the files it saved")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.cardAlt))
        .padding(.leading, 34)
    }

    /// The report with its bold and lists, and no live links: its words came from a model that read web pages, so an
    /// address is shown as text to read, not something to click.
    private func text(_ report: String) -> AttributedString {
        var shown = (try? AttributedString(markdown: report, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(report)
        shown.link = nil
        return shown
    }

    // MARK: Murmur's browser

    private var browserSection: some View {
        SettingsSection("Murmur’s browser") {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(browserTitle)
                        .font(.system(size: 13.5, weight: .medium)).foregroundStyle(Theme.ink)
                    Text("Background tasks work in Murmur’s own browser, separate from yours. To let them use a site you "
                         + "sign in to, open it here and sign in once: Murmur keeps the sign-in, never your password.")
                        .font(.system(size: 12)).foregroundStyle(Theme.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if background.windowOpen {
                    Button("Close its window") { background.closeBrowser() }
                        .buttonStyle(.murmurSecondaryCompact)
                } else {
                    Button("Open Murmur’s browser…") { openBrowser(at: nil) }
                        .buttonStyle(.murmurSecondaryCompact)
                }
            }
            .padding(14)
            if case .installing(let fraction) = background.browser {
                ThinProgress(fraction: fraction).frame(height: 4).padding(.horizontal, 14).padding(.bottom, 12)
            }
            if let problem {
                Rectangle().fill(Theme.hairline).frame(height: 1)
                HStack(alignment: .top, spacing: 8) {
                    Text(problem)
                        .font(.system(size: 12.5)).foregroundStyle(Theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    if problem.contains("stop") {
                        Button("Stop them and open") { openBrowser(at: nil, stopping: true) }
                            .buttonStyle(.murmurSecondaryCompact)
                    }
                    Button("OK") { self.problem = nil }
                        .buttonStyle(.murmurSecondaryCompact)
                }
                .padding(14)
            }
            Rectangle().fill(Theme.hairline).frame(height: 1)
            HStack(spacing: 8) {
                Button(showSites ? "Hide the sites it’s signed in to" : "Show the sites it’s signed in to") {
                    showSites.toggle()
                    if showSites { background.refreshSites() }
                }
                .buttonStyle(.murmurSecondaryCompact)
                Spacer()
            }
            .padding(14)
            if showSites { sites }
        }
        .alert("Forget every site?", isPresented: $confirmForget) {
            Button("Forget everything", role: .destructive) {
                Task {
                    if await background.forgetEverything() == false {
                        problem = "Murmur’s browser is in use now (a task, or its window). Try again when it’s done."
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Murmur’s browser will be signed out of everything, as if new. Your own browser isn’t touched.")
        }
    }

    private var browserTitle: String {
        switch background.browser {
        case .unknown: "Murmur gets its browser by itself the first time it’s needed"
        case .installing(let fraction):
            fraction.map { "Getting Murmur’s browser ready… \(Int($0 * 100))%" } ?? "Getting Murmur’s browser ready…"
        case .ready(let version): background.windowOpen ? "Open in a window now" : "Ready (Chrome for Testing \(version))"
        case .problem(let why): why
        }
    }

    @ViewBuilder
    private var sites: some View {
        if let sites = background.sites {
            if sites.isEmpty {
                Text("It isn’t signed in to anything yet.")
                    .font(.system(size: 12.5)).foregroundStyle(Theme.ink2)
                    .padding(.horizontal, 14).padding(.bottom, 14)
            } else {
                Text("Sites that left a sign-in or other cookies in Murmur’s browser:")
                    .font(.system(size: 12)).foregroundStyle(Theme.ink2)
                    .padding(.horizontal, 14).padding(.bottom, 6)
                ForEach(sites, id: \.self) { site in
                    HStack(spacing: 8) {
                        Text(site).font(.system(size: 13)).foregroundStyle(Theme.ink)
                        Spacer()
                        Button("Forget") { background.forget(site: site) }
                            .buttonStyle(.murmurSecondaryCompact)
                            .help("Sign Murmur’s browser out of \(site) and clear what it stored")
                    }
                    .padding(.horizontal, 14).padding(.vertical, 5)
                }
                HStack {
                    Spacer()
                    Button("Forget everything…") { confirmForget = true }
                        .buttonStyle(.murmurDestructive)
                }
                .padding(14)
            }
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Asking the browser…").font(.system(size: 12.5)).foregroundStyle(Theme.ink2)
            }
            .padding(.horizontal, 14).padding(.bottom, 14)
        }
    }

    private func openBrowser(at address: String?, stopping: Bool = false) {
        problem = nil
        Task {
            problem = await background.openBrowser(at: address, stoppingTasks: stopping)
        }
    }
}
