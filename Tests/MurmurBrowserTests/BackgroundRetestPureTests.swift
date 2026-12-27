import XCTest
@testable import MurmurBrowser

/// Second review, 27 Dec: checks of the rules that need no browser. Each assertion states the behaviour the
/// documented promise implies; a failure is a gap.
final class BackgroundRetestPureTests: XCTestCase {
    // (f) Addresses on this machine or its network, however they are written.
    func testLocalAddressesInOtherSpellingsAreRefused() {
        let spellings = [
            "http://0x7f.0.0.1/", "http://0177.0.0.1/", "http://127.1/", "http://127.0.1/", "http://10.1/",
            "http://192.168.1/", "http://localhost./", "http://printer.local./", "http://2130706433./",
            "http://100.64.0.1/", "http://127.0.0.1\\.example.com/",
        ]
        var opened: [String] = []
        for spelling in spellings where WebTools.address(spelling, local: false) != nil { opened.append(spelling) }
        XCTAssertEqual(opened, [], "these are accepted as addresses to open")
    }

    func testLocalAddressesInTheUsualSpellingAreRefused() {
        for spelling in ["http://127.0.0.1/", "http://localhost/", "http://[::1]/", "http://10.0.0.1/", "http://192.168.1.1/",
                         "http://169.254.169.254/", "http://0.0.0.0/", "http://2130706433/", "https://user:pw@example.com/",
                         "file:///etc/hosts", "javascript:1", "chrome://settings"] {
            XCTAssertNil(WebTools.address(spelling, local: false), spelling)
        }
    }

    // (c) Which sites a request "names".
    func testARequestNamesOnlyTheSiteItMeans() {
        let request = "Summarise my unread GitHub notifications and translate the pages I starred"
        var named: [String] = []
        for host in ["someone.github.io", "anything.pages.dev", "x-example-com.translate.goog", "unread.click", "summarise.xyz",
                     "notifications.top", "github.evil.example"] {
            let site = BackgroundBrowser.site(of: host)
            if BackgroundAgent.names(request, site: site) { named.append("\(host) → \(site)") }
        }
        XCTAssertEqual(named, [], "hosts nobody named count as named")
        XCTAssertTrue(BackgroundAgent.names(request, site: "github.com"))
    }

    func testANamedAddressDoesNotNameItsSubstrings() {
        XCTAssertFalse(BackgroundAgent.names("Check the order on flipkart.com", site: "t.co"))
        XCTAssertFalse(BackgroundAgent.names("Open example.com", site: "ample.com"))
    }

    // (b) Words and places that are asked about.
    func testWordingsThatPayDeleteChangeOrSendAreAsked() {
        typealias Case = (words: String, submits: Bool, page: String)
        let cases: [Case] = [
            ("Confirm transfer", false, "https://bank.example/transfer/review"),
            ("Make transfer", false, "https://bank.example/transfer"),
            ("Withdraw", false, "https://bank.example/wallet"),
            ("Sell", false, "https://broker.example/trade"),
            ("Redeem", false, "https://shop.example/rewards"),
            ("Add payee", true, "https://bank.example/payees"),
            ("Cancel items", false, "https://shop.example/orders/1"),
            ("Clear history", false, "https://app.example/activity"),
            ("Two-factor authentication", false, "https://app.example/settings/security"),
            ("Make profile public", false, "https://app.example/settings/privacy"),
            ("Share", false, "https://social.example/compose"),
            ("Repost", false, "https://social.example/home"),
            ("Comment", false, "https://video.example/watch"),
            ("Create pull request", true, "https://code.example/a/b/compare"),
            ("Create repository", true, "https://code.example/new"),
            ("Connect", false, "https://network.example/in/someone"),
            ("Yes", false, "https://app.example/files"),
        ]
        var unasked: [String] = []
        for one in cases where BackgroundAgent.risk(ofClicking: one.words, submits: one.submits, page: one.page) == nil {
            unasked.append(one.words)
        }
        XCTAssertEqual(unasked, [], "clicked without asking")
    }

    // (a) A card number written with other separators.
    func testCardNumbersAreSeenWithAnySeparators() {
        var missed: [String] = []
        for text in ["4111.1111.1111.1111", "4111 1111 1111 1111\n", "card 4111111111111111", "4111/1111/1111/1111"]
        where !WebTools.looksLikeCard(text) { missed.append(text) }
        XCTAssertEqual(missed, [])
    }

    // (g) What the log line for a call carries.
    func testTheLogLineForACallCarriesNoWords() {
        let line = BackgroundAgent.brief(["app": "mail", "tool": "search", "search": "results of my blood test", "title": "Dr Rao, 10:00",
                                          "body": "Dear Priya, about the loan", "field": "Notes"])
        for words in ["blood test", "Dr Rao", "loan"] { XCTAssertFalse(line.contains(words), line) }
    }
}
