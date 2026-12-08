import AppKit
import Foundation

/// The meetings kept on this Mac, for the Meetings page: their records, the changes you make afterwards (a speaker
/// renamed, a title, a meeting deleted), keeping their exports in step (the Markdown in Documents › Murmur Meetings, the
/// copy in a folder you chose), and the longer jobs: importing a recording, transcribing a meeting again. Those run on a
/// MeetingMode of their own, so a live meeting is never held up by them.
@MainActor
public final class MeetingStore: ObservableObject {
    public static let shared = MeetingStore()

    /// What's being worked on, and how far along (0…1).
    public struct Job: Equatable, Sendable {
        public var title: String
        public var progress: Double
        /// The meeting it's about (nil for an import, until it's made).
        public var id: String?
    }

    @Published public private(set) var records: [MeetingRecord] = []
    /// Meetings from before records were kept (1.9.1 and older): their Markdown only.
    @Published public private(set) var legacy: [URL] = []
    @Published public private(set) var job: Job?
    /// The last job's problem, to show.
    @Published public var problem: String?
    /// The meeting the last job made or changed (the page opens it).
    @Published public private(set) var finished: String?

    /// Makes the MeetingMode that imports recordings and transcribes meetings again (the app sets it).
    public var makeWorker: (() -> MeetingMode?)?
    private var worker: MeetingMode?
    public var log: (String) -> Void = { _ in }

    static let vaultKey = "meeting.vaultFolder"

    /// A folder (an Obsidian vault, a synced folder) that gets a copy of every meeting, with frontmatter, kept in step
    /// as meetings change. nil: none.
    public static var vaultFolder: URL? {
        get { UserDefaults.standard.string(forKey: vaultKey).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) } }
        set { UserDefaults.standard.set(newValue?.path ?? "", forKey: vaultKey) }
    }

    private var root: URL? { MeetingRecord.folder }

    // MARK: Reading

    public func load() {
        records = root.map(MeetingRecord.all(under:)) ?? []
        // Older meetings: the Markdown files no record accounts for.
        let known = Set(records.map { $0.markdownFile ?? MeetingExport.markdownName($0) })
        if let folder = MeetingMode.folder,
           let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            legacy = files.filter { $0.pathExtension.lowercased() == "md" && !known.contains($0.lastPathComponent) }
        } else {
            legacy = []
        }
    }

    public func changed() { load() }

    public func record(_ id: String) -> MeetingRecord? {
        records.first { $0.id == id } ?? root.flatMap { MeetingRecord.read($0.appendingPathComponent(id)) }
    }

    // MARK: Changing a meeting afterwards

    /// Changes a meeting's record and writes it; `export`: its Markdown and folder copy follow.
    public func update(_ id: String, export: Bool = true, _ change: (inout MeetingRecord) -> Void) {
        guard let root, var record = MeetingRecord.read(root.appendingPathComponent(id)) else { return }
        change(&record)
        do {
            try record.write(under: root)
        } catch {
            problem = "Couldn't save the change: \(error.localizedDescription)"
            return
        }
        if export { exported(id) } else { load() }
    }

    /// A speaker named after the meeting (an empty name: back to "Speaker N").
    public func rename(_ id: String, voice: Int, to name: String) {
        update(id) { $0.rename(voice: voice, to: name) }
        log("meetings: a speaker renamed in \(id)")
    }

    /// The meeting's title (empty: the notes' own heading again).
    public func retitle(_ id: String, _ title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        update(id) { $0.customTitle = title.isEmpty ? nil : title }
    }

    /// You changed a note by hand (`MeetingNotes.edit`): kept over any later pass, and the exports follow.
    public func editNote(_ id: String, kind: String, original: String, evidence: [Int], to text: String, done: Bool? = nil) {
        update(id) { record in
            guard var notes = record.notes else { return }
            notes.edit(kind, original: original, evidence: evidence, to: text, done: done)
            record.notes = notes
            record.notesMarkdown = record.renderedNotes()
        }
        log("meetings: a note edited (\(kind)) in \(id)")
    }

    /// The meeting, its sound and its Markdown moved to the Bin (the copy in your folder is yours, and stays).
    public func delete(_ id: String) {
        guard let root, let record = MeetingRecord.read(root.appendingPathComponent(id)) else { return }
        let fm = FileManager.default
        do {
            try fm.trashItem(at: record.folder(under: root), resultingItemURL: nil)
            if let folder = MeetingMode.folder {
                let markdown = folder.appendingPathComponent(record.markdownFile ?? MeetingExport.markdownName(record))
                if fm.fileExists(atPath: markdown.path) { try? fm.trashItem(at: markdown, resultingItemURL: nil) }
            }
            log("meetings: \(id) moved to the Bin")
        } catch {
            problem = "Couldn't delete the meeting: \(error.localizedDescription)"
        }
        load()
    }

    /// Rewrites a meeting's exports after it changed: its Markdown in Documents › Murmur Meetings and the copy in your
    /// folder, unless you edited them since Murmur last wrote them (then they're yours, and left alone).
    public func exported(_ id: String) {
        guard let root, var record = MeetingRecord.read(root.appendingPathComponent(id)) else { load(); return }
        if let folder = MeetingMode.folder {
            let name = record.markdownFile ?? MeetingExport.markdownName(record)
            let url = folder.appendingPathComponent(name)
            // Records from 1.9.2 don't say when their Markdown was written: at the end of the meeting, with its notes.
            let written = record.markdownWritten ?? record.ended.addingTimeInterval(300)
            if let when = Self.write(MeetingExport.markdown(record), to: url, written: written) {
                record.markdownFile = name
                record.markdownWritten = when
            } else {
                log("meetings: \(name) was edited after Murmur wrote it: left as it is")
            }
        }
        writeVault(&record)
        try? record.write(under: root)
        load()
    }

    /// The meeting's copy in your folder, when you chose one.
    public func exportToVault(_ id: String) {
        guard Self.vaultFolder != nil, let root, var record = MeetingRecord.read(root.appendingPathComponent(id)) else { return }
        writeVault(&record)
        try? record.write(under: root)
    }

    private func writeVault(_ record: inout MeetingRecord) {
        guard let folder = Self.vaultFolder else { return }
        let fm = FileManager.default
        let url = folder.appendingPathComponent(MeetingExport.vaultName(record))
        // The title changed: the old copy goes, if it's still as Murmur wrote it.
        if let old = record.vaultFile, old != url.path {
            let oldURL = URL(fileURLWithPath: old)
            if Self.edited(oldURL, since: record.vaultWritten) {
                log("meetings: the copy in your folder was edited: left as it is")
                return
            }
            try? fm.removeItem(at: oldURL)
        }
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let written = record.vaultFile == url.path ? record.vaultWritten : nil
        if let when = Self.write(MeetingExport.vault(record), to: url, written: written) {
            record.vaultFile = url.path
            record.vaultWritten = when
        } else {
            log("meetings: the copy in your folder was edited: left as it is")
        }
    }

    /// Writes `text` unless the file there was changed after `written` (a file already there that Murmur didn't
    /// write, `written` nil, is left alone too). Returns the file's date once written, or nil when it was left.
    static func write(_ text: String, to url: URL, written: Date?) -> Date? {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path), written == nil || edited(url, since: written) { return nil }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            return nil
        }
        return (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? Date()
    }

    /// Whether a file was changed after `since` (a few seconds' grace for the file system's clock).
    static func edited(_ url: URL, since: Date?) -> Bool {
        guard let since, let modified = try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        else { return false }
        return modified > since.addingTimeInterval(3)
    }

    // MARK: Files to save

    public enum FileKind: String, CaseIterable, Sendable {
        case markdown, word, subtitles

        public var display: String {
            switch self {
            case .markdown: return "Markdown (.md)"
            case .word: return "Word (.docx)"
            case .subtitles: return "Subtitles (.srt)"
            }
        }

        public var fileExtension: String {
            switch self {
            case .markdown: return "md"
            case .word: return "docx"
            case .subtitles: return "srt"
            }
        }
    }

    /// A meeting as a file to save, and the name to suggest.
    public func file(_ record: MeetingRecord, _ kind: FileKind) -> (data: Data, name: String)? {
        let name = (MeetingExport.vaultName(record) as NSString).deletingPathExtension + "." + kind.fileExtension
        switch kind {
        case .markdown: return (Data(MeetingExport.markdown(record).utf8), name)
        case .subtitles: return (Data(MeetingExport.srt(record).utf8), name)
        case .word: return MeetingExport.word(record).map { ($0, name) }
        }
    }

    // MARK: Longer jobs

    /// A recording or video made into a meeting (`MeetingMode.importRecording`).
    public func importRecording(_ url: URL) {
        run(Job(title: "Importing \(url.lastPathComponent)", progress: 0, id: nil)) { worker, progress in
            try await worker.importRecording(url, progress: progress).id
        }
    }

    /// A meeting transcribed again from its sound (`MeetingMode.transcribeAgain`).
    public func transcribeAgain(_ id: String, with speech: MeetingMode.Speech) {
        run(Job(title: "Transcribing again with \(speech.display)", progress: 0, id: id)) { worker, progress in
            try await worker.transcribeAgain(id, with: speech, progress: progress).id
        }
    }

    /// A meeting's notes written again in another language (`MeetingMode.rewriteNotes`).
    public func rewriteNotes(_ id: String, language: String) {
        run(Job(title: "Writing the notes in \(MeetingLanguage.name(language))", progress: 0, id: id)) { worker, progress in
            try await worker.rewriteNotes(id, language: language, progress: progress).id
        }
    }

    /// A meeting's lines translated (`MeetingMode.translateRecord`).
    public func translate(_ id: String, into language: String) {
        run(Job(title: "Translating into \(MeetingLanguage.name(language))", progress: 0, id: id)) { worker, progress in
            try await worker.translateRecord(id, into: language, progress: progress).id
        }
    }

    private func run(_ job: Job, _ work: @escaping @MainActor (MeetingMode, @escaping @MainActor (Double) -> Void) async throws -> String) {
        guard self.job == nil else {
            problem = "Murmur is still on “\(self.job!.title)”. Try again when it's done."
            return
        }
        if worker == nil { worker = makeWorker?() }
        guard let worker else { return }
        self.job = job
        problem = nil
        Task { @MainActor in
            do {
                let id = try await work(worker) { [weak self] value in self?.job?.progress = min(1, max(0, value)) }
                self.job = nil
                self.load()
                self.finished = id
            } catch {
                self.job = nil
                self.problem = error.localizedDescription
                self.log("meetings: \(job.title) failed: \(error.localizedDescription)")
                self.load()
            }
        }
    }
}
