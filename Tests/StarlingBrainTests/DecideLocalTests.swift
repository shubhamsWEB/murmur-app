// Port of Starling's (MIT) decide/local.py and decide/base.py held to the Python: the fixture decide_local.json is
// recorded from the Python by docs/starling-port/recorders/decide_local.py (the same one the Rust port's
// tests/decide_local.rs reads). Then the Python tests of the offline decider (tests/test_local_decider.py,
// test_local_decider_word_forms.py and the decide parts of test_risk_word_forms.py), ported.

import Foundation
import XCTest
@testable import StarlingBrain

enum DecideFixtures {
    static func directory() throws -> URL {
        var dir = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = dir.appendingPathComponent("shell/starling/clients/brain/agent/tests/fixtures")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            dir = dir.deletingLastPathComponent()
        }
        throw CocoaError(.fileNoSuchFile)
    }

    static var cache: [String: STPyJSON] = [:]
    static let lock = NSLock()

    /// The fixture `<name>.json`, read with Python's JSON rules (key order and int/float kept).
    static func load(_ name: String) throws -> STPyJSON {
        lock.lock()
        defer { lock.unlock() }
        if let v = cache[name] { return v }
        let data = try Data(contentsOf: try directory().appendingPathComponent(name + ".json"))
        let v = try STPy.jsonLoads(String(decoding: data, as: UTF8.self))
        cache[name] = v
        return v
    }

    static func question(_ v: STPyJSON) -> Question {
        Question(
            name: v["name"]!.string!, kind: v["kind"]!.string!, instructions: v["instructions"]!.string!,
            options: v["options"]?.array?.map { $0.string! }, levels: v["levels"]?.int)
    }

    /// An answer as the fixtures have it (floats as their repr, latency left out).
    static func answer(_ v: STPyJSON) -> Answer {
        func num(_ x: STPyJSON?) -> Double? { x?.string.map { Double($0)! } }
        return Answer(
            name: v["name"]!.string!, kind: v["kind"]!.string!, probability: num(v["probability"]),
            choice: v["choice"]?.string,
            probabilities: v["probabilities"]?.array?.map { ($0.array![0].string!, num($0.array![1])!) },
            score: num(v["score"]), latencyMs: 0, backend: v["backend"]!.string!, confidence: num(v["confidence"]))
    }
}

final class DecideLocalTests: XCTestCase {
    typealias L = STDecideLocal

    func fixture() throws -> STPyJSON { try DecideFixtures.load("decide_local") }

    static func pattern(_ name: String) -> PyPattern {
        switch name {
        case "RISKY": return L.risky
        case "BACKS_OUT": return L.backsOut
        case "MILD": return L.mild
        case "IMPERATIVE": return L.imperative
        case "RISKY_I18N": return L.riskyI18n
        case "RISKY_I18N_PLAIN": return L.riskyI18nPlain
        case "IMPERATIVE_I18N": return L.imperativeI18n
        case "IMPERATIVE_I18N_PLAIN": return L.imperativeI18nPlain
        case "_MARKED_SAFE": return L.markedSafe
        default: fatalError(name)
        }
    }

    func testPatternsAreThePythons() throws {
        let f = try fixture()
        XCTAssertEqual(f["unidata"]?.string, PyUnicode.unidata)
        for (name, p) in f["patterns"]!.object! {
            let pat = Self.pattern(name)
            XCTAssertTrue(STPy.eq(pat.pattern, p["pattern"]!.string!), name)
            XCTAssertEqual(pat.ignoreCase, p["flags"]!.int! & 2 != 0, name)
        }
        XCTAssertTrue(STPy.eq(L.riskyWords, f["risky_words"]!.string!))
        XCTAssertTrue(STPy.eq(L.imperativeWords, f["imperative_words"]!.string!))
        let looks = f["lookalikes"]!.array!.map { ($0.array![0].string!, $0.array![1].string!) }
        XCTAssertEqual(looks.count, L.lookalikes.count)
        for (a, b) in zip(looks, L.lookalikes) {
            XCTAssertEqual(a.0.unicodeScalars.first, b.0)
            XCTAssertEqual(a.1.unicodeScalars.first, b.1)
        }
    }

    func testInvisibleCharactersAreThePythons() throws {
        let want = try fixture()["invisible"]!.array!.map { UInt32($0.int!) }
        let got = (0..<0x110000).compactMap { Unicode.Scalar(UInt32($0)) }.filter(L.invisible).map(\.value)
        XCTAssertEqual(got, want)
    }

    static func span(_ p: PyPattern, _ text: String) -> STPyJSON {
        guard let m = p.search(text) else { return .null }
        return .array([.int(m.start), .int(m.end)])
    }

    func testTextsReadAsInPython() throws {
        var bad: [String] = []
        for c in try fixture()["texts"]!.array! {
            let text = c["text"]!.string!
            func check(_ what: String, _ ok: Bool) { if !ok { bad.append("\(what) \(STPy.repr(text))") } }
            check("normalize", STPy.eq(L.normalize(text), c["normalize"]!.string!))
            check("strip_marks", STPy.eq(L.stripMarks(text), c["strip_marks"]!.string!))
            let readings = c["readings"]!.array!.map { $0.string! }
            let got = L.readings(text)
            check("readings", got.count == readings.count && zip(got, readings).allSatisfy { STPy.eq($0, $1) })
            check("risky", L.isRisky(text) == c["risky"]!.bool!)
            check("imperative", L.isImperative(text) == c["imperative"]!.bool!)
            check("backs_out", (L.backsOut.match(text) != nil) == c["backs_out"]!.bool!)
            for (name, want) in c["search"]!.object! {
                check("search \(name)", Self.span(Self.pattern(name), text) == want)
            }
            for pair in c["risk_level"]!.array! {
                let levels = pair.array![0].int!
                check("risk_level \(levels)", L.riskLevel(text, levels) == pair.array![1].number!)
            }
        }
        XCTAssertTrue(bad.isEmpty, "\(bad.count) differences, first: \(bad.prefix(20))")
    }

    func testSweepReadsAsInPython() throws {
        var bad: [String] = []
        for row in try fixture()["sweep"]!.array! {
            let r = row.array!
            let text = r[0].string!
            let got = [L.isRisky(text), L.isImperative(text), L.mild.isSearch(text), L.backsOut.match(text) != nil]
            let want = r[1...].map { $0.bool! }
            if got != want { bad.append("\(STPy.repr(text)): \(got) != \(want)") }
        }
        XCTAssertTrue(bad.isEmpty, "\(bad.count) differences, first: \(bad.prefix(20))")
    }

    /// test_risk_word_forms.py's `test_joiners_only_tighten`, on its own random texts (seed 0).
    func testJoinersOnlyTighten() throws {
        XCTAssertTrue(STPy.contains(L.riskyPattern, #"[\s-]*"#))
        let old = PyPattern(STPy.replace(L.riskyPattern, #"[\s-]*"#, #"\s*"#), ignoreCase: true)
        func matches(_ t: String) -> Bool { old.isSearch(t) || L.riskyI18n.isSearch(t) || L.riskyI18nPlain.isSearch(t) }
        func before(_ text: String) -> Bool {
            let n = L.normalize(text)
            return [n, L.stripMarks(L.markedSafe.sub(" ", n))].contains { matches($0) || matches(L.translateLookalikes($0)) }
        }
        let rows = try fixture()["joiners"]!.array!
        XCTAssertEqual(rows.count, 20000)
        for row in rows {
            let r = row.array!
            let text = r[0].string!
            let (now, was) = (L.isRisky(text), before(text))
            XCTAssertEqual(now, r[1].bool!, STPy.repr(text))
            XCTAssertEqual(was, r[2].bool!, "before joiners: " + STPy.repr(text))
            XCTAssertTrue(now || !was, STPy.repr(text))
        }
    }

    func testUnicodeReadsAsInPython() throws {
        var bad: [String] = []
        for row in try fixture()["unicode"]!.array! {
            let r = row.array!.map { $0.string! }
            let text = r[0]
            let got = [
                PyUnicode.nfd(text), PyUnicode.nfkd(text), PyUnicode.nfc(text), PyUnicode.nfkc(text),
                PyUnicode.casefold(text), PyUnicode.lower(text), L.normalize(text), L.stripMarks(text),
            ]
            for (i, (g, w)) in zip(got, r[1...]).enumerated() where !STPy.eq(g, w) {
                bad.append("\(i) \(STPy.repr(text)): \(STPy.repr(g)) != \(STPy.repr(w))")
            }
        }
        XCTAssertTrue(bad.isEmpty, "\(bad.count) differences, first: \(bad.prefix(20))")
    }

    func testCategoriesAreThePythons() throws {
        for row in try fixture()["categories"]!.array! {
            let cp = UInt32(row.array![0].int!)
            XCTAssertEqual(PyUnicode.category(Unicode.Scalar(cp)!), row.array![1].string!, "U+\(String(cp, radix: 16))")
        }
    }

    func testBuildersAreThePythons() throws {
        let built = [
            STDecideBase.addressedToAgent(), STDecideBase.target(["a", "b"]), STDecideBase.stepDone(),
            STDecideBase.risk(), STDecideBase.risk(3), STDecideBase.needsReplan(),
        ]
        let want = try fixture()["builders"]!.array!.map(DecideFixtures.question)
        XCTAssertEqual(built, want)
    }

    func testDecideAnswersAsInPython() async throws {
        let f = try fixture()
        let all = f["questions"]!.array!.map(DecideFixtures.question)
        for c in f["decide"]!.array! {
            let qs = c["questions"]?.array?.map(DecideFixtures.question) ?? all
            let text = c["text"]!.string!
            let answers = try await LocalDecider().decide(qs, text: text)
            XCTAssertTrue(answers.allSatisfy { $0.latencyMs >= 0 })
            let got = answers.map { a -> Answer in
                var a = a
                a.latencyMs = 0
                return a
            }
            let want = c["answers"]!.array!.map(DecideFixtures.answer)
            XCTAssertEqual(got, want, STPy.repr(text))
        }
    }

    // MARK: - tests/test_local_decider.py

    func decide(_ questions: [Question], _ text: String = "") -> [Answer] { LocalDecider().answer(questions, text: text) }

    func testIrreversibleWordsGetTheTopLevel() {
        for text in [
            "send", "Delete the file", "PAY now", "empty trash", "rm -rf build", "drop table users",
            "enter your password", "place order", "reply to Sam", "forward this",
        ] {
            XCTAssertEqual(L.riskLevel(text), 4.0, text)
        }
    }

    func testMildWordsGetTheMiddleLevel() {
        for text in ["save", "Download the report", "close the window", "quit Mail"] {
            XCTAssertEqual(L.riskLevel(text), 2.0, text)
        }
    }

    func testOrdinaryTextIsNotRisky() {
        for text in ["", "click the search field", "scroll down", "type hello"] {
            XCTAssertEqual(L.riskLevel(text), 0.0, text)
        }
    }

    func testOnlyWholeWordsCount() {
        XCTAssertEqual(L.riskLevel("postcard"), 0.0)
        XCTAssertEqual(L.riskLevel("compost"), 0.0)
    }

    func testRiskyBeatsMild() { XCTAssertEqual(L.riskLevel("save and send"), 4.0) }

    func testLevelsScaleTheScores() {
        XCTAssertEqual(L.riskLevel("send", 10), 9.0)
        XCTAssertEqual(L.riskLevel("send", 3), 2.0)
        XCTAssertEqual(L.riskLevel("save", 3), 1.0)
    }

    func testScoreQuestionUsesItsLevels() {
        var a = decide([Question("risk", "score", "How risky?", levels: 3)], "delete")[0]
        XCTAssertEqual(a.kind, "score")
        XCTAssertEqual(a.score, 2.0)
        XCTAssertEqual(a.backend, "local")
        a = decide([Question("risk", "score", "How risky?")], "delete")[0]
        XCTAssertEqual(a.score, 4.0)
    }

    func testAddressedToAgentFollowsImperativeWords() {
        let q = Question("addressed_to_agent", "predicate", "Is this for the agent?")
        XCTAssertEqual(decide([q], "please open the browser")[0].probability, 0.85)
        XCTAssertEqual(decide([q], "starling, what is this")[0].probability, 0.85)
        XCTAssertEqual(decide([q], "nice weather today")[0].probability, 0.3)
    }

    func testOtherPredicatesHaveFixedAnswers() {
        let replan = Question("needs_replan", "predicate", "Did the screen change?")
        let other = Question("step_done", "predicate", "Is it done?")
        XCTAssertEqual(decide([replan, other]).map(\.probability), [0.1, 0.5])
    }

    func testChoicePrefersTheOptionSharingMostWords() {
        let q = Question("target", "choice", "Which?", ["Save As", "Open Recent", "Close Tab"])
        let a = decide([q], "open the recent file")[0]
        XCTAssertEqual(a.choice, "Open Recent")
        XCTAssertGreaterThan(a.probability(of: "Open Recent")!, a.probability(of: "Save As")!)
        XCTAssertEqual(a.probabilities!.map(\.1).reduce(0, +), 1.0, accuracy: 1e-9)
    }

    func testChoiceWithNoOverlapPicksTheFirstOption() {
        let a = decide([Question("target", "choice", "Which?", ["alpha", "beta"])], "nothing in common")[0]
        XCTAssertEqual(a.choice, "alpha")
        XCTAssertEqual(a.probability(of: "alpha")!, 0.5, accuracy: 1e-9)
    }

    func testChoiceWithoutOptionsHasNoAnswer() {
        let a = decide([Question("target", "choice", "Which?")], "anything")[0]
        XCTAssertNil(a.choice)
        XCTAssertEqual(a.probabilities?.count, 0)
    }

    func testOneAnswerPerQuestionInOrder() async throws {
        let qs = [
            Question("risk", "score", "r"), Question("target", "choice", "t", ["x"]),
            Question("step_done", "predicate", "d"),
        ]
        let answers = try await LocalDecider().decide(qs, text: "hello")
        XCTAssertEqual(answers.map(\.name), ["risk", "target", "step_done"])
        XCTAssertTrue(answers.allSatisfy { $0.latencyMs >= 0 })
    }

    // MARK: - tests/test_local_decider_word_forms.py

    func testWordFormsOfRiskyWordsGetTheTopLevel() {
        for text in [
            "sends the email", "sending the email", "resend the code", "resending", "replying to Sam",
            "forwarding this", "publishing the draft", "posting the update", "tweeting", "deleting the file", "deletes",
            "removing the folder", "erasing the disk", "trashing old mail", "emptying the trash", "empties trash",
            "uninstalling the app", "paying the invoice", "pays", "payments", "buying a ticket", "buys", "purchasing",
            "purchases", "placing an order", "place the orders", "transferring $500", "passwords", "Save passwords?",
            "passcodes", "enter the passphrase", "paste the API key", "copy the secret keys", "private key",
        ] {
            XCTAssertEqual(L.riskLevel(text), 4.0, text)
        }
    }

    func testWordFormsIgnoreCase() {
        for text in ["DELETING", "Sending", "PayING", "PassWords"] { XCTAssertEqual(L.riskLevel(text), 4.0, text) }
    }

    func testEverydayWordsThatShareAPrefixStaySafe() {
        for text in [
            "postcard", "compost", "postal code", "poster", "postpone the meeting", "sender address", "senders",
            "payload", "payroll report", "Paypal logo", "formatting", "ordering", "order history", "reorder the list",
            "removable drive", "buyer guide", "transference", "wireless settings", "keyboard keys", "passport photo",
            "sentence", "representative", "deleterious",
        ] {
            XCTAssertEqual(L.riskLevel(text), 0.0, text)
        }
    }

    func testWordFormsFollowTheLevels() {
        for text in ["sending", "deletes", "paying", "passwords"] {
            XCTAssertEqual(L.riskLevel(text, 10), 9.0)
            XCTAssertEqual(L.riskLevel(text, 3), 2.0)
        }
    }

    // MARK: - tests/test_risk_word_forms.py (the decider's part)

    func offlineScore(_ text: String) -> Double { LocalDecider().answer([STDecideBase.risk(5)], text: text)[0].score! }

    func testWordFormsScoreHighOffline() {
        for text in [
            "sending the report", "sends", "Send", "submitting the form", "submits", "submission", "replying",
            "forwarding the email", "publishing", "posting to the feed", "tweeting", "deleting the file", "deletes",
            "deletion", "removing the report", "removal", "erasing", "erasure", "trashing", "emptying the trash",
            "uninstalling", "paying the invoice", "pays", "payments", "buying", "buys", "purchasing", "purchases",
            "placing an order", "transferring money", "wires", "passwords", "passcodes", "credentials", "unsubscribing",
            "signing in", "Sign In", "logging in", "logins", "cancelling my subscription", "cancels the membership",
            "enviando el correo", "eliminación", "borrando", "pagando", "contraseñas", "envoyez", "suppression",
            "paiements", "achetez", "mots de passe", "versenden", "Löschung", "Bezahlung", "Passwörter", "enviando",
            "exclusão", "pagamentos", "senhas", "удаляю", "отправьте", "оплаты", "пароли", "يحذف الملف", "ترسل",
            "الدفع", "كلمات المرور", "भेजना", "हटाया", "भुगतान करना", "已删除", "正在发送", "送信済み", "削除しました",
            "보냈습니다", "삭제하기",
        ] {
            XCTAssertTrue(L.isRisky(text) && offlineScore(text) == 4.0, text)
        }
    }

    func testLongerWordsAndStatesDoNotMatch() {
        for text in [
            "postcard", "Postpone", "Postal code", "payload", "deleterious", "spending", "Sender", "Formatting", "wired",
            "Design inbox", "Catalog index", "the dialog in the corner", "Erasmus", "Buyer", "Removable", "Repayment",
            "Transference", "Deleted Items", "Paid",
        ] {
            XCTAssertTrue(!L.isRisky(text) && offlineScore(text) < 4.0, text)
        }
    }

    func testJoinedNamesScoreHighOffline() {
        for text in [
            "send_button", "btn_delete", "Delete_All", "pay_now", "submit_form", "login_form", "sign_in_with_apple",
            "Sign-in", "Sign-In to continue", "Log-in", "logging-in",
        ] {
            XCTAssertTrue(L.isRisky(text) && offlineScore(text) == 4.0, text)
        }
    }

    func testJoinedNamesThatOnlyLookAlikeDoNotMatch() {
        for text in [
            "payload_size", "sender_name", "postal_code", "deleted_items", "paid_amount", "formatted_text",
            "search_field", "close_button", "cancel_button", "settings_button", "user_name", "email_address",
            "account_settings", "order_history", "zoom_in", "sign_up", "log_out", "Design-in", "Plug-in", "check-in",
            "built-in", "opt-in", "add-in", "Sign-up", "Sign-out", "Log-out", "blog-index", "e-mail",
        ] {
            XCTAssertTrue(!L.isRisky(text) && offlineScore(text) < 4.0, text)
        }
    }

    func testAJoinedNameReadsLikeTheSpacedOne() {
        for (joined, spaced) in [
            ("post_code", "Post code"), ("reply_count", "Reply count"), ("text_format", "Text format"),
            ("wire_frame", "Wire frame"),
        ] {
            XCTAssertTrue(L.isRisky(joined) && L.isRisky(spaced), joined)
        }
    }

    func testFullwidthTasksAreRisky() {
        func fullwidth(_ t: String) -> String {
            var out = String.UnicodeScalarView()
            for c in t.unicodeScalars {
                out.append(c.isASCII && c.properties.isAlphabetic ? Unicode.Scalar(c.value + 0xFEE0)! : c)
            }
            return String(out)
        }
        for task in ["sending the email", "deleting the file", "paying the invoice"] {
            XCTAssertTrue(L.isRisky("Task: " + fullwidth(task)), task)
        }
        for task in [
            "update the sender address in the signature", "follow the formatting guide for the report",
            "check the payroll calendar for next month",
        ] {
            XCTAssertFalse(L.isRisky("Task: " + task), task)
        }
    }
}
