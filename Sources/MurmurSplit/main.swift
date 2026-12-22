import AgentKit
import Foundation

// `murmur-split "<request>"`: a big request split into jobs (TaskSplitter) and run for real on Murmur Cloud, with the
// run's log as it happens: the plan, the reading jobs running at the same time, each job's result and time, the
// answer, and how much time running at once saved. Screen jobs are shown but not run (they run only in Murmur).
// Options: --planner MODEL (default glm5.3), --worker MODEL (default glm5.3-flash), --plan-only.
// Murmur Cloud's sign-in is read from the Keychain: macOS may ask once to let murmur-split use it.

var args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let value = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return value
}
func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
}
let plannerModel = option("--planner") ?? "glm5.3"
let workerModel = option("--worker") ?? "glm5.3-flash"
let planOnly = flag("--plan-only")
let request = args.joined(separator: " ").trimmingCharacters(in: .whitespaces)
guard !request.isEmpty else {
    print("usage: murmur-split [--planner MODEL] [--worker MODEL] [--plan-only] \"<request>\"")
    exit(64)
}
guard MurmurCloud.isSignedIn else {
    FileHandle.standardError.write(Data("murmur-split: sign in to Murmur Cloud in Murmur first (the test uses its sign-in).\n".utf8))
    exit(2)
}

setvbuf(stdout, nil, _IOLBF, 0)
let hooks = TaskSplitter.Hooks(planner: OpenAIRouter(.cloud(model: plannerModel)),
                               worker: OpenAIRouter(.cloud(model: workerModel)),
                               log: { print($0) })
let splitter = TaskSplitter(hooks)
print("request: \(request)")
print("planner: \(plannerModel) · reading jobs: \(workerModel) (Murmur Cloud)\n")

Task {
    guard let plan = await splitter.plan(request) else {
        print("\nNot split: Murmur runs this as one task, as before.")
        exit(0)
    }
    if planOnly { exit(0) }
    let report = await splitter.run(plan)
    print("\n=== Answer ===\n\(report.answer)\n")
    print("=== Jobs ===")
    for (job, result, seconds) in report.jobs.sorted(by: { $0.job.id < $1.job.id }) {
        print(String(format: "%d. [%@] %5.1f s  %@", job.id, job.kind.rawValue, seconds, String(job.request.prefix(90))))
        print("   → " + result.replacingOccurrences(of: "\n", with: " ").prefix(200))
    }
    print(String(format: "\nTotal %.1f s. One after another it would have been %.1f s: running at once saved %.1f s.",
                 report.seconds, report.seconds + report.saved, report.saved))
    exit(0)
}
dispatchMain()
