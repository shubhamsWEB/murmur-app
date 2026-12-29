// Murmur's own English voice, on this computer: SVARANVA-1 (Abhitodan, Apache-2.0), 3 MB, 24 kHz. Text in, sound out, the
// first piece of a sentence before the rest of it is made.

import Foundation

public final class EnglishVoice: @unchecked Sendable {
    public static let rate = Double(SourceFilter.rate)
    /// Its files, in Resources/Voice (scripts/fetch-voice.sh says where they come from).
    public static let files = ["prosody.onnx", "decoder.onnx", "guess.onnx", "guess.json", "phonemes.json", "english.tsv.gz", "more_words.tsv.gz"]

    /// 95 % of the sentences it learned from have at most 176 sounds, the longest 220.
    static let familiar = 200
    /// Sounds a sentence spoken alone should have; it doesn't know texts of one word.
    static let shortest = 30
    private static let pause = 0.22

    private let lock = NSLock()
    private let prosody: Network, decoder: Network, sound = SourceFilter()
    private let reader: EnglishReader, ids: [Character: Int]
    private var noise = Noise(state: 7)

    /// Opens the voice (about a tenth of a second on a Mac). `unpack` turns a .gz file into what's in it.
    public init(folder: URL, unpack: (Data) throws -> Data) throws {
        func file(_ name: String) throws -> Data {
            do { return try Data(contentsOf: folder.appendingPathComponent(name)) } catch { throw SpeakingError.file("\(name) is missing") }
        }
        prosody = try Network(file("prosody.onnx"))
        decoder = try Network(file("decoder.onnx"))
        reader = try EnglishReader(english: unpack(file("english.tsv.gz")), more: unpack(file("more_words.tsv.gz")), guess: file("guess.onnx"), letters: file("guess.json"))
        guard let table = try JSONSerialization.jsonObject(with: file("phonemes.json")) as? [String: Int] else { throw SpeakingError.file("phonemes.json") }
        ids = Dictionary(table.compactMap { k, v in k.first.map { ($0, v) } }, uniquingKeysWith: { a, _ in a })
    }

    /// The text as sounds ("hˈɪɹz ðə ɹəpˈɔɹt."), as `speak` says it.
    public func sounds(_ text: String) -> String {
        lock.withLock { reader.read(SpokenNumbers.words(text)).filter { ids[$0] != nil } }
    }

    /// Says `text`: 24 kHz samples, a piece at a time, in order. `hear` returns false to stop.
    /// `speed`: 0.7 to 1.4 sounds right.
    public func speak(_ text: String, speed: Float = 1, hear: ([Float]) -> Bool) throws {
        try lock.withLock {
            let said = reader.read(SpokenNumbers.words(text)).filter { ids[$0] != nil }
            guard said.contains(where: { $0.isLetter }) else { return }
            for (i, piece) in Self.opening(said).enumerated() {
                if i > 0, !hear([Float](repeating: 0, count: Int(Self.pause * Self.rate))) { return }
                if try !tell(piece, speed, first: i == 0, hear) { return }
            }
        }
    }

    private func tell(_ piece: String, _ speed: Float, first: Bool, _ hear: ([Float]) -> Bool) throws -> Bool {
        let given = [0] + piece.compactMap { ids[$0] } + [0]
        let read = try prosody.run(["ids": Tensor([1, given.count], given), "controls": Tensor([1, 4], [Float](repeating: 0, count: 4)), "speed": Tensor([1], [min(max(speed, 0.6), 1.6)])],
                                   ["frames", "f0", "energy", "content"])
        let drawn = try decoder.run(["content": read["content"]!, "f0": read["f0"]!, "energy": read["energy"]!], ["filters", "bursts"])
        let f0 = read["f0"]!.real, filters = drawn["filters"]!.real, bursts = drawn["bursts"]!.real, n = f0.count, frame = SourceFilter.frame
        guard n > 1 else { return true }
        let noise = noise.samples(n * frame), wide = filters.count / n, narrow = bursts.count / n
        var turned = 0.0
        let phase = f0.map { f -> Double in turned += Double(f) * Double(frame) / Double(SourceFilter.rate); return turned }
        // Without most of the silence before the first sound.
        let start = first ? min(n - 1, max(0, 2 * (read["frames"]!.whole.first ?? 0) - 10)) : 0
        let context = 4, fade = 240
        var a = start, tail: [Float] = []
        while a < n {
            let b = min(n, a + (a == start ? 24 : 160)), left = max(0, a - context), right = min(n, b + context)
            var pitch = Array(f0[left..<right])
            // Never heard, but leads to the phase the whole sentence has here.
            if left > 0 { pitch[0] = Float(phase[left].truncatingRemainder(dividingBy: 1) * Double(SourceFilter.rate) / Double(frame)) }
            guard pitch.count > 1 else { break }
            let made = try sound.render(filters: filters[left * wide..<right * wide], bursts: bursts[left * narrow..<right * narrow], f0: pitch, noise: noise[left * frame..<right * frame])
            let from = (a - left) * frame, to = (b - left) * frame
            var piece = Array(made[from..<to])
            for i in 0..<min(tail.count, piece.count) { piece[i] += (tail[i] - piece[i]) * (1 - Float(i) / Float(fade - 1)) }
            tail = Array(made[to..<min(made.count, to + fade)])
            if !hear(piece.map { min(max($0, -1), 1) }) { return false }
            a = b
        }
        return true
    }

    // MARK: Long texts in short pieces

    /// Whole sentences, together as long as they fit. One that's too long is cut after a late comma, else between words.
    static func pieces(_ sounds: String, _ most: Int = familiar) -> [String] {
        var parts: [String] = []
        for sentence in sentences(sounds) {
            var rest = Array(sentence.trimmingCharacters(in: .whitespaces))
            while rest.count > most {
                let cut = (rest[(most / 3)..<most].lastIndex { ",;:—".contains($0) } ?? rest[..<most].lastIndex(of: " ")).map { $0 + 1 } ?? most
                parts.append(String(rest[..<cut]).trimmingCharacters(in: .whitespaces))
                rest = Array(String(rest[cut...]).trimmingCharacters(in: .whitespaces))
            }
            if let last = parts.last, last.count + 1 + rest.count <= most { parts[parts.count - 1] = last + " " + String(rest) }
            else if !rest.isEmpty { parts.append(String(rest)) }
        }
        return parts
    }

    /// The same, but the first sentence stands alone, so it's heard before the others are planned.
    static func opening(_ sounds: String) -> [String] {
        let all = sentences(sounds)
        guard var first = all.first else { return [] }
        var taken = 1
        while taken < all.count, first.count < shortest { first += " " + all[taken].trimmingCharacters(in: .whitespaces); taken += 1 }
        return pieces(first) + (taken < all.count ? pieces(all[taken...].joined(separator: " ")) : [])
    }

    private static func sentences(_ text: String) -> [String] {
        var out: [String] = [], now = "", before: Character = " "
        for c in text.trimmingCharacters(in: .whitespaces) {
            if c.isWhitespace, ".!?…".contains(before) { out.append(now); now = "" }
            now.append(c)
            before = c
        }
        return now.isEmpty ? out : out + [now]
    }
}

/// Normal random numbers, from which breath and voiceless sounds are made.
struct Noise {
    var state: UInt64

    /// Steele, Lea and Flood's SplitMix64, as a number above 0 and up to 1.
    private mutating func uniform() -> Float {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Float(((z ^ (z >> 31)) >> 40) + 1) / Float(1 << 24)
    }

    /// Box and Muller's method.
    mutating func samples(_ count: Int) -> [Float] {
        var out: [Float] = []
        out.reserveCapacity(count + 1)
        while out.count < count {
            let radius = (-2 * logf(uniform())).squareRoot(), angle = 2 * Float.pi * uniform()
            out.append(radius * cosf(angle))
            out.append(radius * sinf(angle))
        }
        if out.count > count { out.removeLast() }
        return out
    }
}
