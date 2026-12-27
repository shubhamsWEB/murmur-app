import Foundation

/// Murmur's scheduled tasks: what to do later ("in 2 minutes, …", "at 6 pm, …", "every weekday at 9, …"), kept on
/// this Mac and run when they're due, like an event loop's timers: one wake-up armed for the soonest, the due ones
/// run in order, one at a time, after whatever is running now. The agent never waits on screen for them (22 Dec: "in
/// two minutes, do …" kept the task open on screen instead of scheduling it).
public struct ScheduledJob: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// A request Murmur carries out when it's due, as if you'd said it then.
        case task
        /// Only a reminder: its words shown (and a notification) when it's due.
        case remind
    }

    public enum Repeat: String, Codable, Sendable, CaseIterable {
        case none, hourly, daily, weekdays, weekly
    }

    public let id: String
    public var request: String
    public var kind: Kind
    public var runAt: Date
    public var repeats: Repeat
    public let created: Date
    public var lastRun: Date?
    /// Where a task runs: "background" (in Murmur's own browser, nothing on your screen, a report when it's done);
    /// nil or "screen": on your screen, as if you'd said it then. Kept as text, so a file a newer Murmur wrote
    /// still loads in this one.
    public var runsIn: String?
    /// Kinds of thing ("money", "sending"…) you said this task may do in the background without asking each time.
    public var allowed: [String]?

    public init(id: String = String(UUID().uuidString.prefix(6)).lowercased(), request: String, kind: Kind, runAt: Date,
                repeats: Repeat = .none, created: Date = Date(), runsIn: String? = nil) {
        self.id = id
        self.request = request
        self.kind = kind
        self.runAt = runAt
        self.repeats = repeats
        self.created = created
        self.runsIn = runsIn
    }

    /// A task that runs in Murmur's browser, off the screen.
    public var inBackground: Bool { kind == .task && runsIn == "background" }
}

/// When a job runs: from the agent's words ("in_minutes", "at", "repeat") to a date, and the next one of a repeat.
public enum ScheduleTime {
    /// The time a job first runs. `inMinutes` wins when both are given. `at`: "18:30", "6:30 pm", "2026-12-23 09:00"
    /// or "2026-12-23T09:00"; a time of day alone is the next one to come (today, else tomorrow; for weekdays, the
    /// next weekday). Nil when neither says when.
    public static func first(inMinutes: Double?, at: String?, repeats: ScheduledJob.Repeat, now: Date = Date(),
                             calendar: Calendar = .current) -> Date? {
        if let minutes = inMinutes, minutes > 0 { return now.addingTimeInterval(minutes * 60) }
        guard let at = at?.trimmingCharacters(in: .whitespacesAndNewlines), !at.isEmpty else {
            return repeats == .hourly ? now.addingTimeInterval(3600) : nil
        }
        if let date = fullDate(at, calendar: calendar) { return date }
        guard let (hour, minute) = timeOfDay(at) else { return nil }
        var day = calendar.startOfDay(for: now)
        for _ in 0..<8 {
            if let candidate = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day), candidate > now,
               repeats != .weekdays || !calendar.isDateInWeekend(candidate) {
                return candidate
            }
            day = calendar.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400)
        }
        return nil
    }

    /// The run after `last` for a repeating job; nil for one that doesn't repeat.
    public static func next(after last: Date, repeats: ScheduledJob.Repeat, now: Date = Date(),
                            calendar: Calendar = .current) -> Date? {
        var date = last
        func step() -> Date? {
            switch repeats {
            case .none: return nil
            case .hourly: return calendar.date(byAdding: .hour, value: 1, to: date)
            case .daily: return calendar.date(byAdding: .day, value: 1, to: date)
            case .weekly: return calendar.date(byAdding: .day, value: 7, to: date)
            case .weekdays:
                var d = calendar.date(byAdding: .day, value: 1, to: date) ?? date
                while calendar.isDateInWeekend(d) { d = calendar.date(byAdding: .day, value: 1, to: d) ?? d }
                return d
            }
        }
        // Past ones that were missed (the Mac was off) are skipped: the next one still to come.
        for _ in 0..<10_000 {
            guard let n = step() else { return nil }
            date = n
            if n > now { return n }
        }
        return nil
    }

    /// The request is for later ("in 2 minutes open …", "every morning at 9 …", "remind me …"): Murmur's instant
    /// shortcuts must not do it now ("open YouTube" in "in 2 minutes open YouTube" opened it at once).
    public static func mentionsLater(_ text: String) -> Bool {
        let t = text.lowercased()
        return t.range(of: #"\b(in|after) (a |an |\d+ |one |two |three |five |ten |fifteen |twenty |thirty )?(sec|secs|second|seconds|min|mins|minute|minutes|hour|hours|hr|hrs)\b|\b(at|by) \d{1,2}([:.]\d{2})? ?(am|pm|o'?clock)?\b|\bevery (day|morning|evening|night|weekday|week|hour|monday|tuesday|wednesday|thursday|friday|saturday|sunday)\b|\b(tomorrow|tonight|later today|remind me|schedule)\b|\b(\d+|do|teen|paanch|das) (minute|minat|ghante) (baad|mein)\b"#,
                       options: .regularExpression) != nil
    }

    /// "18:30", "6:30 pm", "6pm", "06.30" → (18, 30).
    static func timeOfDay(_ text: String) -> (Int, Int)? {
        let t = text.lowercased().replacingOccurrences(of: " ", with: "").replacingOccurrences(of: ".", with: ":")
        let pm = t.hasSuffix("pm"), am = t.hasSuffix("am")
        let core = (pm || am) ? String(t.dropLast(2)) : t
        let parts = core.split(separator: ":").map(String.init)
        guard let h = parts.first.flatMap({ Int($0) }), parts.count <= 2 else { return nil }
        let m = parts.count == 2 ? Int(parts[1]) : 0
        guard let minute = m, (0..<60).contains(minute) else { return nil }
        var hour = h
        if pm, hour < 12 { hour += 12 }
        if am, hour == 12 { hour = 0 }
        guard (0..<24).contains(hour) else { return nil }
        return (hour, minute)
    }

    /// "2026-12-23 09:00", "2026-12-23T09:00", "2026-12-23T09:00:00" in this Mac's time zone.
    static func fullDate(_ text: String, calendar: Calendar) -> Date? {
        let t = text.replacingOccurrences(of: "T", with: " ")
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            let f = DateFormatter()
            f.calendar = calendar
            f.timeZone = calendar.timeZone
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = format
            if let d = f.date(from: t) { return d }
        }
        return nil
    }

    /// "today at 6:30 PM", "tomorrow at 9:00 AM", "Thu 24 Dec at 9:00 AM", "in 2 minutes (1:22 PM)".
    public static func describe(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = DateFormatter()
        time.calendar = calendar
        time.timeZone = calendar.timeZone
        time.dateFormat = "h:mm a"
        let clock = time.string(from: date)
        let seconds = date.timeIntervalSince(now)
        if seconds > 0, seconds < 3600 {
            let minutes = max(1, Int((seconds / 60).rounded()))
            return "in \(minutes) minute\(minutes == 1 ? "" : "s") (\(clock))"
        }
        if calendar.isDate(date, inSameDayAs: now) { return "today at \(clock)" }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: tomorrow) {
            return "tomorrow at \(clock)"
        }
        let day = DateFormatter()
        day.calendar = calendar
        day.timeZone = calendar.timeZone
        day.dateFormat = "EEE d MMM"
        return "\(day.string(from: date)) at \(clock)"
    }
}

/// The jobs, kept in a file so they survive Murmur restarting and the Mac sleeping. One at a time is changed (main
/// thread); `onChange` re-arms the runner's wake-up.
public final class TaskSchedule: @unchecked Sendable {
    public static let shared = TaskSchedule()

    /// Where they're kept; tests point it elsewhere.
    public var file: URL
    public private(set) var jobs: [ScheduledJob] = []
    /// The list changed (a job added, cancelled, run): the runner arms its wake-up again.
    public var onChange: (() -> Void)?
    /// A one-off job more than this late (the Mac was off or asleep) is dropped instead of run long after.
    public static let staleAfter: TimeInterval = 6 * 3600
    public static let most = 50

    public init(file: URL? = nil) {
        self.file = file ?? {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            return base.appendingPathComponent("Murmur/scheduled-tasks.json")
        }()
        load()
    }

    public func load() {
        guard let data = try? Data(contentsOf: file) else { jobs = []; return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        jobs = ((try? decoder.decode([ScheduledJob].self, from: data)) ?? []).sorted { $0.runAt < $1.runAt }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? encoder.encode(jobs) { try? data.write(to: file, options: .atomic) }
        onChange?()
    }

    /// Adds a job. Nil when there are already `most` of them.
    @discardableResult
    public func add(_ job: ScheduledJob) -> ScheduledJob? {
        guard jobs.count < Self.most else { return nil }
        jobs.append(job)
        jobs.sort { $0.runAt < $1.runAt }
        save()
        return job
    }

    /// Changes one job (where it runs, what it may do without asking). Nil when it's gone (a one-off that has run).
    @discardableResult
    public func update(_ id: String, _ change: (inout ScheduledJob) -> Void) -> ScheduledJob? {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return nil }
        change(&jobs[index])
        let changed = jobs[index]
        jobs.sort { $0.runAt < $1.runAt }
        save()
        return changed
    }

    /// Cancels by id, or every job whose request has all of `which`'s words ("all": every job). The ones cancelled.
    @discardableResult
    public func cancel(_ which: String) -> [ScheduledJob] {
        let w = which.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !w.isEmpty else { return [] }
        let gone: [ScheduledJob]
        if ["all", "everything", "every one", "all of them"].contains(w) {
            gone = jobs
        } else if let byID = jobs.first(where: { $0.id == w }) {
            gone = [byID]
        } else {
            let words = Self.words(w)
            gone = jobs.filter { job in
                let have = Set(Self.words(job.request.lowercased()))
                return !words.isEmpty && words.allSatisfy(have.contains)
            }
        }
        guard !gone.isEmpty else { return [] }
        let ids = Set(gone.map(\.id))
        jobs.removeAll { ids.contains($0.id) }
        save()
        return gone
    }

    /// The soonest run, for the wake-up.
    public var nextRun: Date? { jobs.map(\.runAt).min() }

    /// The jobs due at `now`, soonest first, each taken off or moved to its next run (a repeat). One-offs that are
    /// far too late are dropped and come back in `missed`.
    public func takeDue(now: Date = Date(), calendar: Calendar = .current) -> (due: [ScheduledJob], missed: [ScheduledJob]) {
        let ready = jobs.filter { $0.runAt <= now }.sorted { $0.runAt < $1.runAt }
        guard !ready.isEmpty else { return ([], []) }
        var due: [ScheduledJob] = []
        var missed: [ScheduledJob] = []
        for job in ready {
            guard let i = jobs.firstIndex(where: { $0.id == job.id }) else { continue }
            let late = now.timeIntervalSince(job.runAt)
            if job.repeats == .none, late > Self.staleAfter {
                missed.append(job)
            } else {
                due.append(job)
            }
            if let next = ScheduleTime.next(after: job.runAt, repeats: job.repeats, now: now, calendar: calendar) {
                jobs[i].runAt = next
                jobs[i].lastRun = now
            } else {
                jobs.remove(at: i)
            }
        }
        jobs.sort { $0.runAt < $1.runAt }
        save()
        return (due, missed)
    }

    /// One line a job, for the agent and the user.
    public func summary(now: Date = Date(), calendar: Calendar = .current) -> String {
        guard !jobs.isEmpty else { return "Nothing is scheduled." }
        return jobs.map { job in
            let repeatText = job.repeats == .none ? "" : ", repeats \(job.repeats.rawValue)"
            let what = job.kind == .remind ? "remind: \(job.request)" : job.request
            let whereText = job.inBackground ? ", in the background" : ""
            return "[\(job.id)] \(ScheduleTime.describe(job.runAt, now: now, calendar: calendar))\(repeatText)\(whereText): \(what)"
        }.joined(separator: "\n")
    }

    static func words(_ s: String) -> [String] {
        s.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count > 2 }
    }
}
