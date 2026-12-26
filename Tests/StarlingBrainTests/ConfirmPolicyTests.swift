// Murmur's confirmation policy (STConfirmPolicy): with "payments_deletions" only payments and purchases, deletions,
// and account or security changes stop to ask. Sending, posting, submitting, clicks, typing and opening apps go ahead.
// Quit and close shortcuts still ask; deny rules still deny; "all" is Starling's behaviour, unchanged.

import Foundation
import XCTest
@testable import StarlingBrain

final class ConfirmPolicyTests: XCTestCase {
    typealias F = GateFixtures

    func parse(_ line: String) -> Command {
        guard let c = STCommands.parseLine(line)?.command else {
            XCTFail("\(line) does not parse")
            return Command("wait", STPyDict(), line)
        }
        return c
    }

    /// A gate whose decider calls everything risky (as the offline check does inside a "send …" task).
    func gate(_ policy: String) -> SafetyGate {
        let g = try! SafetyGate(ScriptDecider.score(1.0), threshold: 0.6, timeoutS: 2.5, mode: "mutating", live: false,
                                confirmations: true, platform: "macos", fastPath: false)
        g.confirmPolicy = policy
        return g
    }

    func verdict(_ g: SafetyGate, _ line: String, _ context: String = "", under: String = "") -> Verdict {
        let c = parse(line)
        return F.run { g.orderedVerdict(c, await g.assess(c, nil, context, under: under)) }
    }

    let only = STConfirmPolicy.paymentsAndDeletions

    func testSendingPostingClicksAndTypingGoAhead() {
        let g = gate(only)
        XCTAssertEqual(verdict(g, "click 40 60", "send a message to Aachal", under: "AXButton \"Send\"").action, "allow")
        XCTAssertEqual(verdict(g, "click 40 60", "post my update on LinkedIn", under: "AXButton \"Post\"").action, "allow")
        XCTAssertEqual(verdict(g, "type \"haan\"", "reply haan to Aachal").action, "allow")
        XCTAssertEqual(verdict(g, "press return", "send a message to Aachal", under: "AXTextArea \"Message\"").action,
                       "allow")
        // A pixel click in a messaging task: the task's words decide, and sending is no longer one that asks.
        XCTAssertEqual(verdict(g, "click 40 60", "send a message to Aachal").action, "allow")
    }

    func testPaymentsDeletionsAndAccountChangesStillAsk() {
        let g = gate(only)
        XCTAssertEqual(verdict(g, "click 40 60", "", under: "AXButton \"Pay ₹499\"").action, "confirm")
        XCTAssertEqual(verdict(g, "click 40 60", "", under: "AXButton \"Place order\"").action, "confirm")
        XCTAssertEqual(verdict(g, "click 40 60", "", under: "AXButton \"Delete chat\"").action, "confirm")
        XCTAssertEqual(verdict(g, "click 40 60", "", under: "AXButton \"Change password\"").action, "confirm")
        XCTAssertEqual(verdict(g, "press cmd+delete").action, "confirm")
        // A Murmur request to pay or delete (an app line's words) still asks.
        XCTAssertTrue(STConfirmPolicy.asks(only, "murmur \"pay the electricity bill\"", reason: "the request may send, delete, pay or sign in"))
        // A send button inside a payment flow is a payment.
        XCTAssertEqual(verdict(g, "click 40 60", "", under: "AXButton \"Send money\"").action, "confirm")
    }

    func testQuitCloseAndDenyRulesAreUntouched() {
        let g = gate(only)
        XCTAssertEqual(verdict(g, "press cmd+q").action, "confirm")
        XCTAssertEqual(verdict(g, "type \"rm -rf ~\\n\"").action, "deny")
    }

    func testAllIsStarlingsBehaviour() {
        let g = gate(STConfirmPolicy.all)
        XCTAssertEqual(verdict(g, "click 40 60", "send a message to Aachal", under: "AXButton \"Send\"").action, "confirm")
        XCTAssertEqual(verdict(g, "press cmd+delete").action, "confirm")
    }

    func testLiveAsksNothingButDenyRulesStillRefuse() {
        let g = gate(STConfirmPolicy.never)
        XCTAssertEqual(verdict(g, "click 40 60", "", under: "AXButton \"Pay ₹499\"").action, "allow")
        XCTAssertEqual(verdict(g, "click 40 60", "", under: "AXButton \"Delete chat\"").action, "allow")
        XCTAssertEqual(verdict(g, "press cmd+delete").action, "allow")
        XCTAssertEqual(verdict(g, "press cmd+q").action, "allow")
        XCTAssertEqual(verdict(g, "type \"rm -rf ~\\n\"").action, "deny")
    }

    func testLiveStillAsksBeforeWhatCantBeTakenBack() {
        let g = gate(STConfirmPolicy.liveRisky)
        XCTAssertEqual(verdict(g, "click 40 60", "", under: "AXButton \"Pay ₹499\"").action, "confirm")
        XCTAssertEqual(verdict(g, "click 40 60", "", under: "AXButton \"Delete chat\"").action, "confirm")
        XCTAssertEqual(verdict(g, "press cmd+delete").action, "confirm")
        // Everything else goes ahead as Live always did: sending, clicks, typing, quitting, closing.
        XCTAssertEqual(verdict(g, "click 40 60", "send a message to Aachal", under: "AXButton \"Send\"").action, "allow")
        XCTAssertEqual(verdict(g, "click 40 60", "", under: "AXButton \"Remove filter\"").action, "allow")
        XCTAssertEqual(verdict(g, "press cmd+q").action, "allow")
        XCTAssertEqual(verdict(g, "press cmd+w").action, "allow")
        XCTAssertEqual(verdict(g, "type \"rm -rf ~\\n\"").action, "deny")
        // Words you dictate aren't the action: typing "pay" pays nothing.
        XCTAssertEqual(verdict(g, "type \"I'll pay you back tomorrow, delete my last message\"").action, "allow")
        // What the action is decides, not a reason that fits half of what's said aloud.
        XCTAssertFalse(STConfirmPolicy.asks(STConfirmPolicy.liveRisky, "murmur \"reply to Priya that I'm late\"",
                                            reason: "the request may send, delete, pay or sign in"))
        XCTAssertTrue(STConfirmPolicy.asks(STConfirmPolicy.liveRisky, "murmur \"pay the electricity bill\"",
                                           reason: "the request may send, delete, pay or sign in"))
        XCTAssertTrue(STConfirmPolicy.asks(STConfirmPolicy.liveRisky, "click \"Change password\"", reason: ""))
        XCTAssertFalse(STConfirmPolicy.asks(STConfirmPolicy.liveRisky, "click \"Reset zoom\"", reason: ""))
        XCTAssertTrue(STConfirmPolicy.asks(STConfirmPolicy.liveRisky, "click \"Move to Bin\"", reason: ""))
        XCTAssertTrue(STConfirmPolicy.asks(STConfirmPolicy.liveRisky, "type \"rm -rf build\"", reason: ""))
    }

    func testTheWordsAreWholeWords() {
        XCTAssertFalse(STConfirmPolicy.asks(only, "click Open WhatsApp", reason: "risk 1.00 >= 0.6"))
        XCTAssertFalse(STConfirmPolicy.asks(only, "type \"display brightness\"", reason: ""))
        XCTAssertTrue(STConfirmPolicy.asks(only, "click \"Buy now\"", reason: ""))
        XCTAssertTrue(STConfirmPolicy.asks(only, "murmur \"delete my old screenshots\"", reason: ""))
        XCTAssertTrue(STConfirmPolicy.asks(STConfirmPolicy.all, "anything", reason: ""))
    }
}
