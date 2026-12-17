import Foundation
import Testing
@testable import StarlingCore

/// "Signed in on this Mac" with fake CLIs in a throwaway home folder. No real
/// codex, claude or agy is ever run: only executables under that folder are trusted.
@Suite struct AgentAccountsTests {
    let root: String
    let bin: String

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ffagents-\(UUID().uuidString)")
            .resolvingSymlinksInPath().path
        bin = root + "/.local/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    }

    /// A fake CLI. It is run once first (`--ff-warm`, which exits at once): the
    /// first run of a new file can take seconds while macOS checks it on a busy
    /// machine, which must not count against the deadlines under test.
    func fake(_ name: String, _ script: String) throws {
        let path = bin + "/" + name
        try ("#!/bin/sh\n[ \"$1\" = --ff-warm ] && exit 0\n" + script + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        _ = CLIProbe.run(path, ["--ff-warm"], environment: [:], directory: root, timeout: 30)
    }

    /// Only the fake folder: a real CLI in /opt/homebrew/bin is never found.
    var onlyFakes: @Sendable (String) -> Bool {
        let root = self.root
        return { $0.hasPrefix(root) && ChatGPTPlan.trustedExecutable($0) }
    }

    func detect(timeout: TimeInterval = 3, env extra: [String: String] = [:]) -> [AgentCLI: AgentAccount] {
        var env = ["HOME": root, "PATH": ""]
        env.merge(extra) { $1 }
        return AgentAccounts.detect(env: env, home: root, timeout: timeout, isTrusted: onlyFakes)
    }

    @Test func signedInSignedOutAndMissing() throws {
        try fake("codex", #"[ "$1 $2" = "login status" ] && echo "Logged in using ChatGPT" && exit 0; exit 9"#)
        try fake("claude", #"[ "$1 $2" = "auth status" ] || exit 9; echo '{"loggedIn": false, "authMethod": "none"}'"#)
        // agy missing: no file
        let found = detect()
        #expect(found[.codex] == .signedIn)
        #expect(found[.claude] == .signedOut)
        #expect(found[.antigravity] == .missing)
        #expect(AgentAccounts.signedIn(found) == [.codex])
    }

    @Test func everyStatusCommandAndItsAnswer() throws {
        try fake("codex", #"echo "Logged in using an API key - sk-***"; exit 0"#)
        try fake("claude", #"[ "$1 $2" = "auth status" ] || exit 9; echo '{"loggedIn": true, "subscriptionType": "max"}'"#)
        try fake("agy", #"[ "$1 $2" = "login --status" ] && exit 0; exit 1"#)
        let found = detect()
        #expect(found[.codex] == .apiKeyOnly)
        #expect(found[.claude] == .signedIn)
        #expect(found[.antigravity] == .signedIn)
        #expect(AgentAccounts.signedIn(found) == [.claude, .antigravity])
    }

    @Test func aHangingCLITimesOutAndDoesNotHoldUpTheOthers() throws {
        try fake("codex", "exec sleep 30")
        // A child that keeps the output pipe open after its parent is stopped.
        try fake("claude", "sleep 30 &\nwait")
        try fake("agy", "exit 0")
        let start = Date()
        let found = detect(timeout: 2)
        let took = Date().timeIntervalSince(start)
        #expect(found[.codex] == .timedOut)
        #expect(found[.claude] == .timedOut)
        #expect(found[.antigravity] == .signedIn)
        #expect(took < 5, "probes ran one after another or waited past the deadline: \(took) s")
    }

    /// True once no process has this id (a stopped child is reaped by launchd soon after).
    func gone(_ pidFile: String, within seconds: Double = 8) -> Bool {
        guard let text = try? String(contentsOfFile: pidFile, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if kill(pid, 0) != 0 && errno == ESRCH { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    @Test func aTimeoutStopsTheWholeProcessGroup() throws {
        let pidFile = root + "/child.pid"
        try fake("claude", "sleep 30 &\necho $! > \(pidFile)\nwait")
        var leader: pid_t = 0
        let r = CLIProbe.run(bin + "/claude", [], environment: ["PATH": "/usr/bin:/bin"], directory: root, timeout: 1,
                             onStart: { leader = $0 })
        #expect(r == nil)
        #expect(leader > 0 && getpgid(leader) == -1)  // the CLI itself is gone
        #expect(gone(pidFile), "the child the CLI left behind is still running")
    }

    @Test func aChildLeftBehindAfterANormalExitIsStoppedToo() throws {
        let pidFile = root + "/child.pid"
        try fake("codex", "sleep 30 &\necho $! > \(pidFile)\necho 'Logged in using ChatGPT'\nexit 0")
        let start = Date()
        let r = CLIProbe.run(bin + "/codex", ["login", "status"], environment: ["PATH": "/usr/bin:/bin"],
                             directory: root, timeout: 5)
        #expect(r?.exitCode == 0)
        #expect(r?.output.contains("Logged in using ChatGPT") == true)
        #expect(Date().timeIntervalSince(start) < 3)
        #expect(gone(pidFile))
    }

    @Test func exitCodesAndOutputComeBack() throws {
        try fake("agy", "echo out; echo err >&2; exit 7")
        let r = CLIProbe.run(bin + "/agy", [], environment: [:], directory: root, timeout: 5)
        #expect(r?.exitCode == 7)
        #expect(r?.output.contains("out") == true && r?.output.contains("err") == true)
        #expect(CLIProbe.run(root + "/missing", [], environment: [:], directory: root, timeout: 1) == nil)
    }

    @Test func theChildGetsNoKeysAndATrustedPath() throws {
        // Signed in only when no API key reached it and PATH has no relative folder.
        try fake("claude", #"[ -z "$ANTHROPIC_API_KEY$OPENAI_API_KEY" ] || exit 3; case ":$PATH:" in *:.:*) exit 4;; esac; echo '{"loggedIn":true}'"#)
        let found = detect(env: ["ANTHROPIC_API_KEY": "sk-test", "OPENAI_API_KEY": "sk-test", "PATH": ".:/usr/bin"])
        #expect(found[.claude] == .signedIn)
    }

    @Test func untrustedOrRelativeCandidatesAreNeverRun() throws {
        try fake("agy", "exit 0")
        try FileManager.default.setAttributes([.posixPermissions: 0o757], ofItemAtPath: bin)  // world-writable folder
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin) }
        #expect(detect()[.antigravity] == .missing)
        // Relative and current-folder PATH entries are never even asked about.
        var asked: [String] = []
        _ = AgentAccounts.find(.antigravity, path: ".:bin:\(root)", home: "/nonexistent", cwd: root,
                               isTrusted: { asked.append($0); return false })
        #expect(asked.allSatisfy { $0.hasPrefix("/") })
        #expect(!asked.contains(root + "/agy"))
        // The usual install folders come before PATH.
        #expect(AgentAccounts.find(.antigravity, path: "/somewhere", home: "/nonexistent",
                                   isTrusted: { _ in true }) == "/nonexistent/.local/bin/agy")
    }

    @Test func classifyKeepsOnlyACategory() {
        #expect(AgentCLI.codex.classify(exitCode: 0, output: "Logged in using ChatGPT") == .signedIn)
        #expect(AgentCLI.codex.classify(exitCode: 1, output: "Not logged in") == .signedOut)
        #expect(AgentCLI.claude.classify(exitCode: 0, output: "warning\n{\"loggedIn\": true}\n") == .signedIn)
        #expect(AgentCLI.claude.classify(exitCode: 0, output: "not json") == .unknown)
        #expect(AgentCLI.claude.classify(exitCode: 1, output: "{\"loggedIn\": true}") == .signedOut)
        #expect(AgentCLI.antigravity.classify(exitCode: 2, output: "") == .signedOut)
    }

    @Test func claudeLeadsToAnAPIKeyNotItsPlan() {
        // Anthropic does not let other apps route requests through a Claude plan.
        #expect(AgentCLI.claude.route == .manual("Anthropic"))
        #expect(AgentCLI.codex.route == .provider(ChatGPTPlan.providerName))
        #expect(AgentCLI.antigravity.route == .manual("Gemini"))
        for cli in AgentCLI.allCases {
            if case .provider(let p) = cli.route { #expect(BrainLaunch.providers.contains { $0.name == p }) }
            if case .manual(let p) = cli.route { #expect(BrainLaunch.provider(named: p).keyAccount != nil) }
        }
    }
}
