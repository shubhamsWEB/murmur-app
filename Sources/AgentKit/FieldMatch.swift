import Foundation

/// Which text field on a page a name means ("Filter files..." is GitHub's "Filter files…"): by its words, without
/// punctuation or capitals.
public enum FieldMatch {
    static func words(_ text: String) -> [String] {
        text.lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init)
    }

    /// The index of the field `name` means among the fields' labels: all its words, in a label; else most of them. With
    /// no name, the search box, else the first. Nil when a name was given and no field fits it: typing into whatever
    /// field is there puts the words in the wrong place.
    public static func best(for name: String, among labels: [String]) -> Int? {
        let said = words(name)
        let filler: Set<String> = ["the", "a", "box", "field", "input", "bar", "text", "here", "your", "in", "for", "to", "of"]
        let want = Set(said.filter { !filler.contains($0) })
        if want.isEmpty {
            return labels.firstIndex { words($0).contains("search") } ?? (labels.isEmpty ? nil : 0)
        }
        // The page's only field, and it has no name of its own: that one.
        if labels.count == 1, words(labels[0]).isEmpty { return 0 }
        let scored = labels.enumerated().map { index, label -> (index: Int, share: Double, extra: Int) in
            let has = Set(words(label))
            return (index, Double(want.intersection(has).count) / Double(want.count), has.count)
        }
        // The closest label wins a tie: "Search" is the box called Search, not "Search or jump to a repository".
        guard let top = scored.max(by: { ($0.share, -$0.extra) < ($1.share, -$1.extra) }), top.share > 0.5 else { return nil }
        return top.index
    }
}
