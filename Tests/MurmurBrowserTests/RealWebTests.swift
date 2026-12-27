import XCTest
@testable import MurmurBrowser

/// A look at the page tools on the real web: it prints what a few live sites give this browser, and asserts
/// nothing, since what sites serve changes. Only when asked for (MURMUR_TEST_REAL_WEB=1).
final class RealWebTests: XCTestCase {
    func testReadsARealPageAndSearches() async throws {
        guard ProcessInfo.processInfo.environment["MURMUR_TEST_REAL_WEB"] == "1" else { throw XCTSkip("set MURMUR_TEST_REAL_WEB=1") }
        guard let chromium = BrowserPipeTests.chromium else { throw XCTSkip("no Chromium here") }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-real-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        var flags: [String] = []
        #if os(Linux)
        flags = ["--no-sandbox", "--disable-gpu"]
        #endif
        let browser = try await BackgroundBrowser.start(BrowserLaunch(executable: chromium, profile: home, extra: flags))
        let web = WebTools(space: browser.workspace("real"))
        func show(_ label: String, _ text: String) {
            print("=== \(label) (\(text.count) chars)\n\(text.prefix(1400))\n")
        }
        var began = Date()
        let page = await web.open("https://en.wikipedia.org/wiki/Raipur")
        print("opened in \(String(format: "%.1f", Date().timeIntervalSince(began))) s")
        show("open", page)
        show("find", await web.findOnPage("population"))
        began = Date()
        let clicked = await web.click("Chhattisgarh")
        print("clicked in \(String(format: "%.1f", Date().timeIntervalSince(began))) s")
        show("click", clicked)
        show("back", await web.back())
        for engine in ["https://duckduckgo.com/html/?q=", "https://www.bing.com/search?q=", "https://www.google.com/search?q=",
                       "https://search.brave.com/search?q="] {
            began = Date()
            let results = await web.open(engine + "raipur%20airport%20code")
            print("searched \(engine) in \(String(format: "%.1f", Date().timeIntervalSince(began))) s")
            show(engine, results)
        }
        await browser.close()
    }

    /// The worker on the real web with someone playing its model by hand: each request is written to
    /// MURMUR_TEST_BRIDGE/request-N.json and the answer read from reply-N.json ({"text": "", "calls": [{"name": "open",
    /// "arguments": {"url": "…"}}]}). For trying the prompt and the tools with a real mind before a real model.
    func testTheWorkerWithItsModelPlayedByHand() async throws {
        guard let folder = ProcessInfo.processInfo.environment["MURMUR_TEST_BRIDGE"],
              let request = ProcessInfo.processInfo.environment["MURMUR_TEST_REQUEST"] else { throw XCTSkip("set MURMUR_TEST_BRIDGE and MURMUR_TEST_REQUEST") }
        guard let chromium = BrowserPipeTests.chromium else { throw XCTSkip("no Chromium here") }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-bridge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        var flags: [String] = []
        #if os(Linux)
        flags = ["--no-sandbox", "--disable-gpu"]
        #endif
        let browser = try await BackgroundBrowser.start(BrowserLaunch(executable: chromium, profile: home.appendingPathComponent("profile"), extra: flags))
        let task = BackgroundTask(id: "bridge", request: request, folder: home.appendingPathComponent("files"),
                                  context: "It's Sunday 27 December 2026, 02:20 (24-hour), time zone Asia/Kolkata.\nThe user is in India.")
        let agent = BackgroundAgent(model: BridgeModel(folder: URL(fileURLWithPath: folder)), web: WebTools(space: browser.workspace("bridge")),
                                    task: task, log: { print($0) })
        let result = await agent.run()
        let summary = "state: \(result.state)\nsteps: \(result.steps)\nsites: \(result.sites)\ntitle: \(result.title)\n\n\(result.report)"
        try? summary.write(toFile: folder + "/result.txt", atomically: true, encoding: .utf8)
        print(summary)
        await browser.close()
    }
}

final class BridgeModel: BackgroundModel, @unchecked Sendable {
    let folder: URL
    private var count = 0
    init(folder: URL) { self.folder = folder }

    func reply(system: String, turns: [AgentTurn], tools: [AgentTool]) async throws -> AgentReply {
        count += 1
        let n = count
        let said: [[String: Any]] = turns.map { turn in
            switch turn {
            case .user(let text): return ["user": text]
            case .assistant(let text, let calls): return ["assistant": text, "calls": calls.map { ["name": $0.name, "arguments": $0.arguments] }]
            case .toolResult(_, let name, let content): return ["tool": name, "result": content]
            }
        }
        // The whole conversation the first time, then only what's new: the last tool results.
        let fresh = n == 1 ? said : Array(said.suffix(from: max(0, said.lastIndex { $0["assistant"] != nil }.map { $0 + 1 } ?? 0)))
        let body: [String: Any] = n == 1
            ? ["system": system, "turns": fresh, "tools": tools.map { ["name": $0.name, "description": $0.description, "parameters": $0.parameters] }]
            : ["turns": fresh, "tools_offered": tools.count, "system_chars": system.count]
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted, .withoutEscapingSlashes])
        try data.write(to: folder.appendingPathComponent("request-\(n).json"))
        let answer = folder.appendingPathComponent("reply-\(n).json")
        let deadline = Date().addingTimeInterval(15 * 60)
        while Date() < deadline {
            if let data = try? Data(contentsOf: answer), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let calls = (object["calls"] as? [[String: Any]] ?? []).enumerated().map { index, call in
                    AgentCall(id: "c\(n)-\(index)", name: call["name"] as? String ?? "",
                              arguments: (call["arguments"] as? [String: Any] ?? [:]).mapValues { "\($0)" })
                }
                return AgentReply(text: object["text"] as? String ?? "", calls: calls)
            }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        throw BrowserFailure.timeout("the person playing the model")
    }
}
