// Port of starling/open_links.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): URL rules for `open`. No DNS, network calls or application lookup.
//
// StarlingCore's `OpenTarget.linkURL` is the Mac client's own check (Foundation's URL parser, its own limits); this is
// the brain's, on Python's `urllib.parse` (STPy.urlsplit, STPy.unquote), as Starling's Rust `starling_lines::links` is.

import Foundation
import StarlingCore

/// Module-level names of starling/open_links.py.
public enum STOpenLinks {
    /// SCHEME: `^[a-zA-Z][a-zA-Z0-9+.-]*:`
    public static let scheme = STPyRe("^[a-zA-Z][a-zA-Z0-9+.\\-]*:")
    /// _DOMAIN (re.I | re.ASCII): never infer a web address from an absolute path or an application suffix.
    static let domain = STPyRe("(?:[a-zA-Z0-9](?:[a-zA-Z0-9\\-]{0,61}[a-zA-Z0-9])?\\.)+[a-zA-Z]{2,63}")
    public static let refused = "open_scheme_refused: use an HTTP or HTTPS link or a mailto draft"
    public static let invalid = "open_invalid_url: check the address and encode spaces as %20"

    /// `instant_link(name)`: an https:// address for a bare domain ("example.com/x"), the name itself when it has an
    /// explicit scheme (even an invalid one, so the planner never retries it), else nil. Bundle identifiers and local
    /// names such as Notes.app stay names.
    public static func instantLink(_ name: String) -> String? {
        var host = name
        for (i, c) in name.unicodeScalars.enumerated() where c == "/" || c == "#" || c == "?" {
            host = STPy.slice(name, 0, i)
            break
        }
        let (domainPart, _, port) = STPy.partition(host, ":")
        let low = STPy.lower(domainPart)
        var local = STPy.startsWith(low, anyOf: ["com.", "org.", "net.", "io."]) && STPy.count(domainPart, ".") >= 2
        local = local || STPy.endsWith(low, anyOf: [".app", ".exe", ".txt", ".md", ".pdf", ".docx", ".xlsx"])
        if !local, domain.fullmatch(domainPart) != nil, port.isEmpty || STPy.isDecimal(port) {
            return "https://" + name
        }
        if scheme.match(name) != nil { return name }
        return nil
    }

    static let badChar = STPyRe("[" + STPyRe.sBody + "\\\\\"<>]|%(?![0-9a-fA-F]{2})")

    /// `link_error(name)`: why `open` refuses a link (REFUSED for another scheme, INVALID for a malformed one), or nil.
    /// Plain app and folder names are resolved by the client as before.
    public static func linkError(_ input: String) -> String? {
        let name = STPy.strip(input)
        if scheme.match(name) == nil { return nil }
        let s = STPy.lower(STPy.partition(name, ":").0)
        if !["http", "https", "mailto"].contains(s) { return refused }
        if badChar.search(name) != nil || !STPy.isPrintable(STPy.unquote(name)) { return invalid }
        do {
            let url = try STPy.urlsplit(name)
            if url.scheme == "mailto" {
                // Only ordinary draft fields. Never allow arbitrary mail-client options.
                if STPy.startsWith(STPy.slice(name, 7), "//") || STPy.contains(name, "#") || !mailtoPathOK(url.path) {
                    return invalid
                }
                if !url.query.isEmpty, STPy.split(url.query, "&").contains(where: { field in
                    let key = STPy.lower(STPy.partition(field, "=").0)
                    return !(key == "subject" || key == "body") || !STPy.contains(field, "=")
                }) {
                    return invalid
                }
            } else {
                if url.hostname == nil || STPy.contains(url.netloc, "@") || STPy.contains(url.netloc, "%") {
                    return invalid
                }
                if try url.port() == 0 { return invalid }
                if STPy.endsWith(url.netloc, ":") { return invalid }
            }
        } catch {
            return invalid
        }
        return nil
    }

    /// `re.fullmatch(r"[^@/:,;?&%]+@[\w.-]+", path)`
    static func mailtoPathOK(_ path: String) -> Bool {
        let u = Array(path.unicodeScalars)
        guard let at = u.firstIndex(of: "@"), at > 0, at + 1 < u.count else { return false }
        let forbidden: Set<Unicode.Scalar> = ["@", "/", ":", ",", ";", "?", "&", "%"]
        if u[0..<at].contains(where: { forbidden.contains($0) }) { return false }
        return u[(at + 1)...].allSatisfy { STPy.isWord($0) || $0 == "." || $0 == "-" }
    }
}
