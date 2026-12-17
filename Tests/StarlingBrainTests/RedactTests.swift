// Tests for Redact.swift, the port of starling/redact.py (Starling @ e369e3e, MIT): the recorded fixture
// (docs/starling-port/recorders/redact.py) and the Python's own tests (tests/test_redact.py, test_model_errors.py).

import Foundation
import XCTest
@testable import StarlingBrain

final class RedactTests: XCTestCase {
    override func tearDown() {
        STRedact.environment = { ProcessInfo.processInfo.environment }
        STRedact.resetRememberedEnvs()
    }

    func use(_ env: [String: String], remember: [String] = []) {
        STRedact.environment = { env }
        STRedact.resetRememberedEnvs()
        for n in remember { STRedact.rememberEnv(n) }
    }

    func testFixture() throws {
        let f = try FoundationsFixtures.load("redact")
        XCTAssertEqual(f["mark"]?.string, STRedact.mark)
        XCTAssertEqual(f["max_scan"]?.int, STRedact.maxScan)
        var n = 0
        for c in f["cases"]!.array! {
            use(FoundationsFixtures.env(c["env"]), remember: FoundationsFixtures.strings(c["remember"]))
            let args = c["args"]!.array!
            let fn = c["fn"]!.string!
            switch fn {
            case "redact":
                XCTAssertEqual(STRedact.redact(args[0].string!, extra: FoundationsFixtures.strings(args[1])),
                               c["out"]!.string!, FoundationsFixtures.label(c))
            case "scrub_long_tokens":
                XCTAssertEqual(STRedact.scrubLongTokens(args[0].string!), c["out"]!.string!, FoundationsFixtures.label(c))
            case "redact_provider_text":
                XCTAssertEqual(STRedact.redactProviderText(args[0].string!, extra: FoundationsFixtures.strings(args[1])),
                               c["out"]!.string!, FoundationsFixtures.label(c))
            case "configured_secrets":
                XCTAssertEqual(Set(STRedact.configuredSecrets()), Set(FoundationsFixtures.strings(c["out"])))
                XCTAssertEqual(STRedact.configuredSecrets().map(STPy.len),
                               FoundationsFixtures.strings(c["out"]).map(STPy.len))
            case "proxy_passwords":
                XCTAssertEqual(STRedact.proxyPasswords(), FoundationsFixtures.strings(c["out"]), FoundationsFixtures.label(c))
            default:
                XCTFail("unknown case \(fn)")
            }
            n += 1
        }
        XCTAssertGreaterThan(n, 300)
        for c in f["error_text"]!.array! {
            use(FoundationsFixtures.env(c["env"]))
            let out = STRedact.errorText(name: c["name"]!.string!, detail: c["detail"]!.string!, host: c["host"]?.string,
                                         limit: c["limit"]!.int!)
            XCTAssertEqual(out, c["out"]!.string!, FoundationsFixtures.label(c))
        }
    }

    // tests/test_redact.py

    let orKey = "sk-or-v1-" + String(repeating: "0a", count: 16)
    let oddKey = "zz9plural-z-alpha-synthetic-777"

    func testRedactShapesAndCustomKeyEnv() {
        use(["MY_CLAUDE": "plain-value-without-shape-42"])
        let cfg = Config()
        cfg.setKeyEnv("anthropic", "MY_CLAUDE")
        let body = STPy.jsonDumps(["api_key": .string(String(repeating: "ab", count: 6)),
                                   "note": .string("plain-value-without-shape-42 " + "sk-ant-api03-" + "aaaaaaaa")])
        let out = STRedact.redact(body)
        XCTAssertFalse(out.contains(String(repeating: "ab", count: 6)))
        XCTAssertFalse(out.contains("plain-value-without-shape-42"))
        XCTAssertFalse(out.contains("sk-ant"))
        XCTAssertTrue(out.contains("\"note\""))
        XCTAssertEqual(STRedact.redact("model not found (404), retry later"), "model not found (404), retry later")
        XCTAssertEqual(STRedact.redact("Bearer"), "Bearer")
    }

    func testAuthorizationOtherSchemesScrubTheTokenNotTheScheme() {
        use([:])
        let token = "abcdef" + "1234567890" + "secret"
        for scheme in ["ApiKey", "Token", "OAuth", "Digest"] {
            let out = STRedact.redact("upstream said Authorization: \(scheme) \(token) (401)")
            XCTAssertFalse(out.contains(token))
            XCTAssertTrue(out.contains("\(scheme) \(STRedact.mark)"))
        }
    }

    func testJWTIsScrubbed() {
        use([:])
        let jwt = ["eyJ" + "hbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9", "eyJ" + "zdWIiOiJ0ZXN0LXN1YmplY3QifQ",
                   "dGVzdHNpZ25hdHVyZWR1bW15"].joined(separator: ".")
        let out = STRedact.redact("token rejected: \(jwt) retry later")
        XCTAssertFalse(out.contains(jwt))
        XCTAssertTrue(out.contains("token rejected:") && out.contains("retry later"))
    }

    func testLongestExtraSecretWinsOverItsPrefix() {
        use([:])
        let long = "secret" + "1234567890"
        let out = STRedact.redact("a \(long) b", extra: [STPy.slice(long, 0, 9), long])
        XCTAssertEqual(out, "a \(STRedact.mark) b")
    }

    func testUnknownAuthorizationSchemeNeverLeavesItsToken() {
        use([:])
        let token = "abcdef" + "1234567890" + "secret"
        for scheme in ["CustomScheme", "Foo", "x"] {
            let out = STRedact.redact("upstream said Authorization: \(scheme) \(token) (401)")
            XCTAssertFalse(out.contains(token))
            XCTAssertTrue(out.contains(STRedact.mark))
        }
    }

    func testURLCredentialsAreScrubbedWhateverThePasswordHolds() {
        use([:])
        let pass = ["synthetic", "proxy", "pass"].joined(separator: "-")
        let cases = [
            ("InvalidProxy: socks5h://user:ab/\(pass)@127.0.0.1:9", "socks5h://[redacted]@127.0.0.1:9"),
            ("cannot connect to http://u:p@ss/\(pass)@proxy.example:3128 now", "http://[redacted]@proxy.example:3128 now"),
            ("https://api.example/v1/models is fine", "https://api.example/v1/models is fine"),
        ]
        for (text, kept) in cases {
            let out = STRedact.redact(text)
            XCTAssertTrue(out.contains(kept), out)
            XCTAssertFalse(out.contains(pass))
        }
    }

    func testProxyPasswordsInUseAreScrubbedAnywhere() {
        let raw = "synthetic/proxy-pass", encoded = "synthetic%2Fproxy-pass"
        use(["SOCKS_PROXY": "socks5://user:" + encoded + "@127.0.0.1:9"])
        let out = STRedact.redact("auth failed: \(raw) and \(encoded)")
        XCTAssertFalse(out.contains("proxy-pass"))
        XCTAssertEqual(out.components(separatedBy: STRedact.mark).count - 1, 2)
    }

    func testRedactStaysFastOnLongTextWithoutSpaces() {
        use([:])
        for unit in ["http://a/", "://", "a@", "http://u:p@h/"] {
            let text = String(repeating: unit, count: 200_000 / unit.count)
            let start = Date()
            let out = STRedact.redact(text)
            // The Python allows 0.2 s; a debug build gets more room, the point is that it stays linear.
            XCTAssertLessThan(Date().timeIntervalSince(start), 5.0, unit)
            XCTAssertLessThanOrEqual(STPy.len(out), STPy.len(text))
        }
    }

    func testRedactScansOnlyTheFirst64KB() {
        use([:])
        let out = STRedact.redact(String(repeating: "x", count: STRedact.maxScan) + "tail")
        XCTAssertEqual(STPy.len(out), STRedact.maxScan)
        XCTAssertFalse(out.contains("tail"))
    }

    // tests/test_model_errors.py

    struct NamedError: STPyError {
        var pyTypeName: String
        var pyMessage: String
        var requestHost: String?
    }

    func testErrorTextNamesTheHostAndHidesUrls() {
        use([:])
        XCTAssertEqual(STRedact.errorText(NamedError(pyTypeName: "ConnectError", pyMessage: "All connection attempts failed",
                                                     requestHost: "api.example.com")),
                       "ConnectError: All connection attempts failed (api.example.com)")
        XCTAssertEqual(STRedact.errorText(NamedError(pyTypeName: "ReadTimeout", pyMessage: "", requestHost: "api.example.com")),
                       "ReadTimeout (api.example.com)")
        let text = STRedact.errorText(NamedError(
            pyTypeName: "RuntimeError", pyMessage: "failed for url 'https://user:pw@api.example.com/v1/x?key=abc'\nmore"))
        XCTAssertEqual(text, "RuntimeError: failed for url 'https://api.example.com/…' more")
        XCTAssertEqual(STRedact.errorText(NamedError(pyTypeName: "ProviderError", pyMessage: "HTTP 500 from api.example.com")),
                       "HTTP 500 from api.example.com")
    }

    func testErrorTextScrubsBeforeCutting() {
        let fakeKey = "sk-" + "synthetic" + String(repeating: "x", count: 20)
        use(["OPENAI_API_KEY": fakeKey])
        let text = STRedact.errorText(NamedError(pyTypeName: "RuntimeError",
                                                 pyMessage: "401 " + String(repeating: "x", count: 280) + fakeKey))
        XCTAssertFalse(text.contains("synthetic"))
        XCTAssertFalse(text.contains(STPy.slice(fakeKey, 0, 8)))
        XCTAssertLessThanOrEqual(STPy.len(text), 300)
    }

    func testErrorTextOfAJSONError() {
        use([:])
        XCTAssertThrowsError(try STPy.jsonLoads("{")) { e in
            XCTAssertEqual(STRedact.errorText(e),
                           "JSONDecodeError: the reply was not valid JSON (Expecting property name enclosed in double quotes: line 1 column 2 (char 1))")
        }
    }
}
