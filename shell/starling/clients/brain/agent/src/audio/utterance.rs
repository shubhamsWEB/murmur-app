//! Port of src/starling/audio/utterance.py (Starling @ e369e3e, MIT).
//!
//! What a push-to-talk recording asks for, before anything is planned.
//!
//! - `heard_speech(pcm, rate)`: false for silence: nothing is transcribed (or sent to a cloud speech service) for a
//!   recording without a single loud enough moment.
//! - `clean_transcript(text)`: drops the non-speech tags speech-to-text writes for noise ("[BLANK_AUDIO]",
//!   "(coughing)", "[gunshot]", "♪").
//! - `is_stop(text)`: true when the whole utterance is a stop word ("stop", "arrête", "توقف" ...): the session stops
//!   the running task instead of starting a new one.
//!
//! Stop words are whole utterances only, so "stop the timer" stays a task. Text is read as Python reads it
//! (`starling_pycompat` for `str` and `re`, the decide port's `pyunicode` for `unicodedata`).

use std::collections::HashSet;
use std::sync::OnceLock;

use starling_pycompat::re::PyRe;
use starling_pycompat::text::{lower, split, strip};

use super::vad::rms_dbfs;
use crate::decide::pyunicode::{category, nfd};

/// Quieter than this in every 30 ms window: digital or near silence. Far below speech from any microphone (about -40
/// to -15 dBFS), so a quiet speaker still gets through; a noisy room does too and is left to the transcript check.
pub const SILENCE_DBFS: f64 = -55.0;
/// `_WINDOW_S`.
pub const WINDOW_S: f64 = 0.03;

/// The window `heard_speech` reads, in bytes: `max(2, int(rate * _WINDOW_S) * 2)`.
pub fn heard_speech_step(rate: i64) -> usize {
    let n = (rate as f64 * WINDOW_S) as i64;
    n.saturating_mul(2).max(2) as usize
}

/// `heard_speech(pcm, rate)`: some 30 ms window is louder than `SILENCE_DBFS`.
pub fn heard_speech(pcm: &[u8], rate: i64) -> bool {
    let step = heard_speech_step(rate);
    pcm.chunks(step).any(|w| rms_dbfs(w) > SILENCE_DBFS)
}

/// `_TAGS`: [BLANK_AUDIO], [ Silence ], (coughs), (music), *laughs*, ♪ ... ♪
fn tags() -> &'static PyRe {
    static R: OnceLock<PyRe> = OnceLock::new();
    R.get_or_init(|| PyRe::plain(r"\[[^\]]*\]|\([^)]*\)|\*[^*]*\*|[♪♫]+"))
}

/// `clean_transcript(text)`: the spoken words only; "" when the transcript holds nothing but noise tags.
pub fn clean_transcript(text: &str) -> String {
    let words = tags().sub(text, 0, |_| " ".to_string());
    if !words
        .chars()
        .any(|ch| matches!(category(ch).as_bytes()[0], b'L' | b'N'))
    {
        return String::new();
    }
    split(&words).join(" ")
}

/// `clean_transcript(None)` and `clean_transcript(text)`.
pub fn clean_transcript_opt(text: Option<&str>) -> String {
    clean_transcript(text.unwrap_or(""))
}

/// Python's `_norm`: lower case, no punctuation except ' and -, no combining marks (Arabic short vowels, decomposed
/// accents), single spaces.
pub fn norm(text: &str) -> String {
    let s = nfd(&lower(&text.replace('\u{2019}', "'")));
    let s: String = s
        .chars()
        .filter(|&ch| category(ch) != "Mn")
        .map(|ch| {
            if category(ch).starts_with('P') && ch != '\'' && ch != '-' {
                ' '
            } else {
                ch
            }
        })
        .collect();
    split(&s)
        .join(" ")
        .trim_matches(|c| matches!(c, ' ' | '\'' | '-'))
        .to_string()
}

/// The stop words as written in the Python (before `_norm`).
pub const STOP_WORDS_RAW: &[&str] = &[
    // English
    "stop",
    "stop it",
    "stop now",
    "stop that",
    "stop stop",
    "cancel",
    "cancel that",
    "cancel it",
    "abort",
    "halt",
    "never mind",
    "nevermind",
    "freeze",
    // French
    "arrête",
    "arrete",
    "arrêtez",
    "arretez",
    "arrête-toi",
    "arrête toi",
    "arrête ça",
    "stoppe",
    "annule",
    "annuler",
    // Spanish, Portuguese
    "para",
    "pare",
    "detente",
    "alto",
    "cancela",
    "basta",
    "parar",
    // German
    "stopp",
    "abbrechen",
    "aufhören",
    "hör auf",
    // Arabic (with and without the article and hamza forms)
    "توقف",
    "وقف",
    "قف",
    "أوقف",
    "اوقف",
    "كفى",
    "إلغاء",
    "الغاء",
    "ألغ",
    "الغ",
    // Hindi, Chinese, Japanese, Korean, Russian
    "रुको",
    "बंद करो",
    "रुक जाओ",
    "停",
    "停止",
    "停下",
    "别动",
    "取消",
    "止めて",
    "やめて",
    "ストップ",
    "止まれ",
    "멈춰",
    "그만",
    "정지",
    "стоп",
    "остановись",
    "хватит",
    "отмена",
];

/// `_STOP_WORDS`: the stop words after `_norm`.
pub fn stop_words() -> &'static HashSet<String> {
    static S: OnceLock<HashSet<String>> = OnceLock::new();
    S.get_or_init(|| STOP_WORDS_RAW.iter().map(|w| norm(w)).collect())
}

/// `_POLITE`.
pub const POLITE: &str = r"hey|ok|okay|please|starling|s'il te plait|por favor|bitte|من فضلك";

fn lead() -> &'static PyRe {
    static R: OnceLock<PyRe> = OnceLock::new();
    R.get_or_init(|| PyRe::plain(&format!(r"^(?:(?:{POLITE})\s+)+")))
}

fn trail() -> &'static PyRe {
    static R: OnceLock<PyRe> = OnceLock::new();
    R.get_or_init(|| PyRe::plain(&format!(r"(?:\s+(?:{POLITE}))+$")))
}

/// `is_stop(text)`: the whole utterance is a stop word, maybe said politely or repeated ("stop, stop").
pub fn is_stop(text: &str) -> bool {
    let s = norm(&clean_transcript(text));
    let s = trail().sub(&lead().sub(&s, 0, |_| String::new()), 0, |_| String::new());
    let s = strip(&s);
    let words = stop_words();
    if words.contains(s) {
        return true;
    }
    // "stop, stop" / "arrête arrête"
    let parts = split(s);
    (parts.len() == 2 || parts.len() == 3) && parts.iter().all(|p| *p == parts[0]) && words.contains(parts[0])
}

/// `is_stop(None)` and `is_stop(text)`.
pub fn is_stop_opt(text: Option<&str>) -> bool {
    is_stop(text.unwrap_or(""))
}
