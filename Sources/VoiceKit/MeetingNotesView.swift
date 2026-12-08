import SwiftUI

/// A meeting's notes as data, shown (Phase 3): the summary, decisions, action items with their owners, a section per
/// topic with its points, and the names and terms used. Clicking an item shows the lines it came from (the panel's
/// transcript; the Meetings page also plays from there). Items resting on one short line say so, items new in the last
/// update are marked, and, where `edit` is given, you can change, tick or delete any item: your change is kept over
/// every later pass.
public struct MeetingNotesView: View {
    public struct Style {
        public var text: Color
        public var secondary: Color
        public var faint: Color
        public var accent: Color
        public var chip: Color
        public var size: CGFloat

        public init(text: Color, secondary: Color, faint: Color, accent: Color, chip: Color, size: CGFloat = 13.5) {
            self.text = text
            self.secondary = secondary
            self.faint = faint
            self.accent = accent
            self.chip = chip
            self.size = size
        }

        static let panel = Style(text: Palette.text, secondary: Palette.clay, faint: Palette.clay.opacity(0.75),
                                 accent: Palette.coralDeep, chip: Palette.line)
    }

    let notes: MeetingNotes
    let owner: (String) -> String
    let words: (Int) -> Int
    let fresh: Set<String>
    let jump: ([Int]) -> Void
    let edit: ((_ kind: String, _ original: String, _ evidence: [Int], _ text: String, _ done: Bool?) -> Void)?
    let style: Style
    let showTitle: Bool

    public init(notes: MeetingNotes, owner: @escaping (String) -> String, words: @escaping (Int) -> Int,
                fresh: Set<String> = [], showTitle: Bool = true, style: Style? = nil,
                jump: @escaping ([Int]) -> Void,
                edit: ((_ kind: String, _ original: String, _ evidence: [Int], _ text: String, _ done: Bool?) -> Void)? = nil) {
        self.notes = notes
        self.owner = owner
        self.words = words
        self.fresh = fresh
        self.showTitle = showTitle
        self.style = style ?? .panel
        self.jump = jump
        self.edit = edit
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if showTitle, !notes.title.isEmpty {
                Text(notes.title).font(.system(size: style.size + 4, weight: .semibold)).foregroundStyle(style.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !notes.summary.isEmpty {
                NoteRow(kind: "summary", text: notes.summary, evidence: [], style: style, thin: false, isNew: false,
                        jump: nil, edit: edit) {
                    Text(notes.summary).font(.system(size: style.size)).foregroundStyle(style.text).lineSpacing(2)
                }
            }
            if !notes.decisions.isEmpty {
                section("Decisions") {
                    ForEach(Array(notes.decisions.enumerated()), id: \.offset) { _, decision in
                        NoteRow(kind: "decision", text: decision.text, evidence: decision.evidence, style: style,
                                thin: thin(decision.evidence), isNew: isNew("d", decision.text), jump: jump, edit: edit) {
                            bullet(decision.text)
                        }
                    }
                }
            }
            if !notes.todos.isEmpty {
                section("Action items") {
                    ForEach(Array(notes.todos.enumerated()), id: \.offset) { _, todo in
                        NoteRow(kind: "todo", text: todo.text, evidence: todo.evidence, style: style,
                                thin: thin(todo.evidence), isNew: isNew("t", todo.text), jump: jump, edit: edit) {
                            todoLine(todo)
                        }
                    }
                }
            }
            ForEach(Array(notes.topics.enumerated()), id: \.offset) { _, topic in
                topicView(topic)
            }
            if !notes.terms.isEmpty {
                section("Names and terms") {
                    ForEach(Array(notes.terms.enumerated()), id: \.offset) { _, term in
                        (Text(term.name).fontWeight(.semibold) + Text(term.note.isEmpty ? "" : "  \(term.note)")
                            .foregroundColor(style.secondary))
                            .font(.system(size: style.size - 1))
                            .foregroundStyle(style.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func thin(_ evidence: [Int]) -> Bool { MeetingNotes.thin(evidence, words: words) }

    private func isNew(_ kind: String, _ text: String) -> Bool {
        fresh.contains(MeetingNotes.itemKey(kind, text))
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: style.size - 0.5, weight: .semibold)).foregroundStyle(style.secondary)
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Circle().fill(style.faint).frame(width: 4.5, height: 4.5).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 3.5 }
            Text(text).font(.system(size: style.size)).foregroundStyle(style.text)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func todoLine(_ todo: MeetingNotes.Todo) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Button {
                edit?("todo", todo.text, todo.evidence, todo.text, !todo.done)
            } label: {
                Image(systemName: todo.done ? "checkmark.square.fill" : "square")
                    .font(.system(size: style.size)).foregroundStyle(todo.done ? style.accent : style.secondary)
            }
            .buttonStyle(.plain)
            .disabled(edit == nil)
            .accessibilityLabel(todo.done ? "Done" : "Not done")
            .help(edit == nil ? "" : (todo.done ? "Mark as not done" : "Mark as done"))
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let who = todo.owner {
                        Text(owner(who)).font(.system(size: style.size - 2, weight: .semibold)).foregroundStyle(style.text)
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .background(Capsule().fill(style.chip))
                            .fixedSize()
                            .accessibilityLabel("Owner: \(owner(who))")
                    }
                    Text(todo.text).font(.system(size: style.size)).foregroundStyle(style.text)
                        .strikethrough(todo.done, color: style.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let due = todo.due {
                    Text("by \(due)").font(.system(size: style.size - 2)).foregroundStyle(style.secondary)
                }
            }
        }
    }

    private func topicView(_ topic: MeetingNotes.Topic) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                NoteRow(kind: "topic", text: topic.title, evidence: topic.evidence, style: style, thin: false,
                        isNew: isNew("s", topic.title), jump: jump, edit: edit) {
                    Text(topic.title).font(.system(size: style.size + 0.5, weight: .semibold)).foregroundStyle(style.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Button { jump(topic.evidence) } label: {
                    Text(Self.clock(topic.start)).font(.system(size: style.size - 2).monospacedDigit())
                        .foregroundStyle(style.secondary)
                }
                .buttonStyle(.plain)
                .help("Where this topic began")
                .accessibilityLabel("Began at \(Self.clock(topic.start))")
            }
            if !topic.summary.isEmpty {
                Text(topic.summary).font(.system(size: style.size - 0.5)).foregroundStyle(style.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(topic.points.enumerated()), id: \.offset) { _, point in
                NoteRow(kind: "point", text: point.text, evidence: point.evidence, style: style, thin: thin(point.evidence),
                        isNew: isNew("p", point.text), jump: jump, edit: edit) {
                    bullet(point.text)
                }
            }
            if let bone = topic.fishbone {
                VStack(alignment: .leading, spacing: 4) {
                    Text(bone.question)
                        .font(.system(size: style.size - 0.5, weight: .medium)).foregroundStyle(style.text)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(Array(bone.branches.enumerated()), id: \.offset) { _, branch in
                        Button { jump(branch.evidence) } label: {
                            (Text(branch.label).fontWeight(.semibold) + Text(branch.detail.isEmpty ? "" : ": \(branch.detail)"))
                                .font(.system(size: style.size - 1)).foregroundStyle(style.text)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, 12)
                    }
                }
                .padding(.leading, 2)
            }
        }
    }

    static func clock(_ seconds: Double) -> String {
        let total = Int(max(0, seconds))
        return total >= 3_600 ? String(format: "%d:%02d:%02d", total / 3_600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// One item of the notes: click it to see where it was said; with editing, a pencil to change it (Return keeps it,
/// an empty text deletes it) and a bin to delete it.
private struct NoteRow<Label: View>: View {
    let kind: String
    let text: String
    let evidence: [Int]
    let style: MeetingNotesView.Style
    let thin: Bool
    let isNew: Bool
    let jump: (([Int]) -> Void)?
    let edit: ((_ kind: String, _ original: String, _ evidence: [Int], _ text: String, _ done: Bool?) -> Void)?
    @ViewBuilder let label: () -> Label

    @State private var editing = false
    @State private var draft = ""
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        if editing {
            HStack(spacing: 6) {
                TextField("", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: style.size))
                    .focused($focused)
                    .onSubmit(commit)
                    .onExitCommand { editing = false }
                Button("Done", action: commit).controlSize(.small)
            }
            .onAppear { focused = true }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                label()
                    .contentShape(Rectangle())
                    .onTapGesture { if let jump, !evidence.isEmpty { jump(evidence) } }
                if isNew {
                    Text("New").font(.system(size: style.size - 3, weight: .semibold)).foregroundStyle(style.accent)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .overlay(Capsule().stroke(style.accent.opacity(0.6), lineWidth: 1))
                        .fixedSize()
                }
                if thin {
                    Text("little evidence").font(.system(size: style.size - 3)).foregroundStyle(style.secondary)
                        .fixedSize()
                        .help("Only one short line says this: check it in the transcript")
                }
                Spacer(minLength: 0)
                if edit != nil, hovering {
                    Button {
                        draft = text
                        editing = true
                    } label: {
                        Image(systemName: "pencil").font(.system(size: style.size - 2)).foregroundStyle(style.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Change it: your version is kept")
                    .accessibilityLabel("Edit")
                    if kind != "summary", kind != "topic" {
                        Button { edit?(kind, text, evidence, "", nil) } label: {
                            Image(systemName: "trash").font(.system(size: style.size - 2)).foregroundStyle(style.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Delete it from the notes")
                        .accessibilityLabel("Delete")
                    }
                }
            }
            .onHover { hovering = $0 }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(jump != nil && !evidence.isEmpty ? .isButton : [])
            .accessibilityHint(jump != nil && !evidence.isEmpty ? "Shows where this was said" : "")
            .accessibilityAction(named: "Edit") {
                guard edit != nil else { return }
                draft = text
                editing = true
            }
            .help(jump != nil && !evidence.isEmpty ? "Click to see where this was said" : "")
        }
    }

    private func commit() {
        editing = false
        let changed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        // A topic or the summary can't be emptied away; an item can.
        if changed == text || (changed.isEmpty && (kind == "summary" || kind == "topic")) { return }
        edit?(kind, text, evidence, changed, nil)
    }
}
