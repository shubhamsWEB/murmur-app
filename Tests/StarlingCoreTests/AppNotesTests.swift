import Foundation
import Testing
@testable import StarlingCore

/// Settings > Privacy's per-app notes (#143): the names offered come from the
/// running apps as macOS reports them, and the brain's answer is read back.
@Suite struct AppNotesTests {
    @Test func offersTheRunningAppsByTheirLocalizedNames() {
        // A French Mac reports Mail as "Courrier": that name is offered, as is,
        // because it is also what the client reports as the front app.
        let running: [(name: String?, regular: Bool)] = [
            ("Courrier", true), ("Safari", true), ("courrier", true),  // the same app twice
            ("Finder", true), (nil, true), ("  ", true),
            ("Spotlight", false),  // an agent, not an app the user works in
            ("Starling", true),  // Starling itself
            ("Éditeur de script", true),
        ]
        let names = AppNotes.choices(running: running, own: "Starling")
        #expect(names == ["Courrier", "Éditeur de script", "Finder", "Safari"])
        #expect(!names.contains("Mail"))
        #expect(AppNotes.choices(running: [], own: nil).isEmpty)
    }

    @Test func runsTheBrainsNotesCommandWithTheChosenName() {
        #expect(AppNotes.listArguments == ["-m", "starling.cli", "notes", "--json", "list"])
        #expect(AppNotes.addArguments(app: "Courrier", note: "Signe « Sam »")
            == ["-m", "starling.cli", "notes", "--json", "add", "--", "Courrier", "Signe « Sam »"])
        #expect(AppNotes.removeArguments(app: "Courrier") == ["-m", "starling.cli", "notes", "--json", "remove", "--", "Courrier"])
    }

    @Test func aNameOrNoteThatStartsWithADashIsNeverAnOption() {
        // "--" ends the options, so "-h" or "--config=x" stay the app and the note.
        let add = AppNotes.addArguments(app: "--config=/tmp/x", note: "-h")
        #expect(add.suffix(4) == ["add", "--", "--config=/tmp/x", "-h"])
        #expect(AppNotes.removeArguments(app: "-v").suffix(3) == ["remove", "--", "-v"])
    }

    @Test func notesNameWhoGetsThemLikeTheDisclosure() {
        #expect(Disclosure.notesRecipient(provider: "OpenAI", model: nil, localBaseURL: nil) == "OpenAI")
        #expect(Disclosure.notesRecipient(provider: "OpenRouter", model: "google/gemini-3.1-flash-lite", localBaseURL: nil)
            == "OpenRouter (Google model)")
        #expect(Disclosure.notesRecipient(provider: "Demo", model: nil, localBaseURL: nil) == nil)
        #expect(Disclosure.notesRecipient(provider: "Local", model: nil, localBaseURL: "http://127.0.0.1:11434/v1") == nil)
        #expect(Disclosure.notesRecipient(provider: "Local", model: nil, localBaseURL: "http://gpu-box.lan:11434/v1")
            == "the Ollama server at gpu-box.lan")
        #expect(Disclosure.appNotesLine(recipient: "OpenAI").contains("go to OpenAI"))
        #expect(Disclosure.appNotesLine(recipient: nil).contains("stay on this Mac"))
    }

    @Test func readsTheBrainsAnswer() throws {
        let out = Data("""
        warning: ignoring something
        {"ok": true, "error": null, "app": "Courrier", "apps": {"Safari": ["Use private windows"], "Courrier": ["Signe Sam"]}, "enabled": true}
        """.utf8)
        let got = try #require(AppNotes.parse(out))
        #expect(got.ok && got.app == "Courrier" && got.enabled && got.error == nil)
        #expect(got.appNames == ["Courrier", "Safari"])
        #expect(got.apps["Courrier"] == ["Signe Sam"])
        let refused = try #require(AppNotes.parse(Data(#"{"ok": false, "error": "a note is at most 200 characters", "app": null, "apps": {}, "enabled": false}"#.utf8)))
        #expect(!refused.ok && refused.error == "a note is at most 200 characters" && !refused.enabled)
        #expect(AppNotes.parse(Data("Traceback (most recent call last):\n".utf8)) == nil)
        #expect(AppNotes.parse(Data()) == nil)
    }
}
