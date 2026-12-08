import XCTest
#if canImport(VoiceKit)
@testable import VoiceKit
#else
@testable import Meet
#endif

/// Notes as data (Phase 3): reading the AI's JSON leniently, merging live updates in code (settled topics kept, one new
/// topic at most, nothing resting on lines that don't exist), your edits winning over later passes, and the Markdown.
final class MeetingNotesTests: XCTestCase {
    /// Line n is said at n × 10 s.
    let time: (Int) -> Double? = { $0 >= 0 && $0 < 400 ? Double($0) * 10 : nil }
    let valid = Set(0..<400)

    func owner(_ label: String) -> String? {
        switch label.lowercased() {
        case "you": return "you"
        case "priya": return "voice:1"
        case "speaker 2": return "voice:2"
        default: return nil
        }
    }

    func topic(_ title: String, _ lines: [Int], points: [(String, [Int])] = []) -> MeetingNotes.Topic {
        MeetingNotes.Topic(title: title, start: Double(lines.min() ?? 0) * 10, summary: "About \(title).",
                           points: points.map { MeetingNotes.Point(text: $0.0, evidence: $0.1) }, evidence: lines)
    }

    func testReadsTheRepliesJSONLeniently() throws {
        let reply = """
            Here are the notes:
            ```json
            {"title": "Pricing and launch", "summary": "They agreed the price.",
             "topics": [{"title": "Pricing", "start": "L3", "summary": "The new price.",
                         "points": [{"text": "29 dollars a month", "evidence": ["L4"]}, "a bare point"],
                         "evidence": ["L3-L5", 7, "9"],
                         "fishbone": {"question": "Why is the export slow?",
                                      "branches": [{"label": "Volume", "detail": "2 million invoices", "evidence": ["L9"]},
                                                   {"label": "Tooling", "detail": "old export tool", "evidence": "L10"}]}}],
             "decisions": [{"text": "Price is 29 dollars", "evidence": ["L6"]}],
             "todos": [{"text": "Run the billing test", "owner": "Speaker 2", "due": "Friday", "evidence": ["L6"]},
                       {"text": "Send the deck", "owner": "Priya", "due": null, "evidence": ["L7"]},
                       {"text": "Write up notes", "owner": "You", "evidence": ["L15"]},
                       {"text": "Book the room", "owner": "Arjun", "evidence": ["L16"]},
                       {"text": "Nobody's", "owner": null, "evidence": ["L17"]}],
             "terms": [{"name": "Pune", "note": "where sales sits"}]}
            ```
            """
        let notes = try XCTUnwrap(MeetingNotes.parse(reply, owner: owner, time: time))
        XCTAssertEqual(notes.title, "Pricing and launch")
        XCTAssertEqual(notes.topics.count, 1)
        let pricing = notes.topics[0]
        XCTAssertEqual(pricing.evidence, [3, 4, 5, 7, 9])
        XCTAssertEqual(pricing.start, 30)
        XCTAssertEqual(pricing.points.map(\.text), ["29 dollars a month", "a bare point"])
        XCTAssertEqual(pricing.fishbone?.branches.map(\.evidence), [[9], [10]])
        XCTAssertEqual(notes.todos.map(\.owner), ["voice:2", "voice:1", "you", "Arjun", nil])
        XCTAssertEqual(notes.todos[0].due, "Friday")
        XCTAssertNil(notes.todos[1].due)
        XCTAssertNil(MeetingNotes.parse("Sorry, I can't do that.", owner: owner, time: time))
        XCTAssertNil(MeetingNotes.parse("{\"answer\": 42}", owner: owner, time: time))
        XCTAssertNil(MeetingNotes.parse("{\"summary\": \"cut off", owner: owner, time: time))
    }

    func testCleaningDropsWhatNoLineSays() {
        var notes = MeetingNotes(summary: "S", topics: [
            topic("Real", [1, 2, 999], points: [("kept", [2]), ("made up", [998])]),
            topic("Invented", [997]),
        ], decisions: [.init(text: "Real decision", evidence: [3]), .init(text: "No lines", evidence: []),
                       .init(text: "Bad lines", evidence: [1234]), .init(text: "real decision", evidence: [4])],
           todos: [.init(text: "Do it", owner: "you", evidence: [5]), .init(text: "Phantom", evidence: [])])
        notes = notes.cleaned(valid: valid, time: time, mostTopics: 12)
        XCTAssertEqual(notes.topics.map(\.title), ["Real"])
        XCTAssertEqual(notes.topics[0].evidence, [1, 2])
        XCTAssertEqual(notes.topics[0].points.map(\.text), ["kept"])
        XCTAssertEqual(notes.decisions.map(\.text), ["Real decision"])
        XCTAssertEqual(notes.todos.map(\.text), ["Do it"])
    }

    func testSettledTopicsStayAndOnlyOneNewTopicIsAdded() {
        // Four topics: the first two are settled, the last two open.
        let before = MeetingNotes(title: "T", summary: "S", topics: [
            topic("Intro", [0, 1, 2]), topic("Pricing", [20, 21, 22]),
            topic("Launch", [40, 41]), topic("Migration", [60, 61]),
        ])
        var changedIntro = topic("Intro", [0, 1, 2])
        changedIntro.summary = "The AI rewrote a settled topic."
        let reply = MeetingNotes(title: "T", summary: "S2", topics: [
            changedIntro,
            topic("Launch date", [40, 41, 42]),           // the open "Launch", retitled: same lines
            // "Migration" left out: it stays as it was
            topic("Hiring", [80, 81]),                    // new: 3 min after Migration began
            topic("Office move", [85, 86]),               // a second new one: folded into Hiring
        ])
        let merged = before.merged(with: reply, valid: valid, time: time)
        XCTAssertEqual(merged.topics.map(\.title), ["Intro", "Pricing", "Launch date", "Migration", "Hiring"])
        XCTAssertEqual(merged.topics[0].summary, "About Intro.", "a settled topic isn't changed")
        XCTAssertEqual(merged.topics[2].evidence, [40, 41, 42])
        XCTAssertEqual(merged.topics[4].evidence, [80, 81, 85, 86])
        XCTAssertEqual(merged.summary, "S2")
    }

    func testNoNewTopicWithinTwoMinutesOfTheLast() {
        let before = MeetingNotes(summary: "S", topics: [topic("Pricing", [10, 11])])
        // Starts 60 s after Pricing: too soon, so it's part of Pricing.
        let reply = MeetingNotes(summary: "S", topics: [topic("Pricing", [10, 11, 12]), topic("Discounts", [16, 17])])
        let merged = before.merged(with: reply, valid: valid, time: time)
        XCTAssertEqual(merged.topics.map(\.title), ["Pricing"])
        XCTAssertEqual(merged.topics[0].evidence, [10, 11, 12, 16, 17])
        // The first update starts with one topic, whatever the reply held.
        let first = MeetingNotes().merged(with: MeetingNotes(summary: "S", topics: [topic("A", [0, 1]), topic("B", [3, 4])]),
                                          valid: valid, time: time)
        XCTAssertEqual(first.topics.map(\.title), ["A"])
    }

    func testDecisionsTheReplyLeftOutStay() {
        let before = MeetingNotes(summary: "S", decisions: [.init(text: "Price is 29", evidence: [5]),
                                                            .init(text: "Launch Feb 1", evidence: [11])],
                                  todos: [.init(text: "Billing test", owner: "voice:2", evidence: [6])])
        let reply = MeetingNotes(summary: "S", decisions: [.init(text: "The price is $29 a month", evidence: [5])],
                                 todos: [])
        let merged = before.merged(with: reply, valid: valid, time: time)
        XCTAssertEqual(merged.decisions.map(\.text), ["The price is $29 a month", "Launch Feb 1"])
        XCTAssertEqual(merged.todos.map(\.text), ["Billing test"])
    }

    func testTooManyTopicsJoinTheShortestNeighbours() {
        var topics: [MeetingNotes.Topic] = []
        for i in 0..<13 { topics.append(topic("T\(i)", i == 5 || i == 6 ? [i * 20] : [i * 20, i * 20 + 1, i * 20 + 2])) }
        let notes = MeetingNotes(summary: "S", topics: topics).cleaned(valid: valid, time: time, mostTopics: 12)
        XCTAssertEqual(notes.topics.count, 12)
        XCTAssertEqual(notes.topics[5].title, "T5")
        XCTAssertEqual(notes.topics[5].evidence, [100, 120], "T5 and T6, the two smallest neighbours, are one")
        XCTAssertEqual(MeetingNotes.finalTopicLimit(minutes: 10), 3)
        XCTAssertEqual(MeetingNotes.finalTopicLimit(minutes: 2), 1)
        XCTAssertEqual(MeetingNotes.finalTopicLimit(minutes: 90), 8)
    }

    func testYourEditsWinOverLaterPasses() {
        var notes = MeetingNotes(summary: "AI summary", topics: [topic("Pricing", [1, 2], points: [("29 a month", [2])])],
                                 decisions: [.init(text: "Price is 29", evidence: [2]), .init(text: "Wrong one", evidence: [3])],
                                 todos: [.init(text: "Billing test", owner: "voice:2", evidence: [4])])
        notes.edit("decision", original: "Price is 29", evidence: [2], to: "Price is $29 a month, from March")
        notes.edit("decision", original: "Wrong one", evidence: [3], to: "")
        notes.edit("todo", original: "Billing test", evidence: [4], to: "Billing test", done: true)
        notes.edit("summary", original: "AI summary", evidence: [], to: "My summary")
        XCTAssertEqual(notes.decisions.map(\.text), ["Price is $29 a month, from March"])
        XCTAssertEqual(notes.todos.first?.done, true)
        // Editing the same item again keeps one edit.
        notes.edit("decision", original: "Price is $29 a month, from March", evidence: [2], to: "Price is $29 a month")
        XCTAssertEqual(notes.edits.filter { $0.kind == "decision" }.count, 2)
        // A later pass rewords everything: the edits are found by their lines and put back.
        let reply = MeetingNotes(summary: "New AI summary", topics: [topic("Pricing", [1, 2])],
                                 decisions: [.init(text: "They settled on 29", evidence: [2]),
                                             .init(text: "Wrong one, reworded", evidence: [3])],
                                 todos: [.init(text: "Run the billing test", owner: "voice:2", evidence: [4])])
        let merged = notes.merged(with: reply, valid: valid, time: time)
        XCTAssertEqual(merged.summary, "My summary")
        XCTAssertEqual(merged.decisions.map(\.text), ["Price is $29 a month"])
        XCTAssertEqual(merged.todos.map(\.text), ["Billing test"])
        XCTAssertEqual(merged.todos.first?.done, true)
        let final = notes.finished(with: reply, valid: valid, time: time, minutes: 10)
        XCTAssertEqual(final.decisions.map(\.text), ["Price is $29 a month"])
    }

    func testPromptSendsSettledTopicsByTitleOnly() {
        let notes = MeetingNotes(title: "T", summary: "S", topics: [
            topic("Intro", [0], points: [("hello", [0])]), topic("Pricing", [20], points: [("29", [20])]),
            topic("Launch", [40], points: [("Feb 1", [40])]),
        ], todos: [.init(text: "Deck", owner: "voice:1", evidence: [7])])
        let json = notes.promptJSON { $0 == "voice:1" ? "Priya" : $0 }
        XCTAssertTrue(json.contains("\"settled_topics\":[{\"summary\":\"About Intro.\",\"title\":\"Intro\"}]"), json)
        XCTAssertFalse(json.contains("hello"))
        XCTAssertTrue(json.contains("\"Feb 1\""))
        XCTAssertTrue(json.contains("\"owner\":\"Priya\""))
        let line = MeetingLine(id: 41, speaker: .them, text: "Hi.", at: Date(timeIntervalSince1970: 723), voice: 1)
        XCTAssertEqual(MeetingNotes.promptLine(line, start: Date(timeIntervalSince1970: 0), label: "Priya"), "[L41 12:03 Priya] Hi.")
    }

    func testMarkdownAndRenaming() {
        let start = Date(timeIntervalSince1970: 1_795_510_805)
        var record = MeetingRecord(id: "r", started: start, ended: start.addingTimeInterval(60), lines: [
            .init(id: 0, t: 0, side: "them", voice: 1, text: "I'm Priya."),
            .init(id: 1, t: 5, side: "them", voice: 2, text: "Billing can do it by Friday."),
            .init(id: 2, t: 9, side: "you", text: "Great."),
        ], voices: [.init(voice: 1, number: 1, name: "Priya"), .init(voice: 2, number: 2)])
        record.notes = MeetingNotes(title: "Billing check", summary: "Speaker 2 will test billing.",
                                    topics: [topic("Billing", [1], points: [("Speaker 2 can do it by Friday", [1])])],
                                    decisions: [.init(text: "Go ahead", evidence: [2])],
                                    todos: [.init(text: "Test billing", owner: "voice:2", due: "Friday", evidence: [1]),
                                            .init(text: "Write notes", owner: "you", evidence: [2]),
                                            .init(text: "Send deck", owner: "voice:1", evidence: [0])],
                                    terms: [.init(name: "Billing", note: "the payments system")])
        record.notesMarkdown = record.renderedNotes()
        XCTAssertEqual(record.title, "Billing check")
        XCTAssertEqual(record.notesMarkdown, """
            # Billing check

            Speaker 2 will test billing.

            ## Decisions
            - Go ahead

            ## Action items
            - [ ] Speaker 2: Test billing (by Friday)
            - [ ] You: Write notes
            - [ ] Priya: Send deck

            ## Billing
            About Billing.
            - Speaker 2 can do it by Friday

            ## Names and terms
            - **Billing**: the payments system
            """)
        XCTAssertEqual(record.ownerKey("speaker 2"), "voice:2")
        XCTAssertEqual(record.ownerKey("PRIYA"), "voice:1")
        XCTAssertEqual(record.ownerKey("You"), "you")
        XCTAssertNil(record.ownerKey("Arjun"))
        record.rename(voice: 2, to: "Rahul")
        XCTAssertTrue(record.notesMarkdown.contains("- [ ] Rahul: Test billing (by Friday)"))
        XCTAssertTrue(record.notesMarkdown.contains("Rahul will test billing."))
        XCTAssertTrue(record.notesMarkdown.contains("- Rahul can do it by Friday"))
        XCTAssertFalse(record.notesMarkdown.contains("Speaker 2"))
        // The export's notes follow the data; a custom title heads them.
        record.customTitle = "Friday billing"
        XCTAssertTrue(MeetingExport.markdown(record, timeZone: TimeZone(identifier: "Asia/Kolkata")!)
            .hasPrefix("# Friday billing\n\nRahul will test billing."))
        // A record with notes survives being written and read.
        let data = try! MeetingRecord.encoder.encode(record)
        XCTAssertEqual(try! MeetingRecord.decoder.decode(MeetingRecord.self, from: data), record)
    }

    func testNewItemsAreMarked() {
        let before = MeetingNotes(summary: "S", decisions: [.init(text: "A", evidence: [1])])
        let after = MeetingNotes(summary: "S", topics: [topic("Pricing", [1], points: [("p", [1])])],
                                 decisions: [.init(text: "A", evidence: [1]), .init(text: "B", evidence: [2])])
        XCTAssertEqual(after.newKeys(since: before), ["d:b", "s:pricing", "p:p"])
        XCTAssertTrue(MeetingNotes.thin([3], words: { _ in 4 }))
        XCTAssertFalse(MeetingNotes.thin([3, 4], words: { _ in 2 }))
        XCTAssertFalse(MeetingNotes.thin([3], words: { _ in 12 }))
    }

    func testLongMeetingsAreNotedInParts() {
        // 2 ½ hours, a line every 20 s of 100 characters: 450 lines, 45,000 characters.
        let seconds = (0..<450).map { Double($0) * 20 }
        let sizes = [Int](repeating: 100, count: 450)
        let parts = MeetingNotes.parts(seconds: seconds, sizes: sizes, splitAbove: 6_000, partLength: 3_600, characters: 30_000)
        XCTAssertEqual(parts.count, 3, "two and a half hours fit no two parts of an hour: three")
        XCTAssertEqual(parts.first?.lowerBound, 0)
        XCTAssertEqual(parts.last?.upperBound, 450)
        for (a, b) in zip(parts, parts.dropFirst()) { XCTAssertEqual(a.upperBound, b.lowerBound) }
        for part in parts { XCTAssertLessThanOrEqual(seconds[min(449, part.upperBound)] - seconds[part.lowerBound], 3_600) }
        // 40 minutes but 45,000 characters: two parts by length alone.
        let dense = MeetingNotes.parts(seconds: (0..<300).map { Double($0) * 8 }, sizes: [Int](repeating: 150, count: 300),
                                       splitAbove: 6_000, partLength: 3_600, characters: 30_000)
        XCTAssertEqual(dense.count, 2)
        // A short one: one part.
        XCTAssertEqual(MeetingNotes.parts(seconds: [0, 10, 20], sizes: [50, 50, 50], splitAbove: 6_000, partLength: 3_600,
                                          characters: 30_000), [0..<3])
        // Parts joined: their topics in order, the whole's title.
        let joined = MeetingNotes.joined([MeetingNotes(title: "A", summary: "a", topics: [topic("One", [1])]),
                                          MeetingNotes(title: "B", summary: "b", topics: [topic("Two", [200])])],
                                         title: "Whole", summary: "")
        XCTAssertEqual(joined.title, "Whole")
        XCTAssertEqual(joined.summary, "a b")
        XCTAssertEqual(joined.topics.map(\.title), ["One", "Two"])
    }
}
