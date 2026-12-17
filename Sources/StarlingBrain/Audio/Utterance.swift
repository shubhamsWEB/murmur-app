// Port of starling/audio/utterance.py (Starling @ e369e3e, MIT; scripts/licenses/screen-agent-LICENSE.txt).
//
// What a push-to-talk recording asks for, before anything is planned.
//
//   heardSpeech(pcm, rate)   false for silence: nothing is transcribed (or sent to a cloud speech service) for a
//                            recording without a single loud enough moment
//   cleanTranscript(text)    drops the non-speech tags speech-to-text writes for noise ("[BLANK_AUDIO]",
//                            "(coughing)", "[gunshot]", "♪")
//   isStop(text)             true when the whole utterance is a stop word ("stop", "arrête", "توقف" ...): the session
//                            stops the running task instead of starting a new one
//
// Stop words are whole utterances only, so "stop the timer" stays a task. Text is read as Python reads it: PyCompat's
// STPy for `str` and `re`, the decide port's PyUnicode for `unicodedata`; strings are compared by code point.

import Foundation

public enum STAudioUtterance {
    /// Quieter than this in every 30 ms window: digital or near silence. Far below speech from any microphone (about
    /// -40 to -15 dBFS), so a quiet speaker still gets through; a noisy room does too and is left to the transcript
    /// check.
    public static let silenceDbfs = -55.0
    /// `_WINDOW_S`.
    public static let windowS = 0.03

    /// The window `heard_speech` reads, in bytes: `max(2, int(rate * _WINDOW_S) * 2)`.
    public static func heardSpeechStep(_ rate: Int) -> Int {
        let x = Double(rate) * windowS
        let n = x >= 9.2e18 ? Int.max / 2 : (x <= -9.2e18 ? Int.min / 2 : Int(x))
        return max(2, n * 2)
    }

    /// `heard_speech(pcm, rate)`: some 30 ms window is louder than `silenceDbfs`.
    public static func heardSpeech(_ pcm: [UInt8], _ rate: Int) -> Bool {
        let step = heardSpeechStep(rate)
        var i = 0
        while i < pcm.count {
            if STAudioVAD.rmsDbfs(pcm[i..<min(pcm.count, i + step)]) > silenceDbfs { return true }
            i += step
        }
        return false
    }

    /// `_TAGS`: [BLANK_AUDIO], [ Silence ], (coughs), (music), *laughs*, ♪ ... ♪
    static let tags = STPyRe(#"\[[^\]]*\]|\([^)]*\)|\*[^*]*\*|[♪♫]+"#)

    /// `clean_transcript(text)`: the spoken words only; "" when the transcript holds nothing but noise tags.
    public static func cleanTranscript(_ text: String?) -> String {
        let words = tags.sub(text ?? "") { _ in " " }
        if !words.unicodeScalars.contains(where: { let c = PyUnicode.category($0); return c.hasPrefix("L") || c.hasPrefix("N") }) {
            return ""
        }
        return STPy.split(words).joined(separator: " ")
    }

    /// `_norm(text)`: lower case, no punctuation except ' and -, no combining marks (Arabic short vowels, decomposed
    /// accents), single spaces.
    public static func _norm(_ text: String) -> String {
        var quoted = String.UnicodeScalarView()
        for c in text.unicodeScalars { quoted.append(c == "\u{2019}" ? "'" : c) }
        let s = PyUnicode.nfd(STPy.lower(String(quoted)))
        var out = String.UnicodeScalarView()
        for c in s.unicodeScalars {
            let cat = PyUnicode.category(c)
            if cat == "Mn" { continue }
            out.append(cat.hasPrefix("P") && c != "'" && c != "-" ? " " : c)
        }
        return STPy.strip(STPy.split(String(out)).joined(separator: " "), " '-")
    }

    /// The stop words as written in the Python (before `_norm`).
    public static let stopWordsRaw = [
        // English
        "stop", "stop it", "stop now", "stop that", "stop stop", "cancel", "cancel that", "cancel it", "abort", "halt",
        "never mind", "nevermind", "freeze",
        // French
        "arrête", "arrete", "arrêtez", "arretez", "arrête-toi", "arrête toi", "arrête ça", "stoppe", "annule",
        "annuler",
        // Spanish, Portuguese
        "para", "pare", "detente", "alto", "cancela", "basta", "parar",
        // German
        "stopp", "abbrechen", "aufhören", "hör auf",
        // Arabic (with and without the article and hamza forms)
        "توقف", "وقف", "قف", "أوقف", "اوقف", "كفى", "إلغاء", "الغاء", "ألغ", "الغ",
        // Hindi, Chinese, Japanese, Korean, Russian
        "रुको", "बंद करो", "रुक जाओ", "停", "停止", "停下", "别动", "取消", "止めて", "やめて", "ストップ", "止まれ", "멈춰",
        "그만", "정지", "стоп", "остановись", "хватит", "отмена",
    ]

    static func key(_ s: String) -> [UInt32] { s.unicodeScalars.map(\.value) }

    /// `_STOP_WORDS`: the stop words after `_norm`, as code points (Swift's String equality would also match
    /// canonically equivalent text, Python's does not).
    static let stopKeys = Set(stopWordsRaw.map { key(_norm($0)) })

    /// `_STOP_WORDS`, sorted by code point.
    public static var stopWords: [String] {
        stopKeys.map { String(String.UnicodeScalarView($0.compactMap(Unicode.Scalar.init))) }
            .sorted { key($0).lexicographicallyPrecedes(key($1)) }
    }

    /// `_POLITE`.
    public static let polite = "hey|ok|okay|please|starling|s'il te plait|por favor|bitte|من فضلك"
    /// `_LEAD`: `^(?:(?:_POLITE)\s+)+`.
    static let lead = STPyRe(#"\A(?:(?:"# + polite + ")" + STPyRe.s + "+)+")
    /// `_TRAIL`: `(?:\s+(?:_POLITE))+$`.
    static let trail = STPyRe("(?:" + STPyRe.s + "+(?:" + polite + #"))+(?=\n?\z)"#)

    /// `is_stop(text)`: the whole utterance is a stop word, maybe said politely or repeated ("stop, stop").
    public static func isStop(_ text: String?) -> Bool {
        var s = _norm(cleanTranscript(text))
        s = trail.sub(lead.sub(s) { _ in "" }) { _ in "" }
        s = STPy.strip(s)
        if stopKeys.contains(key(s)) { return true }
        // "stop, stop" / "arrête arrête"
        let parts = STPy.split(s).map(key)
        return (parts.count == 2 || parts.count == 3) && Set(parts).count == 1 && stopKeys.contains(parts[0])
    }
}
