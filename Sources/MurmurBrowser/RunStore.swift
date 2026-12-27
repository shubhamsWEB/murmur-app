// The background tasks Murmur has run and is running, kept between launches: what was asked, how it went, the
// report. The Scheduled page shows them; a notification opens one.

import Foundation

public struct BackgroundRun: Codable, Identifiable, Equatable, Sendable {
    public enum State: Codable, Equatable, Sendable {
        /// Waiting its turn (or for the browser's window to close).
        case queued
        case running
        /// Stopped mid-way for a yes or an answer; it goes on when it gets one.
        case asking(Need)
        case done
        /// Finished what it could; something is left that only the user can do.
        case needsYou(Need)
        case failed(String)
        case stopped
    }

    public let id: String
    public var request: String
    /// The scheduled task it ran for, if any.
    public var jobID: String?
    public var created: Date
    public var started: Date?
    public var finished: Date?
    public var state: State
    /// What it's doing now, in a few words.
    public var progress: String
    public var title: String
    public var report: String
    public var files: [String]
    public var sites: [String]
    public var steps: Int
    /// The user has opened the report.
    public var seen: Bool

    public init(id: String = String(UUID().uuidString.prefix(8)).lowercased(), request: String, jobID: String? = nil, created: Date = Date()) {
        self.id = id
        self.request = request
        self.jobID = jobID
        self.created = created
        state = .queued
        progress = ""
        title = ""
        report = ""
        files = []
        sites = []
        steps = 0
        seen = false
    }

    public var isActive: Bool {
        switch state {
        case .queued, .running, .asking: return true
        default: return false
        }
    }

    /// It wants something of the user: an answer now, or something to do before it can run again.
    public var need: Need? {
        switch state {
        case .asking(let need), .needsYou(let need): return need
        default: return nil
        }
    }

    /// A few words for the row: its title once it has one, else the request.
    public var name: String {
        if !title.isEmpty { return title }
        let line = request.split(whereSeparator: \.isNewline).first.map(String.init) ?? request
        return line.count > 70 ? String(line.prefix(68)) + "…" : line
    }
}

public final class RunStore: @unchecked Sendable {
    public let file: URL
    private let lock = NSLock()
    private var all: [BackgroundRun] = []
    /// How many finished runs are kept.
    public var keep = 60

    public init(file: URL) {
        self.file = file
        load()
    }

    /// Newest first.
    public var runs: [BackgroundRun] {
        lock.lock()
        defer { lock.unlock() }
        return all
    }

    public func run(_ id: String) -> BackgroundRun? { runs.first { $0.id == id } }

    private struct Lossy: Decodable {
        let run: BackgroundRun?
        init(from decoder: Decoder) throws { run = try? BackgroundRun(from: decoder) }
    }

    private func load() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // One run this version can't read (a state from a newer one) doesn't lose the rest.
        guard let data = try? Data(contentsOf: file), let read = try? decoder.decode([Lossy].self, from: data) else { return }
        all = read.compactMap(\.run).map { run in
            // What was under way when Murmur last quit didn't finish.
            guard run.isActive else { return run }
            var ended = run
            ended.state = .failed("Murmur quit before this finished.")
            ended.finished = ended.finished ?? Date()
            if ended.report.isEmpty { ended.report = "Murmur quit before this finished. Run it again." }
            return ended
        }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(all) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
        // Requests and reports are the user's own: readable by them alone.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    public func add(_ run: BackgroundRun) {
        lock.lock()
        all.insert(run, at: 0)
        // The oldest finished ones make room; nothing under way is dropped.
        var finished = 0
        all = all.filter { run in
            guard !run.isActive else { return true }
            finished += 1
            return finished <= keep
        }
        save()
        lock.unlock()
    }

    /// Changes one run. `persist` false for a change not worth writing down (the line saying what it's doing now).
    @discardableResult
    public func update(_ id: String, persist: Bool = true, _ change: (inout BackgroundRun) -> Void) -> BackgroundRun? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = all.firstIndex(where: { $0.id == id }) else { return nil }
        change(&all[index])
        if persist { save() }
        return all[index]
    }

    /// Removes a run and returns it (the app deletes its files). Not one that's under way.
    @discardableResult
    public func remove(_ id: String) -> BackgroundRun? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = all.firstIndex(where: { $0.id == id }), !all[index].isActive else { return nil }
        let gone = all.remove(at: index)
        save()
        return gone
    }
}
