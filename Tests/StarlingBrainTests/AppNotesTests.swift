// Tests for AppNotes.swift, the port of starling/app_notes.py (Starling @ e369e3e, MIT): tests/test_app_notes.py's
// store tests, the file as Python's json.dump writes it, and the Python's error texts for broken files.

import Foundation
import XCTest
@testable import StarlingBrain

final class AppNotesTests: XCTestCase {
    let mailNote = "Sign emails with 'Best, Sam'"
    var store: AppNotes!
    var dir: URL!

    override func setUpWithError() throws {
        dir = try FoundationsFixtures.tempDir()
        store = AppNotes.inDataDir(dir.path + "/data")
    }

    func all() throws -> [String: [String]] {
        Dictionary(uniqueKeysWithValues: try store.all().map { ($0.0, $0.1) })
    }

    func exists() -> Bool { FileManager.default.fileExists(atPath: store.path) }

    func testNotesAreSavedPerAppAndFoundByName() throws {
        XCTAssertTrue(try store.add("Mail", mailNote) == ("Mail", [mailNote]))
        XCTAssertEqual(try store.add("mail.app", "Never send without asking").0, "Mail")
        try store.add("Slack", "Reply in the thread")
        XCTAssertTrue(store.forApp("MAIL")! == ("Mail", [mailNote, "Never send without asking"]))
        XCTAssertEqual(store.forApp("Mail.exe")?.0, "Mail")
        XCTAssertTrue(store.forApp("Slack")! == ("Slack", ["Reply in the thread"]))
        XCTAssertEqual(try AppNotes(store.path).all().map(\.0), ["Mail", "Slack"])
        XCTAssertEqual(try all(), ["Mail": [mailNote, "Never send without asking"], "Slack": ["Reply in the thread"]])
    }

    func testNotesNeverReachADifferentAppWithASimilarName() throws {
        try store.add("Mail", mailNote)
        for other in ["Mailspring", "Gmail", "Mai", "", nil] as [String?] { XCTAssertNil(store.forApp(other)) }
        XCTAssertEqual(STAppNotes.appKey(" Notes.app "), "notes")
    }

    func testRemoveAndClear() throws {
        try store.add("Mail", mailNote)
        try store.add("Slack", "Reply in the thread")
        XCTAssertNotNil(try store.remove("mail"))
        XCTAssertNil(try store.remove("Mail"))
        XCTAssertNil(store.forApp("Mail"))
        XCTAssertNotNil(store.forApp("Slack"))
        try store.clear()
        XCTAssertFalse(exists())
        XCTAssertTrue(try store.all().isEmpty)
        try store.clear()
    }

    func testRemovingTheLastAppDeletesTheFile() throws {
        try store.add("Mail", mailNote)
        try store.remove("Mail")
        XCTAssertFalse(exists())
    }

    func testCapsOnAppsLinesAndLength() throws {
        for i in 0..<STAppNotes.maxApps { try store.add("App \(i)", "note") }
        XCTAssertThrowsError(try store.add("One too many", "note")) { XCTAssertTrue("\($0)".contains("at most")) }
        for i in 0..<(STAppNotes.maxLines - 1) { try store.add("App 0", "another \(i)") }
        XCTAssertThrowsError(try store.add("App 0", "one more")) {
            XCTAssertTrue("\($0)".contains("already has \(STAppNotes.maxLines) notes"))
        }
        try store.add("App 1", String(repeating: "x", count: STAppNotes.maxChars))
        XCTAssertThrowsError(try store.add("App 1", String(repeating: "x", count: STAppNotes.maxChars + 1))) {
            XCTAssertTrue("\($0)".contains("characters"))
        }
    }

    func testEmptyOrMultilineNotesAndBadAppNamesAreRefused() {
        for (app, text) in [("Mail", ""), ("Mail", "   "), ("Mail", "line one\nline two"), ("", "note"), ("   ", "note"),
                            (".app", "note"), ("Ma\u{0}il", "note")] {
            XCTAssertThrowsError(try store.add(app, text))
            XCTAssertFalse(exists())
        }
    }

    func write(_ text: String) throws {
        try FileManager.default.createDirectory(atPath: dir.path + "/data", withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: store.path))
    }

    func testAHandEditedFileIsTrimmedToTheCaps() throws {
        var apps = STPyDict()
        for i in 0..<(STAppNotes.maxApps + 3) { apps["App \(i)"] = ["ok"] }
        apps["App 0"] = ["a", "b\nc", .string(String(repeating: "x", count: STAppNotes.maxChars + 1)), 7, "d", "e", "f",
                         "g", "h"]
        try write(STPy.jsonDumps(["version": 1, "apps": .object(apps)]))
        let notes = try store.all()
        XCTAssertEqual(notes.count, STAppNotes.maxApps)
        XCTAssertEqual(notes.first { $0.0 == "App 0" }?.1, ["a", "d", "e", "f", "g"])
    }

    func testABrokenFileMeansNoNotesAndIsNeverOverwritten() throws {
        try write("{not json")
        XCTAssertNil(store.forApp("Mail"))
        XCTAssertThrowsError(try store.add("Mail", mailNote)) { XCTAssertTrue("\($0)".contains("cannot read")) }
        XCTAssertEqual(try String(contentsOfFile: store.path, encoding: .utf8), "{not json")
    }

    func testBrokenFilesReadAsThePythonSays() throws {
        let cases: [(String, String)] = [
            ("{not json", "Expecting property name enclosed in double quotes: line 1 column 2 (char 1)"),
            ("{\"apps\": []}", "no apps table"),
            ("[1]", "no apps table"),
            ("{\"version\": 2, \"apps\": {}}", "unsupported app-notes version"),
            ("{\"version\": true, \"apps\": {}}", "unsupported app-notes version"),
            ("{\"version\": 1.0, \"apps\": {}}", "unsupported app-notes version"),
            ("\u{FEFF}{}", "Unexpected UTF-8 BOM (decode using utf-8-sig): line 1 column 1 (char 0)"),
            ("{\"apps\": {}}\r\n\r\n x", "Extra data: line 3 column 2 (char 15)"),
        ]
        for (text, why) in cases {
            try write(text)
            XCTAssertThrowsError(try store.add("A", "b")) { XCTAssertEqual("\($0)", "cannot read \(self.store.path): \(why)") }
        }
    }

    func testTheFileIsWhatJsonDumpWrites() throws {
        try store.add("Mail", mailNote)
        try store.add("Café ü", "Réponds en français 😀")
        try store.add("Mail", "x\"y\\z")
        let want = "{\n  \"version\": 1,\n  \"apps\": {\n    \"Mail\": [\n      \"Sign emails with 'Best, Sam'\",\n"
            + "      \"x\\\"y\\\\z\"\n    ],\n    \"Café ü\": [\n      \"Réponds en français 😀\"\n    ]\n  }\n}"
        XCTAssertEqual(try String(contentsOfFile: store.path, encoding: .utf8), want)
    }

    func testTheNotesFileIsOwnerOnly() throws {
        try store.add("Mail", mailNote)
        let mode = { (p: String) -> Int in
            ((try? FileManager.default.attributesOfItem(atPath: p))?[.posixPermissions] as? NSNumber)?.intValue ?? 0
        }
        XCTAssertEqual(mode(store.path) & 0o777, 0o600)
        XCTAssertEqual(mode(dir.path + "/data") & 0o777, 0o700)
    }

    func testAnExactDuplicateNoteIsRefusedButOtherCaseIsANewNote() throws {
        try store.add("Mail", mailNote)
        XCTAssertThrowsError(try store.add("mail.app", mailNote)) { XCTAssertTrue("\($0)".contains("already has that note")) }
        XCTAssertEqual(try store.add("Mail", mailNote.uppercased()).1, [mailNote, mailNote.uppercased()])
    }

    func testParallelWritersKeepEveryNoteAndAWholeFile() throws {
        let path = dir.path + "/data"
        let apps = (0..<STAppNotes.maxApps).map { "App\($0)" }
        DispatchQueue.concurrentPerform(iterations: STAppNotes.maxApps * 3) { i in
            // Each writer uses its own store object, like the app and a terminal.
            _ = try? AppNotes.inDataDir(path).add(apps[i % STAppNotes.maxApps], "note \(i)")
        }
        let notes = try AppNotes.inDataDir(path).all()
        XCTAssertEqual(notes.map(\.0).sorted(), apps.sorted())
        XCTAssertEqual(notes.map(\.1.count).reduce(0, +), STAppNotes.maxApps * 3)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: path).allSatisfy { !$0.hasSuffix(".tmp") })
    }

    func testShownNameHintMatchesTheBundleNameOnly() {
        let running = [("Mail.app", "Courrier"), ("Notes.app", "Notes")]
        XCTAssertEqual(STAppNotes.shownNameHint("mail", running), "Courrier")
        XCTAssertNil(STAppNotes.shownNameHint("Courrier", running))
        XCTAssertNil(STAppNotes.shownNameHint("Notes", running))
        XCTAssertNil(STAppNotes.shownNameHint("Mailspring", running))
    }

    func testAppNotesWillNotOverwriteANewerFormat() throws {
        let content = "{\"version\": 2, \"apps\": {\"Mail\": [\"First\"]}, \"new_field\": \"keep me\"}"
        try write(content)
        XCTAssertThrowsError(try store.add("Mail", "Second")) {
            XCTAssertTrue("\($0)".contains("unsupported app-notes version"))
        }
        XCTAssertEqual(try String(contentsOfFile: store.path, encoding: .utf8), content)
    }

    func testVersionlessAppNotesCanStillBeEdited() throws {
        try write("{\"apps\": {\"Mail\": [\"First\"]}}")
        XCTAssertTrue(try store.add("Mail", "Second") == ("Mail", ["First", "Second"]))
    }
}
