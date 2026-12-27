import XCTest
@testable import AgentKit

/// Which windows' pictures stay on the Mac when commands run on Murmur Cloud.
final class CloudPictureTests: XCTestCase {
    private func kept(_ app: String = "Google Chrome", _ title: String = "", _ address: String? = nil, _ text: String?) -> Bool {
        CloudPrivacy.keepsPicture(app: app, title: title, address: address, text: text) != nil
    }

    func testMoneyIdentityAndSecretsStay() {
        XCTAssertTrue(kept("Google Chrome", "Welcome", "https://netbanking.hdfcbank.com/home", "Welcome back"))
        XCTAssertTrue(kept("HDFC Bank", "Accounts", nil, "Savings"))
        XCTAssertTrue(kept("1Password", "Vault", nil, "Logins"))
        XCTAssertTrue(kept("Google Chrome", "Pay", "https://www.paypal.com/myaccount", "Send"))
        XCTAssertTrue(kept("Preview", "scan.png", nil, "Income Tax Department ABCDE1234F"))
        XCTAssertTrue(kept("Notes", "wifi", nil, "Password: hunter2xyz"))
        XCTAssertTrue(kept("Notes", "card", nil, "4111 1111 1111 1111"))
    }

    /// Far down a full screen, past where the reading with positions stops.
    func testASecretAnywhereOnItCounts() {
        XCTAssertTrue(kept("Notes", "long", nil, String(repeating: "ordinary words here\n", count: 400) + "Password: hunter2xyz"))
    }

    func testOneThatCannotBeCheckedStays() { XCTAssertTrue(kept("Figma", "Board", nil, nil)) }

    func testAnOrdinaryWindowMayGo() {
        XCTAssertFalse(kept("Google Chrome", "Join us | Example", "https://jobs.example.com/apply", "First name\nLast name\nUpload"))
        XCTAssertFalse(kept("Figma", "Homepage", nil, "Frame 1"))
    }
}
