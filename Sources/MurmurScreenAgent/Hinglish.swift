// Hindi in Devanagari, written the way people type Hindi in English letters ("WhatsApp kholo aur Aanchal ko haan
// bhej do"). Sarvam's realtime partials are always Devanagari, and its final transcript is too for Hindi words; Live
// runs on English letters, so commands, app names and contact names match what's on screen and in memory.
//
// Rule-based: each letter has its usual Hinglish spelling, the silent "a" at the end of a word and between syllables
// ("kamra", not "kamaraa") is dropped, and common English words said in Hindi come back in English ("व्हाट्सएप" is
// "WhatsApp", "रिप्लाई" is "reply"). Anything not in Devanagari is left as it is.
import Foundation

public enum Hinglish {
    /// `text` with every Devanagari word in English letters.
    public static func latin(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isDevanagari) else { return text }
        var out = "", word = ""
        func flush() {
            if !word.isEmpty { out += latinWord(word) }
            word = ""
        }
        for scalar in text.unicodeScalars {
            if scalar == "\u{0964}" || scalar == "\u{0965}" {  // । ॥
                flush()
                out += "."
            } else if isDevanagari(scalar) || scalar == "\u{200C}" || scalar == "\u{200D}" {
                word.unicodeScalars.append(scalar)
            } else {
                flush()
                out.unicodeScalars.append(scalar)
            }
        }
        flush()
        return out
    }

    static func isDevanagari(_ s: Unicode.Scalar) -> Bool { (0x0900...0x097F).contains(s.value) || (0xA8E0...0xA8FF).contains(s.value) }

    /// English words people say in Hindi, as Sarvam writes them in Devanagari.
    static let english: [String: String] = [
        "व्हाट्सएप": "WhatsApp", "व्हाट्सऐप": "WhatsApp", "वॉट्सऐप": "WhatsApp", "वॉट्सएप": "WhatsApp", "व्हाट्सअप": "WhatsApp",
        "क्रोम": "Chrome", "यूट्यूब": "YouTube", "गूगल": "Google", "जीमेल": "Gmail", "लिंक्डइन": "LinkedIn",
        "लिंकडइन": "LinkedIn", "स्पॉटिफाई": "Spotify", "स्लैक": "Slack", "टेलीग्राम": "Telegram", "इंस्टाग्राम": "Instagram",
        "ट्विटर": "Twitter", "फेसबुक": "Facebook", "ज़ूम": "Zoom", "जूम": "Zoom", "टीम्स": "Teams", "सफारी": "Safari",
        "फाइंडर": "Finder", "नोट्स": "Notes", "कैलेंडर": "Calendar", "आईमैसेज": "iMessage", "मैसेजेस": "Messages",
        "ओपन": "open", "क्लोज़": "close", "क्लोज": "close", "सेंड": "send", "मैसेज": "message", "मेसेज": "message",
        "रिप्लाई": "reply", "कॉल": "call", "सर्च": "search", "टाइप": "type", "क्लिक": "click", "स्क्रॉल": "scroll",
        "वॉल्यूम": "volume", "म्यूट": "mute", "अनम्यूट": "unmute", "प्ले": "play", "पॉज़": "pause", "पॉज": "pause",
        "नेक्स्ट": "next", "ईमेल": "email", "मेल": "mail", "फ़ाइल": "file", "फाइल": "file", "फोल्डर": "folder",
        "सेटिंग्स": "settings", "सेटिंग": "setting", "फोन": "phone", "फ़ोन": "phone", "ब्राउज़र": "browser", "टैब": "tab",
        "विंडो": "window", "स्क्रीन": "screen", "चैट": "chat", "ग्रुप": "group", "डिलीट": "delete", "सेव": "save",
        "कॉपी": "copy", "पेस्ट": "paste", "अपलोड": "upload", "डाउनलोड": "download", "एंटर": "enter", "बटन": "button",
        "लिंक": "link", "पेज": "page", "ऐप": "app", "एप": "app", "एप्प": "app", "स्टार्ट": "start", "स्टॉप": "stop",
        "पर्सेंट": "percent", "परसेंट": "percent", "प्रतिशत": "percent", "नंबर": "number", "नम्बर": "number",
        "ओके": "okay", "हेलो": "hello", "हैलो": "hello", "थैंक्स": "thanks", "प्लीज़": "please", "प्लीज": "please",
    ]

    static let consonants: [Unicode.Scalar: String] = [
        "क": "k", "ख": "kh", "ग": "g", "घ": "gh", "ङ": "n", "च": "ch", "छ": "chh", "ज": "j", "झ": "jh", "ञ": "n",
        "ट": "t", "ठ": "th", "ड": "d", "ढ": "dh", "ण": "n", "त": "t", "थ": "th", "द": "d", "ध": "dh", "न": "n",
        "प": "p", "फ": "ph", "ब": "b", "भ": "bh", "म": "m", "य": "y", "र": "r", "ल": "l", "व": "v", "श": "sh",
        "ष": "sh", "स": "s", "ह": "h", "ळ": "l",
        // The letters with a nukta, as single characters.
        "\u{0958}": "q", "\u{0959}": "kh", "\u{095A}": "g", "\u{095B}": "z", "\u{095C}": "r", "\u{095D}": "rh",
        "\u{095E}": "f", "\u{095F}": "y",
    ]
    /// The same letters with a nukta written after them.
    static let nukta: [Unicode.Scalar: String] = ["क": "q", "ख": "kh", "ग": "g", "ज": "z", "ड": "r", "ढ": "rh", "फ": "f", "य": "y"]
    static let vowels: [Unicode.Scalar: String] = [
        "अ": "a", "आ": "aa", "इ": "i", "ई": "ee", "उ": "u", "ऊ": "oo", "ऋ": "ri", "ए": "e", "ऐ": "ai", "ओ": "o",
        "औ": "au", "ऑ": "o", "ऍ": "e", "\u{0950}": "om",
    ]
    static let signs: [Unicode.Scalar: String] = [
        "\u{093E}": "aa", "\u{093F}": "i", "\u{0940}": "ee", "\u{0941}": "u", "\u{0942}": "oo", "\u{0943}": "ri",
        "\u{0947}": "e", "\u{0948}": "ai", "\u{094B}": "o", "\u{094C}": "au", "\u{0949}": "o", "\u{0945}": "e",
    ]

    /// One syllable: a consonant (or none, for a vowel on its own), its vowel, and what follows it.
    struct Unit {
        var consonant: String?
        var vowel: String
        var inherent: Bool  // the "a" every consonant has until a sign or a virama says otherwise
        var nasal = false
        var tail = ""
    }

    static func latinWord(_ word: String) -> String {
        if let known = english[word] { return known }
        var units: [Unit] = []
        var lastBase: Unicode.Scalar?
        for scalar in word.unicodeScalars {
            if scalar == "\u{093C}" {  // nukta: the letter before it changes
                if let base = lastBase, let changed = nukta[base], !units.isEmpty { units[units.count - 1].consonant = changed }
                continue
            }
            lastBase = nil
            if let c = consonants[scalar] {
                units.append(Unit(consonant: c, vowel: "a", inherent: true))
                lastBase = scalar
            } else if let v = signs[scalar] {
                if units.isEmpty { units.append(Unit(consonant: nil, vowel: v, inherent: false)) } else {
                    units[units.count - 1].vowel = v
                    units[units.count - 1].inherent = false
                }
            } else if scalar == "\u{094D}" {  // virama: no vowel
                if !units.isEmpty {
                    units[units.count - 1].vowel = ""
                    units[units.count - 1].inherent = false
                }
            } else if let v = vowels[scalar] {
                units.append(Unit(consonant: nil, vowel: v, inherent: false))
            } else if scalar == "\u{0902}" || scalar == "\u{0901}" {  // anusvara, chandrabindu
                if units.isEmpty { units.append(Unit(consonant: nil, vowel: "n", inherent: false)) } else { units[units.count - 1].nasal = true }
            } else if scalar == "\u{0903}" {  // visarga
                if !units.isEmpty { units[units.count - 1].tail += "h" }
            } else if (0x0966...0x096F).contains(scalar.value) {  // digits
                units.append(Unit(consonant: nil, vowel: String(scalar.value - 0x0966), inherent: false))
            }
        }
        guard !units.isEmpty else { return "" }
        let last = units.count - 1
        // The silent "a": at the end of a word ("kal"), and between syllables where the next one has its own vowel
        // ("kamra", "samjhe"), but never twice in a row (a cluster needs one).
        if last > 0, units[last].inherent, !units[last].nasal { units[last].vowel = "" ; units[last].inherent = false }
        if last >= 2 {
            for i in 1..<last where units[i].inherent && !units[i].nasal {
                let previous = units[i - 1], next = units[i + 1]
                if !previous.vowel.isEmpty, next.consonant != nil, !next.vowel.isEmpty {
                    units[i].vowel = ""
                    units[i].inherent = false
                }
            }
        }
        var out = ""
        for (i, unit) in units.enumerated() {
            var vowel = unit.vowel
            if i == last {
                // A long vowel ends a word short in Hinglish ("karna", "ki", "tu"), and nasal endings as said ("mein",
                // "nahin", "haan").
                if unit.nasal {
                    vowel = ["e": "ei", "ee": "i", "ai": "ai"][vowel] ?? vowel
                } else {
                    vowel = ["aa": "a", "ee": "i", "oo": "u"][vowel] ?? vowel
                }
            }
            out += (unit.consonant ?? "") + vowel + (unit.nasal ? "n" : "") + unit.tail
        }
        return out
    }
}
