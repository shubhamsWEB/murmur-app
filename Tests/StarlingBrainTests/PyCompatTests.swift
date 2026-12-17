// Tests for PyCompat.swift (Python's own rules that the Swift port of Starling's brain (MIT) relies on), against the
// fixture recorded from Python 3.13 (docs/starling-port/recorders/pycompat_swift.py).

import Foundation
import XCTest
@testable import StarlingBrain

final class PyCompatTests: XCTestCase {
    func strs(_ v: STPyJSON) -> [String] { FoundationsFixtures.strings(v) }

    func num(_ v: STPyJSON) -> Double {
        if let s = v.string { return s == "inf" ? .infinity : s == "-inf" ? -.infinity : .nan }
        return v.number!
    }

    func testFixture() throws {
        let f = try FoundationsFixtures.load("pycompat_swift")
        var counts: [String: Int] = [:]
        for c in f["cases"]!.array! {
            let fn = c["fn"]!.string!, a = c["args"]!.array!, out = c["out"]!
            let label = FoundationsFixtures.label(c)
            counts[fn, default: 0] += 1
            let s0 = a.first?.string ?? ""
            switch fn {
            case "len": XCTAssertEqual(STPy.len(s0), out.int!, label)
            case "strip": XCTAssertEqual(STPy.strip(s0), out.string!, label)
            case "lstrip": XCTAssertEqual(STPy.lstrip(s0), out.string!, label)
            case "rstrip": XCTAssertEqual(STPy.rstrip(s0), out.string!, label)
            case "split": XCTAssertEqual(STPy.split(s0), strs(out), label)
            case "split_max1": XCTAssertEqual(STPy.split(s0, maxsplit: 1), strs(out), label)
            case "lower": XCTAssertTrue(STPy.eq(STPy.lower(s0), out.string!), label)
            case "repr": XCTAssertTrue(STPy.eq(STPy.repr(s0), out.string!), label)
            case "isprintable": XCTAssertEqual(STPy.isPrintable(s0), out.bool!, label)
            case "isspace": XCTAssertEqual(STPy.isSpace(s0), out.bool!, label)
            case "isdecimal": XCTAssertEqual(STPy.isDecimal(s0), out.bool!, label)
            case "isdigit": XCTAssertEqual(STPy.isDigit(s0), out.bool!, label)
            case "isalpha": XCTAssertEqual(STPy.isAlpha(s0), out.bool!, label)
            case "isalnum": XCTAssertEqual(STPy.isAlnum(s0), out.bool!, label)
            case "isascii": XCTAssertEqual(STPy.isAscii(s0), out.bool!, label)
            case "slice": XCTAssertTrue(STPy.eq(STPy.slice(s0, a[1].int, a[2].int), out.string!), label)
            case "strip_chars": XCTAssertTrue(STPy.eq(STPy.strip(s0, a[1].string!), out.string!), label)
            case "split_sep": XCTAssertEqual(STPy.split(s0, a[1].string!), strs(out), label)
            case "partition":
                let p = STPy.partition(s0, a[1].string!)
                XCTAssertEqual([p.0, p.1, p.2], strs(out), label)
            case "rpartition":
                let p = STPy.rpartition(s0, a[1].string!)
                XCTAssertEqual([p.0, p.1, p.2], strs(out), label)
            case "find": XCTAssertEqual(STPy.find(s0, a[1].string!), out.int!, label)
            case "rfind": XCTAssertEqual(STPy.rfind(s0, a[1].string!), out.int!, label)
            case "replace": XCTAssertTrue(STPy.eq(STPy.replace(s0, a[1].string!, a[2].string!), out.string!), label)
            case "contains": XCTAssertEqual(STPy.contains(s0, a[1].string!), out.bool!, label)
            case "startswith": XCTAssertEqual(STPy.startsWith(s0, a[1].string!), out.bool!, label)
            case "endswith": XCTAssertEqual(STPy.endsWith(s0, a[1].string!), out.bool!, label)
            case "classes":
                let c = Unicode.Scalar(UInt32(a[0].int!))!
                let o = out.array!
                XCTAssertEqual([STPy.isPrintable(c), STPy.isSpace(c), STPy.isDecimal(c), STPy.isDigit(c),
                                STPy.isNumeric(c), STPy.isAlpha(c), STPy.isUpper(c), STPy.isLower(c), STPy.isAlnum(c)],
                               o[0..<9].map { $0.bool! }, label)
                XCTAssertTrue(STPy.eq(STPy.lower(String(c)), o[9].string!), label)
            case "repr_float": XCTAssertEqual(STPy.repr(num(a[0])), out.string!, label)
            case "fixed": XCTAssertEqual(STPy.formatFixed(num(a[0]), a[1].int!), out.string!, label)
            case "g": XCTAssertEqual(STPy.formatG(num(a[0])), out.string!, label)
            case "round":
                if let v = out.int { XCTAssertEqual(STPy.round(num(a[0])), Double(v), label) }
            case "round_n":
                let r = STPy.round(num(a[0]), a[1].int!)
                XCTAssertEqual(r, out.number!, label)
                XCTAssertEqual(r.sign, out.number!.sign, label)
            case "percent2": XCTAssertEqual(STPy.formatPercent(num(a[0]), 2), out.string!, label)
            case "int":
                let p = STPy.parseInt(s0)
                if out.isNull {
                    XCTAssertNil(p, label)
                } else if let v = out.int {
                    XCTAssertEqual(p, STPy.ParsedInt(value: v, overflow: false), label)
                } else {
                    XCTAssertEqual(p?.overflow, true, label)
                }
            case "float":
                let v = STPy.float(s0)
                if out.isNull {
                    XCTAssertNil(v, label)
                } else if let s = out.string {
                    XCTAssertEqual(v.map(STPy.repr), s, label)
                } else {
                    XCTAssertEqual(v, out.number!, label)
                }
            case "json_loads":
                // Known differences: a lone surrogate (Python keeps it; a Swift String cannot hold one, so U+FFFD) and an
                // integer beyond 64 bits (Python keeps it exact; here the nearest float).
                if ["\"\\ud800\"", "\"\\ud83d\\u0041\"", "123456789012345678901234567890"].contains(s0) { continue }
                do {
                    let v = try STPy.jsonLoads(s0)
                    XCTAssertEqual(STPy.jsonDumps(v), out["ok"]?.string, label)
                } catch let e as STPyJSONError {
                    XCTAssertEqual(e.description, out["error"]?.string, label)
                }
            case "json_dumps":
                XCTAssertEqual(STPy.jsonDumps(try STPy.jsonLoads(s0)), out.string!, label)
            case "json_dumps_noascii_indent2":
                XCTAssertEqual(STPy.jsonDumps(try STPy.jsonLoads(s0), ensureAscii: false, indent: 2), out.string!, label)
            case "json_dumps_sorted":
                XCTAssertEqual(STPy.jsonDumps(try STPy.jsonLoads(s0), sortKeys: true), out.string!, label)
            case "urlsplit":
                do {
                    let p = try STPy.urlsplit(s0)
                    XCTAssertNil(out["error"], label)
                    XCTAssertEqual([p.scheme, p.netloc, p.path, p.query, p.fragment],
                                   ["scheme", "netloc", "path", "query", "fragment"].map { out[$0]!.string! }, label)
                    XCTAssertEqual(p.username, out["username"]?.string, label)
                    XCTAssertEqual(p.password, out["password"]?.string, label)
                    XCTAssertEqual(p.hostname, out["hostname"]?.string, label)
                    do {
                        let port = try p.port()
                        XCTAssertNil(out["port_error"], label)
                        XCTAssertEqual(port, out["port"]?.int, label)
                    } catch {
                        XCTAssertEqual("\(error)", out["port_error"]?.string, label)
                    }
                } catch {
                    XCTAssertEqual("\(error)", out["error"]?.string, label)
                }
            case "unquote": XCTAssertTrue(STPy.eq(STPy.unquote(s0), out.string!), label)
            case "ip":
                do {
                    let ip = try STPy.ipAddress(s0)
                    XCTAssertNil(out["error"], label)
                    XCTAssertEqual(ip.isLoopback, out["loopback"]!.bool!, label)
                    if case .v4 = ip { XCTAssertEqual(out["version"]!.int, 4, label) } else {
                        XCTAssertEqual(out["version"]!.int, 6, label)
                    }
                    if let m = ip.ipv4Mapped, case .v4(let v) = m {
                        let text = [v >> 24, v >> 16 & 255, v >> 8 & 255, v & 255].map(String.init).joined(separator: ".")
                        XCTAssertEqual(text, out["mapped"]?.string, label)
                    } else {
                        XCTAssertTrue(out["mapped"]!.isNull, label)
                    }
                } catch {
                    XCTAssertEqual("\(error)", out["error"]?.string, label)
                }
            case "re_ignorecase_fullmatch":
                XCTAssertEqual(STPyRe(s0, ignoreCase: true).fullmatch(a[1].string!) != nil, out.bool!, label)
            default:
                XCTFail("unknown case \(fn)")
            }
        }
        XCTAssertGreaterThan(counts["classes"] ?? 0, 1000)
    }

    func testRegexHelpers() {
        let r = STPyRe("(\\d+)-(\\w+)")
        XCTAssertEqual(r.sub("a 12-ab b 3-c", template: "<\\2:\\1>"), "a <ab:12> b <c:3>")
        XCTAssertEqual(r.search("x 1-y")?.group(2), "y")
        XCTAssertNil(r.match("x 1-y"))
        XCTAssertNotNil(r.fullmatch("1-y"))
        XCTAssertNil(r.fullmatch("1-y "))
        XCTAssertEqual(STPyRe(",").split("a,b,,c"), ["a", "b", "", "c"])
        let m = STPyRe("b").search("😀éab")!
        XCTAssertEqual(m.start, 3)
        XCTAssertEqual(m.end, 4)
        XCTAssertEqual(m.before(2), "éa")
        XCTAssertNotNil(STPyRe(STPyRe.s).search("\u{1C}"))
        XCTAssertNil(STPyRe(STPyRe.s).search("\u{200B}"))
    }
}
