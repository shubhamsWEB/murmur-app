import Foundation

/// Addresses Murmur's agent opens: put right where a site's own form can't be guessed, and when one needs its own tab.
public enum PageLink {
    /// The site of an address: its host, without "www.".
    public static func site(_ url: URL) -> String {
        let host = (url.host ?? "").lowercased()
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// "Open it in a new tab", "open both side by side": pages that don't take each other's place.
    public static func wantsOwnTab(_ said: String) -> Bool {
        said.range(of: #"(?i)\b(new|another|separate|second|other|different) (tab|window)|\b(tabs|windows|side by side|compare|comparison|both|naya tab|naye tab)\b"#,
                   options: .regularExpression) != nil
    }

    /// A file in a GitHub pull request, as "…/pull/16/files?file=public/install.sh" (or `path`, `file-filter`): GitHub's own
    /// link to it is #diff- and the SHA-256 of its path, which a model makes up (22 Dec: it did, and the page stayed at
    /// the top). Anything else is returned as it is.
    public static func exact(_ url: URL) -> URL {
        guard site(url) == "github.com",
              url.path.range(of: #"^/[^/]+/[^/]+/pull/\d+/(files|changes)/?$"#, options: .regularExpression) != nil,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let file = parts.queryItems?.first(where: { ["file", "path", "filename", "file-filter"].contains($0.name) })?.value?
                .trimmingCharacters(in: CharacterSet(charactersIn: "/ ")),
              !file.isEmpty, !file.hasPrefix(".") else { return url }
        let hash = SHA256.hash(Data(file.utf8)).map { String(format: "%02x", $0) }.joined()
        parts.queryItems = nil
        parts.fragment = "diff-" + hash
        return parts.url ?? url
    }
}
