import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VoiceKit

/// Meetings: every meeting kept on this Mac, newest first. Search across all of them (a name, a decision, a number)
/// and jump to the line that said it; open one to read its notes, play it back from any line and follow along, rename
/// its speakers, give it a title, export it, or transcribe it again. Import a recording or video to make it a meeting.
struct MeetingsPage: View {
    let app: AppController
    let state: HomeState
    @ObservedObject private var store = MeetingStore.shared
    @StateObject private var replay = MeetingReplay()
    @State private var query = ""
    /// The meeting open, and the line to show first (from a search).
    @State private var openID: String?
    @State private var openLine: Int?
    @State private var openLegacy: URL?
    @State private var copied: URL?
    @State private var silentMinutes = 10
    @State private var keepAudio = true
    @State private var vault: URL?

    var body: some View {
        let _ = state.revision
        Group {
            if let id = openID, let record = store.record(id) {
                MeetingDetail(record: record, store: store, replay: replay, query: query, firstLine: openLine) {
                    replay.stop()
                    openID = nil
                    openLine = nil
                }
            } else {
                list
            }
        }
        .onAppear {
            store.load()
            silentMinutes = MeetingMode.silentMinutes
            keepAudio = MeetingMode.keepAudio
            vault = MeetingStore.vaultFolder
        }
        .onChange(of: app.dictation.meetingNotesRunning) { store.load() }
        .onChange(of: store.finished) {
            if let id = store.finished { open(id) }
        }
    }

    private func open(_ id: String, line: Int? = nil) {
        openLine = line
        openID = id
    }

    // MARK: The list

    private var list: some View {
        VStack(alignment: .leading, spacing: 24) {
            PageHeader(title: "Meetings",
                       subtitle: "Your calls, newest first: notes, who said what, and the sound to play back. Murmur "
                           + "offers to take them when a call starts.") {
                HStack(spacing: 8) {
                    Button("Import recording…") { importRecording() }
                        .buttonStyle(.murmurSecondary)
                        .help("Make a meeting from an audio or video file: transcribed, speakers told apart, notes written")
                    Button(app.dictation.meetingNotesRunning ? "Show notes" : "Take notes now") {
                        app.dictation.startMeetingNotes()
                    }
                    .buttonStyle(.murmurPrimary)
                }
            }
            .tourTarget(.meetingsPage)
            JobBanner(store: store)
            SettingsSection {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Theme.ink3)
                    TextField("Search every meeting: a name, a decision, a number", text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13.5))
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .foregroundStyle(Theme.ink3)
                            .accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
            .tourTarget(.meetingsSearch)
            let records = store.records.filter { $0.matches(query) }
            let legacy = filteredLegacy
            if store.records.isEmpty && store.legacy.isEmpty {
                SettingsSection {
                    Text("No meetings yet. Start notes from here or the menu bar, say yes when Murmur offers as a call "
                         + "starts, or import a recording.")
                        .font(.system(size: 13)).foregroundStyle(Theme.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(18)
                }
                .tourTarget(.meetingsList)
            } else if records.isEmpty && legacy.isEmpty {
                Text("No meeting mentions “\(query)”.").font(.system(size: 13)).foregroundStyle(Theme.ink2)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(records) { record in
                        MeetingRow(record: record, query: query) { line in open(record.id, line: line) }
                            .tourTarget(record.id == records.first?.id ? .meetingsList : nil)
                    }
                    ForEach(legacy) { meeting in
                        legacyCard(meeting).tourTarget(records.isEmpty && meeting.url == legacy.first?.url ? .meetingsList : nil)
                    }
                }
            }
            PeopleSection()
            settings
        }
    }

    private var settings: some View {
        SettingsSection {
            SettingRow(title: "Keep each meeting's sound",
                       detail: "So you can play a meeting back from any line and transcribe it again. About 30 MB an "
                           + "hour, kept only on this Mac. Your microphone isn't kept while it's muted.") {
                MurmurSwitch(label: "Keep each meeting's sound", isOn: $keepAudio)
                    .onChange(of: keepAudio) { MeetingMode.keepAudio = keepAudio }
            }
            RowDivider()
            SettingRow(title: "Copy to a folder",
                       detail: vault.map { "Every meeting is also saved to \($0.lastPathComponent), with frontmatter for "
                           + "Obsidian, and kept up to date. A copy you edit there is left as you made it." }
                           ?? "Also save every meeting to a folder you choose, such as an Obsidian vault.") {
                HStack(spacing: 6) {
                    if vault != nil {
                        Button("Stop") {
                            MeetingStore.vaultFolder = nil
                            vault = nil
                        }
                        .buttonStyle(.murmurSecondaryCompact)
                    }
                    Button(vault == nil ? "Choose…" : "Change…") { chooseVault() }
                        .buttonStyle(.murmurSecondaryCompact)
                }
            }
            RowDivider()
            SettingRow(title: "End by itself",
                       detail: "A meeting you start yourself (a call in a browser, a room) ends after this long "
                           + "with no one speaking. One Murmur starts for a call ends when the call does.") {
                Picker("", selection: $silentMinutes) {
                    Text("5 min").tag(5)
                    Text("10 min").tag(10)
                    Text("20 min").tag(20)
                    Text("Never").tag(0)
                }
                .labelsHidden()
                .fixedSize()
                .onChange(of: silentMinutes) { MeetingMode.silentMinutes = silentMinutes }
            }
            RowDivider()
            SettingRow(title: "Markdown copies", detail: "Each meeting's notes and transcript, in Documents › Murmur Meetings.") {
                Button("Open folder") { showFolder() }.buttonStyle(.murmurSecondaryCompact)
            }
        }
    }

    private var filteredLegacy: [SavedMeeting] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        let all = store.legacy.compactMap(SavedMeeting.init(url:)).sorted { $0.date > $1.date }
        guard !words.isEmpty else { return all }
        return all.filter { meeting in
            let haystack = (meeting.title + " " + meeting.text).lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }
    }

    /// A meeting from before records were kept: its notes, to read in place.
    private func legacyCard(_ meeting: SavedMeeting) -> some View {
        let expanded = openLegacy == meeting.url
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                openLegacy = expanded ? nil : meeting.url
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(meeting.title).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(Theme.ink)
                            .multilineTextAlignment(.leading)
                        Text(meeting.subtitle).font(.system(size: 12.5)).foregroundStyle(Theme.ink2)
                        if !expanded, let gist = meeting.gist {
                            Text(gist).font(.system(size: 13)).foregroundStyle(Theme.ink2)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .padding(.top, 2)
                        }
                    }
                    Spacer(minLength: 8)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.ink3)
                        .padding(.top, 4)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(meeting.title), \(meeting.subtitle)")
            .accessibilityHint(expanded ? "Hides the notes" : "Shows the notes")
            if expanded {
                RowDivider()
                VStack(alignment: .leading, spacing: 14) {
                    MeetingNotesText(markdown: meeting.notes)
                        .textSelection(.enabled)
                    HStack(spacing: 8) {
                        Button(copied == meeting.url ? "Copied" : "Copy notes") {
                            MeetingExport.copy(meeting.notes)
                            copied = meeting.url
                        }
                        .buttonStyle(.murmurSecondaryCompact)
                        Button("Show file") { NSWorkspace.shared.activateFileViewerSelecting([meeting.url]) }
                            .buttonStyle(.murmurSecondaryCompact)
                        Button("Open") { NSWorkspace.shared.open(meeting.url) }
                            .buttonStyle(.murmurSecondaryCompact)
                    }
                }
                .padding(18)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).strokeBorder(Theme.line))
    }

    private func importRecording() {
        let panel = NSOpenPanel()
        panel.title = "Import a recording"
        panel.message = "Choose an audio or video file. Murmur transcribes it on this Mac (or with the meeting's speech "
            + "choice), tells the speakers apart and writes notes."
        panel.allowedContentTypes = [.audio, .movie, .mpeg4Movie, .quickTimeMovie, .mpeg4Audio, .mp3, .wav, .aiff]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        store.importRecording(url)
    }

    private func chooseVault() {
        let panel = NSOpenPanel()
        panel.title = "Copy meetings to a folder"
        panel.message = "Choose a folder, such as an Obsidian vault or a folder inside one."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        MeetingStore.vaultFolder = url
        vault = url
        // The meetings already here go there too.
        for record in store.records { store.exportToVault(record.id) }
    }

    private func showFolder() {
        guard let folder = MeetingMode.folder else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }
}

/// "3:05", or "1:02:05" past an hour.
func meetingClock(_ seconds: Double) -> String {
    let s = Int(max(0, seconds).rounded(.down))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
}

/// An import or a transcription under way, and the last one's problem.
private struct JobBanner: View {
    @ObservedObject var store: MeetingStore

    var body: some View {
        if let job = store.job {
            SettingsSection {
                VStack(alignment: .leading, spacing: 8) {
                    Text(job.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.ink)
                    ProgressView(value: job.progress).tint(Theme.primary)
                    Text("You can keep using Murmur, and take meeting notes, meanwhile.")
                        .font(.system(size: 12)).foregroundStyle(Theme.ink3)
                }
                .padding(18)
            }
        } else if let problem = store.problem {
            SettingsSection {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warn)
                    Text(problem).font(.system(size: 13)).foregroundStyle(Theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("OK") { store.problem = nil }.buttonStyle(.murmurSecondaryCompact)
                }
                .padding(18)
            }
        }
    }
}

/// One meeting in the list: its title, when, how long, who; the first line of its notes, or, while searching, the
/// lines that matched (each opens the meeting there).
private struct MeetingRow: View {
    let record: MeetingRecord
    let query: String
    let open: (Int?) -> Void

    var body: some View {
        let hits = query.trimmingCharacters(in: .whitespaces).isEmpty ? [] : Array(record.lines(matching: query).prefix(3))
        VStack(alignment: .leading, spacing: 0) {
            Button { open(nil) } label: {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(record.title).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(Theme.ink)
                            .multilineTextAlignment(.leading)
                        Text(subtitle).font(.system(size: 12.5)).foregroundStyle(Theme.ink2)
                        if hits.isEmpty, let gist {
                            Text(gist).font(.system(size: 13)).foregroundStyle(Theme.ink2)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .padding(.top, 2)
                        }
                    }
                    Spacer(minLength: 8)
                    if record.audio != nil {
                        Image(systemName: "waveform").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.ink3)
                            .padding(.top, 4)
                            .help("Its sound is kept: it plays back from any line")
                    }
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.ink3)
                        .padding(.top, 4)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(record.title), \(subtitle)")
            .accessibilityHint("Opens the meeting")
            if !hits.isEmpty {
                RowDivider()
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(hits) { line in
                        Button { open(line.id) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(meetingClock(line.t)).font(.system(size: 11.5).monospacedDigit()).foregroundStyle(Theme.ink3)
                                    .frame(width: 44, alignment: .leading)
                                Text(record.label(line)).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.ink)
                                Text(line.text).font(.system(size: 12.5)).foregroundStyle(Theme.ink2).lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens the meeting at this line")
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).strokeBorder(Theme.line))
    }

    private var subtitle: String {
        var parts = [record.started.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())]
        if record.imported != nil { parts.append("imported") } else if let app = record.app { parts.append(app) }
        let minutes = Int((record.duration / 60).rounded())
        parts.append(minutes < 1 ? "under a minute" : "\(minutes) min")
        let people = record.participants.filter { $0 != "You" }
        if !people.isEmpty { parts.append(people.count == 1 ? people[0] : "\(people.count) speakers") }
        return parts.joined(separator: " · ")
    }

    /// The first bullet of the notes, as a preview.
    private var gist: String? {
        if let summary = record.notes?.summary, !summary.isEmpty { return summary }
        return record.notesMarkdown.components(separatedBy: .newlines)
            .first { $0.hasPrefix("- ") && !$0.hasPrefix("- [") }
            .map { String($0.dropFirst(2)) }
    }
}

/// One meeting open: its title (yours to change), the player, its notes and transcript, and what you can do with it.
private struct MeetingDetail: View {
    let record: MeetingRecord
    @ObservedObject var store: MeetingStore
    @ObservedObject var replay: MeetingReplay
    let query: String
    let firstLine: Int?
    let close: () -> Void

    @State private var title = ""
    @State private var tab = Tab.transcript
    @State private var hasSound = false
    /// The voice being renamed, and the line it was clicked on (the popover hangs off that line).
    @State private var renaming: Int?
    @State private var renamingLine: Int?
    @State private var newName = ""
    @State private var confirmDelete = false
    @State private var copied = false
    /// Follow along: the transcript scrolls to the line being played.
    @State private var follow = true
    /// The lines a note you clicked came from, and the first of them, to scroll to.
    @State private var highlighted: Set<Int> = []
    @State private var jumpLine: Int?
    /// What translated lines show (kept for every meeting, and the exports).
    @AppStorage("meeting.show") private var show = MeetingExport.Show.both.rawValue

    enum Tab: String, CaseIterable { case notes = "Notes", transcript = "Transcript" }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Button(action: close) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                    Text("Meetings")
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.ink2)
            }
            .buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 6) {
                TextField("Title", text: $title)
                    .textFieldStyle(.plain)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                    .onSubmit { store.retitle(record.id, title == autoTitle ? "" : title) }
                    .help("Click to change the title; Return keeps it")
                Text(subtitle).font(.system(size: 13)).foregroundStyle(Theme.ink2)
            }
            JobBanner(store: store)
            if hasSound { PlayerBar(replay: replay) }
            actions
            Picker("", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 240)
            switch tab {
            case .notes:
                SettingsSection {
                    if let notes = record.notes, !notes.isEmpty {
                        MeetingNotesView(notes: notes, owner: { record.ownerLabel($0) },
                                         words: { id in record.lines.first { $0.id == id }?.text
                                             .split(whereSeparator: \.isWhitespace).count ?? 0 },
                                         showTitle: false,
                                         style: MeetingNotesView.Style(text: Theme.ink, secondary: Theme.ink2, faint: Theme.ink3,
                                                                       accent: Theme.accentText, chip: Theme.fill, size: 14),
                                         jump: { jump($0) },
                                         edit: { kind, original, evidence, text, done in
                                             store.editNote(record.id, kind: kind, original: original, evidence: evidence,
                                                            to: text, done: done)
                                         })
                            .padding(18)
                    } else {
                        MeetingNotesText(markdown: MeetingExport.notes(record))
                            .textSelection(.enabled)
                            .padding(18)
                    }
                }
            case .transcript:
                transcript
            }
        }
        .task(id: record.id) {
            highlighted = []
            title = record.title
            if firstLine != nil { tab = .transcript }
            hasSound = await replay.load(record)
        }
        .onChange(of: record.title) { title = record.title }
        .alert("Delete this meeting?", isPresented: $confirmDelete) {
            Button("Move to Bin", role: .destructive) {
                store.delete(record.id)
                close()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its notes, transcript and sound go to the Bin. A copy in your own folder stays.")
        }
    }

    private var autoTitle: String {
        var plain = record
        plain.customTitle = nil
        return plain.title
    }

    private var subtitle: String {
        var parts = [record.started.formatted(.dateTime.weekday(.wide).day().month(.wide).hour().minute())]
        if let imported = record.imported { parts.append("from \(imported)") } else if let app = record.app { parts.append(app) }
        parts.append(meetingClock(record.duration))
        let people = record.participants
        if !people.isEmpty { parts.append(people.joined(separator: ", ")) }
        return parts.joined(separator: " · ")
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button(copied ? "Copied" : "Copy notes") {
                MeetingExport.copy(MeetingExport.notes(record))
                copied = true
            }
            .buttonStyle(.murmurSecondaryCompact)
            .help("Copies the notes with their headings, to paste into Mail, Notes, Docs or Slack")
            Menu("Export") {
                ForEach(MeetingStore.FileKind.allCases, id: \.self) { kind in
                    Button(kind.display) { save(kind) }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            if record.audio != nil {
                Menu("Transcribe again") {
                    ForEach(MeetingMode.Speech.allCases, id: \.self) { speech in
                        Button(speech == .dictation ? "On this Mac (the dictation model)" : speech.display) {
                            store.transcribeAgain(record.id, with: speech)
                        }
                        .disabled(!speech.hasKey)
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(store.job != nil)
                .help("Each line transcribed again from the meeting's sound; speakers and times stay")
            }
            Menu("Language") {
                Menu("Translate into") {
                    ForEach(MeetingLanguage.offered, id: \.self) { code in
                        Button(MeetingLanguage.name(code)) { store.translate(record.id, into: code) }
                    }
                }
                Menu("Write the notes in") {
                    ForEach(MeetingLanguage.offered, id: \.self) { code in
                        Button(MeetingLanguage.name(code)) { store.rewriteNotes(record.id, language: code) }
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(store.job != nil)
            .help("Translate what was said, or have the notes written in another language")
            Spacer(minLength: 0)
            Button("Show in Finder") { showInFinder() }.buttonStyle(.murmurSecondaryCompact)
            Button("Delete") { confirmDelete = true }.buttonStyle(.murmurDestructive)
        }
    }

    private var transcript: some View {
        let current = replay.loaded == record.id && (replay.playing || replay.time > 0) ? record.line(at: replay.time)?.id : nil
        let hits = Set(record.lines(matching: query).map(\.id))
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(hasSound ? "Click a line to play from it." : "This meeting's sound wasn't kept.")
                    .font(.system(size: 12.5)).foregroundStyle(Theme.ink3)
                Spacer()
                if record.lines.contains(where: { $0.translation != nil }) {
                    Picker("Translated lines", selection: $show) {
                        ForEach(MeetingExport.Show.allCases, id: \.self) { Text($0.display).tag($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 230)
                    .help("What translated lines show here and in the exports")
                }
                if hasSound {
                    Toggle("Follow along", isOn: $follow).toggleStyle(.checkbox).font(.system(size: 12.5))
                }
            }
            SettingsSection {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(record.lines) { line in
                                row(line, current: current == line.id, hit: hits.contains(line.id))
                                    .id(line.id)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .frame(minHeight: 360, maxHeight: 560)
                    .onAppear {
                        if let firstLine { proxy.scrollTo(firstLine, anchor: .center) }
                        DispatchQueue.main.async { scroll(proxy) }
                    }
                    .onChange(of: jumpLine) { scroll(proxy) }
                    .onChange(of: current) {
                        guard follow, replay.playing, let current else { return }
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(current, anchor: .center) }
                    }
                }
            }
        }
    }

    /// A note clicked: the lines it came from, shown in the transcript and played from the first.
    private func jump(_ evidence: [Int]) {
        let lines = record.lines.filter { evidence.contains($0.id) }
        guard let first = lines.first else { return }
        highlighted = Set(lines.map(\.id))
        tab = .transcript
        jumpLine = first.id
        if hasSound { replay.play(first) }
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        guard let line = jumpLine else { return }
        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(line, anchor: .center) }
        jumpLine = nil
    }

    private func row(_ line: MeetingRecord.Line, current: Bool, hit: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(meetingClock(line.t)).font(.system(size: 11.5).monospacedDigit()).foregroundStyle(Theme.ink3)
                .frame(width: 48, alignment: .leading)
            speaker(line)
            VStack(alignment: .leading, spacing: 2) {
                let chosen = MeetingExport.Show(rawValue: show) ?? .both
                Text(chosen == .translation ? (line.translation ?? line.text) : line.text)
                    .font(.system(size: 13.5)).foregroundStyle(Theme.ink)
                if chosen == .both, let translation = line.translation {
                    Text(translation).font(.system(size: 13).italic()).foregroundStyle(Theme.ink2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(current ? Theme.accentTint : highlighted.contains(line.id) || hit ? Theme.fill : Color.clear)
                .padding(.horizontal, 4)
        )
        .contentShape(Rectangle())
        .onTapGesture { if hasSound { replay.play(line) } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(hasSound ? .isButton : [])
        .accessibilityHint(hasSound ? "Plays from this line" : "")
    }

    /// Who said a line; the call's voices can be renamed from here.
    @ViewBuilder
    private func speaker(_ line: MeetingRecord.Line) -> some View {
        let label = record.label(line)
        if let voice = line.voice, !line.isYou {
            Button {
                newName = record.voices.first { $0.voice == voice }?.name ?? ""
                renaming = voice
                renamingLine = line.id
            } label: {
                Text(label).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accentText)
            }
            .buttonStyle(.plain)
            .frame(width: 110, alignment: .leading)
            .help("Rename this speaker everywhere in the meeting")
            .popover(isPresented: Binding(get: { renamingLine == line.id },
                                          set: { if !$0 { renaming = nil; renamingLine = nil } })) {
                renamePopover(voice, label: label)
            }
        } else {
            Text(label).font(.system(size: 13, weight: .semibold)).foregroundStyle(line.isYou ? Theme.ink2 : Theme.ink)
                .frame(width: 110, alignment: .leading)
        }
    }

    private func renamePopover(_ voice: Int, label: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Who is \(label)?").font(.system(size: 13.5, weight: .semibold))
            TextField("Their name", text: $newName)
                .textFieldStyle(.roundedBorder)
                .frame(width: 220)
                .onSubmit { rename(voice) }
            Text("Every line of theirs, and the notes, use the new name.")
                .font(.system(size: 11.5)).foregroundStyle(Theme.ink3)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if record.voices.first(where: { $0.voice == voice })?.name != nil {
                    Button("Remove name") {
                        newName = ""
                        rename(voice)
                    }
                    .buttonStyle(.murmurSecondaryCompact)
                }
                Spacer()
                Button("Rename") { rename(voice) }.buttonStyle(.murmurPrimaryCompact)
            }
        }
        .padding(14)
        .frame(width: 250)
    }

    private func rename(_ voice: Int) {
        store.rename(record.id, voice: voice, to: newName)
        renaming = nil
        renamingLine = nil
    }

    private func save(_ kind: MeetingStore.FileKind) {
        guard let file = store.file(record, kind) else {
            store.problem = "Couldn't make the \(kind.display) file."
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = file.name
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try file.data.write(to: url, options: .atomic)
        } catch {
            store.problem = "Couldn't save it: \(error.localizedDescription)"
        }
    }

    private func showInFinder() {
        if let folder = MeetingMode.folder {
            let markdown = folder.appendingPathComponent(record.markdownFile ?? MeetingExport.markdownName(record))
            if FileManager.default.fileExists(atPath: markdown.path) {
                NSWorkspace.shared.activateFileViewerSelecting([markdown])
                return
            }
        }
        if let root = MeetingRecord.folder { NSWorkspace.shared.activateFileViewerSelecting([record.folder(under: root)]) }
    }
}

/// Playing a meeting back: play or pause, ten seconds back or on, where it is, and how fast.
private struct PlayerBar: View {
    @ObservedObject var replay: MeetingReplay
    @State private var scrubbing: Double?

    var body: some View {
        SettingsSection {
            HStack(spacing: 12) {
                Button { replay.toggle() } label: {
                    Image(systemName: replay.playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Theme.primary))
                        .foregroundStyle(Theme.onPrimary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(replay.playing ? "Pause" : "Play")
                Button { replay.skip(-10) } label: { Image(systemName: "gobackward.10") }
                    .buttonStyle(.plain).foregroundStyle(Theme.ink2).accessibilityLabel("Back 10 seconds")
                Button { replay.skip(10) } label: { Image(systemName: "goforward.10") }
                    .buttonStyle(.plain).foregroundStyle(Theme.ink2).accessibilityLabel("On 10 seconds")
                Text(meetingClock(scrubbing ?? replay.time)).font(.system(size: 12).monospacedDigit()).foregroundStyle(Theme.ink2)
                    .frame(width: 52, alignment: .trailing)
                Slider(value: Binding(get: { scrubbing ?? replay.time }, set: { scrubbing = $0 }),
                       in: 0...max(1, replay.duration)) { editing in
                    if !editing, let at = scrubbing {
                        replay.seek(to: at)
                        scrubbing = nil
                    }
                }
                .tint(Theme.primary)
                Text(meetingClock(replay.duration)).font(.system(size: 12).monospacedDigit()).foregroundStyle(Theme.ink3)
                    .frame(width: 52, alignment: .leading)
                Picker("Speed", selection: $replay.speed) {
                    ForEach([Float(0.75), 1, 1.25, 1.5, 2], id: \.self) { speed in
                        Text(speed == 1 ? "1×" : String(format: "%g×", speed)).tag(speed)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .help("Playback speed")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }
}

/// One saved meeting: its file, title, when, which app, and its notes (the part before the transcript).
struct SavedMeeting: Identifiable {
    var id: URL { url }
    let url: URL
    let title: String
    let date: Date
    let app: String?
    let text: String
    let notes: String
    let lines: Int

    init?(url: URL) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        self.url = url
        self.text = text
        // "2026-11-18 01.30 Zoom.md": the date and the app from the name; the file's date otherwise.
        let name = url.deletingPathExtension().lastPathComponent
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        let stamp = String(name.prefix(16))
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        date = formatter.date(from: stamp) ?? modified ?? .distantPast
        let rest = name.dropFirst(min(17, name.count)).trimmingCharacters(in: .whitespaces)
        app = rest.isEmpty || rest == "Meeting" ? nil : rest
        let parts = text.components(separatedBy: "\n## Transcript")
        notes = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        lines = parts.count > 1 ? parts[1].components(separatedBy: "\n\n").filter { $0.hasPrefix("**") }.count : 0
        let heading = notes.components(separatedBy: .newlines).first { $0.hasPrefix("# ") }
        title = heading.map { String($0.dropFirst(2)).trimmingCharacters(in: .whitespaces) } ?? (app.map { "\($0) meeting" } ?? "Meeting")
    }

    var subtitle: String {
        var parts = [date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())]
        if let app { parts.append(app) }
        if lines > 0 { parts.append("\(lines) lines") }
        return parts.joined(separator: ", ")
    }

    /// The first bullet of the notes, as a preview.
    var gist: String? {
        notes.components(separatedBy: .newlines)
            .first { $0.hasPrefix("- ") && !$0.hasPrefix("- [") }
            .map { String($0.dropFirst(2)) }
    }
}

/// People: the voices you asked Murmur to remember, so later meetings name them. Kept only on this Mac.
private struct PeopleSection: View {
    @State private var people: [VoiceProfile] = []
    @State private var confirmAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("People").font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.ink)
                Spacer()
                if !people.isEmpty {
                    Button("Delete all") { confirmAll = true }.buttonStyle(.murmurSecondaryCompact)
                }
            }
            Text("Voices you asked Murmur to remember, so your next meetings name them. Their voiceprints stay on this "
                 + "Mac. In a meeting, click a speaker on the Transcript tab and choose Remember this voice.")
                .font(.system(size: 12.5)).foregroundStyle(Theme.ink2)
                .fixedSize(horizontal: false, vertical: true)
            if !people.isEmpty {
                SettingsSection {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(people) { person in
                            PersonRow(person: person) { load() }
                            if person.id != people.last?.id { RowDivider() }
                        }
                    }
                }
            }
        }
        .onAppear(perform: load)
        .alert("Delete every saved voice?", isPresented: $confirmAll) {
            Button("Delete all", role: .destructive) {
                VoiceLibrary.shared.forgetAll()
                load()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your next meetings won't name anyone by voice. Past meetings keep their names.")
        }
    }

    private func load() { people = VoiceLibrary.shared.profiles }
}

private struct PersonRow: View {
    let person: VoiceProfile
    let changed: () -> Void
    @State private var name = ""
    @State private var notes = ""
    @State private var confirm = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Name", text: $name)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14, weight: .semibold))
                    .onSubmit { VoiceLibrary.shared.update(person.id, name: name); changed() }
                TextField("Notes: company, role, what to remember", text: $notes)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.ink2)
                    .onSubmit { VoiceLibrary.shared.update(person.id, notes: notes); changed() }
                Text("Learned from \(person.samples) stretches of speech · last heard "
                     + person.lastSeen.formatted(date: .abbreviated, time: .omitted))
                    .font(.system(size: 11.5)).foregroundStyle(Theme.ink3)
            }
            Spacer(minLength: 8)
            Button("Delete") { confirm = true }.buttonStyle(.murmurSecondaryCompact)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .onAppear {
            name = person.name
            notes = person.notes
        }
        .onChange(of: notes) { VoiceLibrary.shared.update(person.id, notes: notes) }
        .alert("Delete \(person.name)'s voiceprint?", isPresented: $confirm) {
            Button("Delete", role: .destructive) {
                VoiceLibrary.shared.forget(person.id)
                changed()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your next meetings won't recognise them. Past meetings keep their names.")
        }
    }
}
