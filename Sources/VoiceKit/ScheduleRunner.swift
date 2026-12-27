import AgentKit
import AppKit
@preconcurrency import UserNotifications

/// Runs Murmur's scheduled tasks when they're due, like an event loop: one wake-up armed for the soonest job; when it
/// fires, the due jobs run in order, one at a time, each after whatever command is running then; the wake-up is
/// armed again for the next. Waking the Mac, or the list changing, re-arms it. Jobs live in TaskSchedule's file, so
/// they survive Murmur restarting.
@MainActor
final class ScheduleRunner {
    static let shared = ScheduleRunner()

    private var timer: Timer?
    private var running = false
    private var run: ((ScheduledJob) async -> Void)?
    private var busy: () -> Bool = { false }
    private var log: (String) -> Void = { _ in }
    private var wakeObserver: NSObjectProtocol?

    /// Starts it: `run` carries out a due job; `busy` is true while a command runs (a job waits for it).
    func start(run: @escaping (ScheduledJob) async -> Void, busy: @escaping () -> Bool, log: @escaping (String) -> Void) {
        self.run = run
        self.busy = busy
        self.log = log
        TaskSchedule.shared.onChange = { [weak self] in
            DispatchQueue.main.async { self?.arm() }
        }
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.arm() } }
        }
        let count = TaskSchedule.shared.jobs.count
        if count > 0 { log("schedule: \(count) scheduled task\(count == 1 ? "" : "s"), next \(TaskSchedule.shared.nextRun.map { ScheduleTime.describe($0) } ?? "-")") }
        arm()
    }

    /// The wake-up, for the soonest job (now, if one is already due).
    func arm() {
        timer?.invalidate()
        timer = nil
        guard let next = TaskSchedule.shared.nextRun else { return }
        let delay = max(0.2, next.timeIntervalSinceNow)
        let t = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.fire() }
        }
        t.tolerance = min(1, delay * 0.05)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func fire() {
        guard !running else { return }
        running = true
        Task { @MainActor in
            let (due, missed) = TaskSchedule.shared.takeDue()
            for job in missed {
                log("schedule: [\(job.id)] missed (the Mac was off or asleep when it was due): \(job.request.prefix(100))")
                Self.notify("Missed: \(job.request)", body: "It was due \(ScheduleTime.describe(job.runAt)) while the Mac was off or asleep.")
            }
            for job in due {
                // After whatever is running now, as the next task in the queue (ten minutes at most). A task that
                // runs in the background needs neither the screen nor the wait.
                var waited = 0
                while !job.inBackground, busy(), waited < 600 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    waited += 1
                }
                log("schedule: [\(job.id)] due; running: \(job.request.prefix(120))")
                await run?(job)
            }
            running = false
            arm()
        }
    }

    /// A notification, for a reminder or a missed job (shown when Murmur is allowed to send them).
    static func notify(_ title: String, body: String = "") {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = String(title.prefix(120))
            content.body = String(body.prefix(240))
            content.sound = .default
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}
