// Tests for OpenLinks.swift (starling/open_links.py, Starling @ e369e3e, MIT) and the urllib/ipaddress parts of
// PyCompat.swift it stands on, against foundations-rust's recorded fixture (docs/starling-port/recorders/open_links.py),
// plus tests/test_open_links.py's cases.

import Foundation
import XCTest
@testable import StarlingBrain

final class OpenLinksTests: XCTestCase {
    func testFixture() throws {
        let f = try FoundationsFixtures.load("open_links")
        XCTAssertEqual(f["refused"]?.string, STOpenLinks.refused)
        XCTAssertEqual(f["invalid"]?.string, STOpenLinks.invalid)
        for c in f["links"]!.array! {
            let name = c["name"]!.string!
            XCTAssertEqual(STOpenLinks.instantLink(name), c["instant_link"]?.string, "instant_link \(STPy.repr(name))")
            XCTAssertEqual(STOpenLinks.linkError(name), c["link_error"]?.string, "link_error \(STPy.repr(name))")
        }
        for c in f["urlsplit"]!.array! {
            let url = c["url"]!.string!
            let label = "urlsplit \(STPy.repr(url))"
            do {
                let p = try STPy.urlsplit(url)
                XCTAssertNil(c["error"], label)
                XCTAssertEqual([p.scheme, p.netloc, p.path, p.query, p.fragment], FoundationsFixtures.strings(c["parts"]), label)
                XCTAssertEqual(p.username, c["username"]?.string, label)
                XCTAssertEqual(p.password, c["password"]?.string, label)
                XCTAssertEqual(p.hostname, c["hostname"]?.string, label)
                do {
                    let port = try p.port()
                    XCTAssertNil(c["port_error"], label)
                    XCTAssertEqual(port, c["port"]?.int, label)
                } catch {
                    XCTAssertEqual("\(error)", c["port_error"]?.string, label)
                }
            } catch {
                XCTAssertEqual("\(error)", c["error"]?.string, label)
            }
        }
        for c in f["ip_address"]!.array! {
            let addr = c["addr"]!.string!
            do {
                let ip = try STPy.ipAddress(addr)
                XCTAssertNil(c["error"], addr)
                XCTAssertEqual(ip.isLoopback, c["is_loopback"]?.bool, addr)
                switch ip {
                case .v4(let v):
                    XCTAssertEqual(c["version"]?.int, 4, addr)
                    XCTAssertEqual(String(v, radix: 16), c["int"]?.string, addr)
                case .v6(let hi, let lo, let scope):
                    XCTAssertEqual(c["version"]?.int, 6, addr)
                    let text = hi == 0 ? String(lo, radix: 16) : String(hi, radix: 16) + {
                        let l = String(lo, radix: 16)
                        return String(repeating: "0", count: 16 - l.count) + l
                    }()
                    XCTAssertEqual(text, c["int"]?.string, addr)
                    XCTAssertEqual(scope, c["scope_id"]?.string, addr)
                }
                if let m = ip.ipv4Mapped, case .v4(let v) = m {
                    XCTAssertEqual(String(v, radix: 16), c["ipv4_mapped"]?.string, addr)
                } else {
                    XCTAssertTrue(c["ipv4_mapped"]?.isNull ?? true, addr)
                }
            } catch {
                XCTAssertNotNil(c["error"], addr)
            }
        }
        for c in f["unquote"]!.array! {
            XCTAssertTrue(STPy.eq(STPy.unquote(c.array![0].string!), c.array![1].string!), "\(c)")
        }
    }

    // tests/test_open_links.py

    func testWebAddressesAndAppNames() {
        XCTAssertEqual(STOpenLinks.instantLink("example.com"), "https://example.com")
        XCTAssertEqual(STOpenLinks.instantLink("example.com/path?q=1"), "https://example.com/path?q=1")
        XCTAssertEqual(STOpenLinks.instantLink("https://example.com"), "https://example.com")
        XCTAssertNil(STOpenLinks.instantLink("Notes.app"))
        XCTAssertNil(STOpenLinks.instantLink("com.apple.Safari"))
        XCTAssertNil(STOpenLinks.instantLink("Safari"))
        XCTAssertNil(STOpenLinks.instantLink("/Users/me/x.com"))
        XCTAssertEqual(STOpenLinks.instantLink("javascript:alert(1)"), "javascript:alert(1)")
    }

    func testLinkErrors() {
        XCTAssertNil(STOpenLinks.linkError("Safari"))
        XCTAssertNil(STOpenLinks.linkError("https://example.com/a%20b"))
        XCTAssertNil(STOpenLinks.linkError("mailto:someone@example.com?subject=Hi&body=There"))
        XCTAssertEqual(STOpenLinks.linkError("javascript:alert(1)"), STOpenLinks.refused)
        XCTAssertEqual(STOpenLinks.linkError("file:///etc/passwd"), STOpenLinks.refused)
        XCTAssertEqual(STOpenLinks.linkError("https://example.com/a b"), STOpenLinks.invalid)
        XCTAssertEqual(STOpenLinks.linkError("https://user@example.com/"), STOpenLinks.invalid)
        XCTAssertEqual(STOpenLinks.linkError("https://example.com:0/"), STOpenLinks.invalid)
        XCTAssertEqual(STOpenLinks.linkError("https://example.com:/"), STOpenLinks.invalid)
        XCTAssertEqual(STOpenLinks.linkError("mailto:a@b.c?cc=x"), STOpenLinks.invalid)
        XCTAssertEqual(STOpenLinks.linkError("mailto://a@b.c"), STOpenLinks.invalid)
        XCTAssertEqual(STOpenLinks.linkError("https://example.com/%zz"), STOpenLinks.invalid)
    }
}
