import Testing
@testable import StarlingCore

@Suite struct CompanionNoticeTests {
    @Test func shortLinesFitTheOverlayAndNeverCutAWord() {
        let long = "Task failed: ProviderError: HTTP 429 from generativelanguage.googleapis.com: RESOURCE_EXHAUSTED"
        let fit = CompanionNotice.fit(long)
        #expect(fit.count <= 40)
        #expect(fit == "Task failed: ProviderError: HTTP 429…")
        #expect(CompanionNotice.fit("Blocked for safety") == "Blocked for safety")  // short text is kept
        #expect(CompanionNotice.fit("two\nlines   and  spaces") == "two lines and spaces")
        #expect(CompanionNotice.fit(String(repeating: "x", count: 60)).count == 40)  // one long word
        #expect(CompanionNotice.fit("Stopped because the window closed, and then something else") == "Stopped because the window closed, and…")
        #expect(CompanionNotice.fit("Stopped because the window had closed, then more") == "Stopped because the window had closed…")  // no dangling comma
    }

    @Test func everyErrorSaysWhatHappenedInFortyCharacters() {
        let long = String(repeating: "detail ", count: 30)
        for code in ["timeout", "stuck", "max_turns", "unverified", "instant", "insert", "audio", "audio_busy",
                     "audio_empty", "capture_start", "task", "error", "something_new"] {
            let n = CompanionNotice.error(code: code, message: long)
            #expect(n.short.count <= CompanionNotice.limit, "\(code): \(n.short)")
            #expect(!n.short.isEmpty && n.full == long.trimmingCharacters(in: .whitespaces))
        }
    }

    @Test func aLongModelErrorGetsAPlainLineAndTheCardKeepsTheReason() {
        let quota = "Task failed: ProviderError: HTTP 429 from api.example.com: rate limit reached for requests"
        #expect(CompanionNotice.error(code: "task", message: quota).short == "The model is busy or out of quota")
        let key = "Task failed: ProviderError: HTTP 401 from api.example.com: invalid api key provided [redacted]"
        let n = CompanionNotice.error(code: "task", message: key)
        #expect(n.short == "The model refused the key" && n.full == key)
        let slow = "Task failed: ProviderError: the Codex turn took longer than 120 s, so it was stopped by Starling"
        #expect(CompanionNotice.error(code: "task", message: slow).short == "The model took too long")
    }

    @Test func aShortErrorIsShownAsItIs() {
        let n = CompanionNotice.error(code: "audio_empty", message: "No audio: hold the talk keys")
        #expect(n.short == "No audio: hold the talk keys" && n.full == n.short)
    }

    @Test func theConnectionNoticesFitAndExplain() {
        let r = CompanionNotice.reconnecting(reason: "The network connection was lost.", attempt: 2, of: 5)
        #expect(r.short == "Lost the brain. Reconnecting" && r.short.count <= 40)
        #expect(r.full.contains("The network connection was lost.") && r.full.contains("try 2 of 5"))
        let g = CompanionNotice.gaveUp(reason: "Could not connect to the server.", tries: 5)
        #expect(g.short == "Can't reach the brain" && g.full.contains("after 5 tries") && g.full.contains("Settings > Brain"))
        #expect(CompanionNotice.reconnected.short == "Back online")
    }

    @Test func retriesBackOffThenStop() {
        let p = ReconnectPolicy()
        #expect((1...5).compactMap { p.delay(before: $0) } == [0.5, 1, 2, 4, 8])
        #expect(p.delay(before: 6) == nil && p.delay(before: 0) == nil && p.tries == 5)
    }
}
