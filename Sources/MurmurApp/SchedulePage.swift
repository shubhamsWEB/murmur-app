import AgentKit
import SwiftUI

/// Scheduled: what Murmur will do later by itself, and a chat to set more up as you'd say it ("remind me at 6 to
/// call Mom", "every weekday at 9, open my calendar"). Each task shows when it runs next and how it repeats, with
/// Run now and Cancel. The list follows the schedule as it changes (a task added by voice, one that ran).
struct SchedulePage: View {
    let app: AppController
    let state: HomeState

    @State private var draft = ""
    @State private var chat: [Message] = []
    @State private var working = false
    @FocusState private var typing: Bool

    struct Message: Identifiable {
        let id = UUID()
        let mine: Bool
        let text: String
    }

    static let examples = ["Remind me in 10 minutes to stretch", "Every weekday at 9:30, open my calendar",
                           "Every morning at 8, check the weather in the background", "What's scheduled?"]

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            PageHeader(title: "Scheduled",
                       subtitle: "Tasks and reminders Murmur carries out later by itself, and what it does in the "
                           + "background. Type one as you'd say it.")
            conversation
            // Once a second: the times ("in 2 minutes") stay true, and tasks added by voice or that ran show up.
            TimelineView(.periodic(from: .now, by: 1)) { context in
                list(now: context.date)
            }
            BackgroundSection(app: app)
        }
    }

    // MARK: The chat

    private var conversation: some View {
        SettingsSection {
            VStack(alignment: .leading, spacing: 10) {
                if chat.isEmpty {
                    Text("Try one of these, or write your own:")
                        .font(.system(size: 12.5)).foregroundStyle(Theme.ink2)
                    ScheduleExamplesRow(Self.examples) { example in
                        Button(example) { send(example) }
                            .buttonStyle(.murmurSecondaryCompact)
                            .disabled(working)
                    }
                } else {
                    ForEach(chat) { message in bubble(message) }
                }
                if working {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Setting it up…").font(.system(size: 12.5)).foregroundStyle(Theme.ink2)
                    }
                }
                HStack(spacing: 8) {
                    TextField("Remind me at 6 pm to call Mom…", text: $draft, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13.5))
                        .lineLimit(1...4)
                        .focused($typing)
                        .onSubmit { send(draft) }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.cardAlt))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.control))
                    Button {
                        send(draft)
                    } label: {
                        Image(systemName: "arrow.up").font(.system(size: 12, weight: .bold))
                    }
                    .buttonStyle(.murmurPrimaryCompact)
                    .disabled(working || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.return, modifiers: [])
                }
            }
            .padding(14)
        }
    }

    private func bubble(_ message: Message) -> some View {
        HStack {
            if message.mine { Spacer(minLength: 60) }
            Text(markdown(message.text))
                .font(.system(size: 13))
                .foregroundStyle(message.mine ? Theme.onPrimary : Theme.ink)
                .textSelection(.enabled)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(message.mine ? Theme.primary : Theme.fill))
                .fixedSize(horizontal: false, vertical: true)
            if !message.mine { Spacer(minLength: 60) }
        }
    }

    private func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }

    private func send(_ text: String) {
        let said = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !said.isEmpty, !working else { return }
        draft = ""
        chat.append(Message(mine: true, text: said))
        working = true
        Task { @MainActor in
            let reply = await app.dictation.chatSchedule(said)
            chat.append(Message(mine: false, text: reply))
            working = false
            typing = true
        }
    }

    // MARK: The list

    @ViewBuilder
    private func list(now: Date) -> some View {
        let jobs = TaskSchedule.shared.jobs
        SettingsSection(jobs.isEmpty ? "Coming up" : "Coming up · \(jobs.count)") {
            if jobs.isEmpty {
                Text("Nothing scheduled yet. Ask above, or say it to Murmur anywhere: “in 2 minutes, open Sudoku Clan”.")
                    .font(.system(size: 13)).foregroundStyle(Theme.ink2)
                    .padding(14)
            } else {
                ForEach(Array(jobs.enumerated()), id: \.element.id) { index, job in
                    if index > 0 { Rectangle().fill(Theme.hairline).frame(height: 1).padding(.leading, 46) }
                    row(job, now: now)
                }
            }
        }
    }

    private func row(_ job: ScheduledJob, now: Date) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: job.kind == .remind ? "bell" : "sparkles")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.accentText)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Theme.accentTint))
            VStack(alignment: .leading, spacing: 3) {
                Text(job.request)
                    .font(.system(size: 13.5, weight: .medium)).foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail(job, now: now))
                    .font(.system(size: 12)).foregroundStyle(Theme.ink2)
            }
            Spacer(minLength: 8)
            if job.kind == .task {
                Button(job.inBackground ? "In the background" : "On screen") {
                    TaskSchedule.shared.update(job.id) { $0.runsIn = $0.inBackground ? nil : "background" }
                }
                .buttonStyle(.murmurSecondaryCompact)
                .help(job.inBackground
                      ? "Runs in Murmur’s own browser with nothing on your screen, and leaves a report below. Click to run it on your screen instead."
                      : "Runs on your screen, as if you’d said it then. Click to run it in the background instead (for tasks that only need websites, your calendar or connected apps).")
            }
            Button("Run now") { app.dictation.runScheduledNow(job) }
                .buttonStyle(.murmurSecondaryCompact)
                .help(job.kind == .remind ? "Show the reminder now" : "Do it now (it stays scheduled)")
            Button {
                TaskSchedule.shared.cancel(job.id)
            } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
            }
            .buttonStyle(.murmurSecondaryCompact)
            .help("Cancel it")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private func detail(_ job: ScheduledJob, now: Date) -> String {
        var parts = [ScheduleTime.describe(job.runAt, now: now)]
        if job.repeats != .none { parts.append("repeats \(job.repeats == .weekdays ? "on weekdays" : job.repeats.rawValue)") }
        if job.kind == .remind { parts.append("reminder") }
        if let last = job.lastRun { parts.append("last ran \(last.formatted(date: .abbreviated, time: .shortened))") }
        return parts.joined(separator: " · ")
    }
}

/// Buttons that wrap onto the next line when there isn't room.
private struct ScheduleExamplesRow<Item: Hashable, Content: View>: View {
    let items: [Item]
    let content: (Item) -> Content

    init(_ items: [Item], @ViewBuilder content: @escaping (Item) -> Content) {
        self.items = items
        self.content = content
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { ForEach(items, id: \.self) { content($0) } }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) { ForEach(items.prefix(2), id: \.self) { content($0) } }
                HStack(spacing: 8) { ForEach(items.dropFirst(2), id: \.self) { content($0) } }
            }
            VStack(alignment: .leading, spacing: 8) { ForEach(items, id: \.self) { content($0) } }
        }
    }
}
