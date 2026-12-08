import XCTest
#if canImport(VoiceKit)
@testable import VoiceKit
#else
@testable import Meet
#endif

/// Meeting records (Phase 2): reading older records, renaming speakers afterwards, search, and the exports.
final class MeetingRecordTests: XCTestCase {
    private let zone = TimeZone(identifier: "Asia/Kolkata")!
    /// 2026-11-24 14:30:05 in Bangalore.
    private let start = Date(timeIntervalSince1970: 1_795_510_805)

    private func record() -> MeetingRecord {
        var record = MeetingRecord(
            id: "2026-11-24T14-30-05", started: start, ended: start.addingTimeInterval(1_500), app: "Microsoft Teams",
            lines: [
                .init(id: 0, t: 1.2, end: 4.5, side: "them", voice: 1, text: "Shall we start with pricing?"),
                .init(id: 1, t: 5.0, end: 7.1, side: "you", text: "Yes, go ahead."),
                .init(id: 2, t: 7.4, end: 12.0, side: "them", voice: 2, text: "Hi, I'm Priya, I run sales in Pune."),
                .init(id: 3, t: 12.5, side: "them", voice: 1, text: "Great. Café numbers are up twelve percent."),
                .init(id: 4, t: 20.0, end: 22.0, side: "them", voice: 3, text: "Yeah."),
            ],
            voices: [.init(voice: 1, number: 1), .init(voice: 2, number: 2, name: "Priya", source: "conversation",
                                                       evidence: "00:07 “Hi, I'm Priya…”"),
                     .init(voice: 3)],
            notes: "# Pricing review\n\n## Decisions\n- Speaker 1 owns the price change.\n- Speaker 12 is someone else.\n"
                + "\n## Action items\n- [ ] Priya: send the deck\n- [x] Them: done already")
        record.audio = .init(call: "call.m4a", you: "you.m4a")
        return record
    }

    func testARecordFrom1_9_2StillReads() throws {
        let old = """
        {"id":"2026-11-24T14-30-05","started":"2026-11-24T09:00:05Z","ended":"2026-11-24T09:10:05Z",
         "lines":[{"id":0,"t":1.5,"side":"them","voice":1,"text":"Hello there everyone"},
                  {"id":1,"t":4,"side":"you","text":"Hi"}],
         "voices":[{"voice":1,"number":1}],"notesMarkdown":"# Old one","version":1,"app":"Zoom"}
        """
        let record = try MeetingRecord.decoder.decode(MeetingRecord.self, from: Data(old.utf8))
        XCTAssertEqual(record.version, 1)
        XCTAssertNil(record.lines[0].end)
        XCTAssertNil(record.audio)
        XCTAssertEqual(record.title, "Old one")
        XCTAssertEqual(record.label(record.lines[0]), "Speaker 1")
        // No end kept: up to the next line on that side, or a guess from its length.
        XCTAssertEqual(record.end(of: record.lines[0]), 3.0, accuracy: 0.01)
    }

    func testLabelsTitleAndPeople() {
        let r = record()
        XCTAssertEqual(r.lines.map { r.label($0) }, ["Speaker 1", "You", "Priya", "Speaker 1", "Them"])
        XCTAssertEqual(r.participants, ["You", "Speaker 1", "Priya", "Them"])
        XCTAssertEqual(r.speakers.map(\.label), ["Speaker 1", "Priya", "Them"])
        XCTAssertEqual(r.title, "Pricing review")
        var titled = r
        titled.customTitle = "Acme pricing"
        XCTAssertEqual(titled.title, "Acme pricing")
        XCTAssertEqual(r.line(at: 6)?.id, 1)
        XCTAssertEqual(r.line(at: 7.38)?.id, 2, "a line a moment before it starts is close enough")
        XCTAssertNil(r.line(at: 0.5))
    }

    func testRenamingASpeakerAfterwardsRelabelsTheirLinesAndTheNotes() {
        var r = record()
        r.rename(voice: 1, to: "Rahul Mehta")
        XCTAssertEqual(r.label(r.lines[0]), "Rahul Mehta")
        XCTAssertEqual(r.label(r.lines[3]), "Rahul Mehta")
        XCTAssertTrue(r.notesMarkdown.contains("- Rahul Mehta owns the price change."))
        XCTAssertTrue(r.notesMarkdown.contains("- Speaker 12 is someone else."), "only the whole label")
        XCTAssertEqual(r.voices[0].source, "user")
        // Renamed again: the notes follow.
        r.rename(voice: 1, to: "Rahul")
        XCTAssertTrue(r.notesMarkdown.contains("- Rahul owns the price change."))
        // A name taken off: back to its number.
        r.rename(voice: 1, to: "  ")
        XCTAssertEqual(r.label(r.lines[0]), "Speaker 1")
        XCTAssertTrue(r.notesMarkdown.contains("- Speaker 1 owns the price change."))
        // "Them" is nobody in particular: naming the voice doesn't touch the notes' "Them".
        r.rename(voice: 3, to: "Dev")
        XCTAssertEqual(r.label(r.lines[4]), "Dev")
        XCTAssertTrue(r.notesMarkdown.contains("- [x] Them: done already"))
        // And taking Dev's name off gives the voice a number, not "Them".
        r.rename(voice: 3, to: "")
        XCTAssertEqual(r.label(r.lines[4]), "Speaker 3")
        XCTAssertEqual(MeetingRecord.replacingWord("Raj", with: "Raj K", in: "Raj, Rajesh and (Raj)."), "Raj K, Rajesh and (Raj K).")
    }

    func testSearchFindsWordsAnywhereIgnoringCaseAndAccents() {
        let r = record()
        XCTAssertTrue(r.matches("pricing"))
        XCTAssertTrue(r.matches("cafe twelve"))
        XCTAssertTrue(r.matches("priya deck"))
        XCTAssertFalse(r.matches("pricing berlin"))
        XCTAssertEqual(r.lines(matching: "café").map(\.id), [3])
        XCTAssertEqual(r.lines(matching: "PRIYA pune").map(\.id), [2])
        XCTAssertEqual(r.lines(matching: "pricing ahead").map(\.id), [0, 1], "no line has both: lines with either")
        XCTAssertTrue(r.lines(matching: "  ").isEmpty)
    }

    func testTheMarkdownExportIsTheNotesThenTheTranscript() {
        var r = record()
        let md = MeetingExport.markdown(r, timeZone: zone)
        XCTAssertTrue(md.hasPrefix("# Pricing review\n\n## Decisions\n"))
        XCTAssertTrue(md.contains("\n\n## Transcript\n\n**14:30:06 Speaker 1:** Shall we start with pricing?\n\n**14:30:10 You:** Yes, go ahead."))
        XCTAssertTrue(md.hasSuffix("**14:30:25 Them:** Yeah.\n"))
        XCTAssertEqual(MeetingExport.markdownName(r, timeZone: zone), "2026-11-24 14.30 Microsoft Teams.md")
        r.customTitle = "Acme: pricing / Q3"
        XCTAssertTrue(MeetingExport.markdown(r, timeZone: zone).hasPrefix("# Acme: pricing / Q3\n"))
        XCTAssertEqual(MeetingExport.vaultName(r, timeZone: zone), "2026-11-24 14.30 Acme- pricing - Q3.md")
        r.notesMarkdown = "Just a line"
        XCTAssertTrue(MeetingExport.notes(r).hasPrefix("# Acme: pricing / Q3\n\nJust a line"))
        r.imported = "Podcast 42.mp3"
        XCTAssertEqual(MeetingExport.markdownName(r, timeZone: zone), "2026-11-24 14.30 Podcast 42.md")
    }

    func testTheVaultCopyHasFrontmatter() {
        var r = record()
        r.customTitle = "Acme \"big\" deal: pricing"
        let text = MeetingExport.vault(r, timeZone: zone)
        let front = text.components(separatedBy: "---\n")[1]
        XCTAssertEqual(front, """
        title: "Acme \\"big\\" deal: pricing"
        date: 2026-11-24T14:30:05+05:30
        app: "Microsoft Teams"
        duration: 25 min
        participants: ["You", "Speaker 1", "Priya", "Them"]
        tags: [meeting, murmur]
        murmur: "2026-11-24T14-30-05"

        """)
        XCTAssertTrue(text.contains("---\n\n# Acme \"big\" deal: pricing\n"))
    }

    func testSubtitles() {
        let srt = MeetingExport.srt(record())
        XCTAssertTrue(srt.hasPrefix("1\n00:00:01,200 --> 00:00:04,500\nSpeaker 1: Shall we start with pricing?\n\n2\n"))
        // Line 3 has no end: up to a guess from its length, never past the next line on its side.
        XCTAssertTrue(srt.contains("4\n00:00:12,500 --> 00:00:15,650\nSpeaker 1: Great."), srt)
        XCTAssertEqual(MeetingExport.srtTime(3_725.4), "01:02:05,400")
    }

    func testRichCopyHTML() {
        let html = MeetingExport.html("# Title\n\nIntro with **bold** & <tags>.\n\n## Items\n- [ ] Priya: send\n- [x] Done\n- plain\n1. first\n2. second")
        XCTAssertTrue(html.contains("<h1>Title</h1>"))
        XCTAssertTrue(html.contains("<p>Intro with <b>bold</b> &amp; &lt;tags&gt;.</p>"))
        XCTAssertTrue(html.contains("<ul>\n<li>☐ Priya: send</li>\n<li>☑ Done</li>\n<li>plain</li>\n</ul>\n<ol>\n<li>first</li>\n<li>second</li>\n</ol>"))
        XCTAssertEqual(MeetingExport.inline("a *word* and 2*3*4"), "a <i>word</i> and 2*3*4")
    }

    func testRecordsAreKeptInTheirFoldersAndBackedUp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("records-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var older = record()
        older.id = "2026-11-20T09-00-00"
        older.started = start.addingTimeInterval(-86_400 * 4)
        try older.write(under: root)
        let newer = record()
        try newer.write(under: root)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("junk"), withIntermediateDirectories: true)
        XCTAssertEqual(MeetingRecord.all(under: root).map(\.id), [newer.id, older.id])
        let backup = try newer.backUp(under: root, now: start)
        XCTAssertTrue(backup.lastPathComponent.hasPrefix("meeting.before-"))
        XCTAssertEqual(MeetingRecord.read(newer.folder(under: root)), newer)
        XCTAssertNil(newer.audioURL("call", under: root), "no sound file there yet")
        try Data().write(to: newer.folder(under: root).appendingPathComponent("call.m4a"))
        XCTAssertNotNil(newer.audioURL("call", under: root))
    }
}
