//! src/audio/utterance.rs held to tests/fixtures/audio_utterance.json (recorded from the Python's audio/utterance.py
//! by docs/starling-port/recorders/audio_utterance.py: the Python tests' texts and recordings, every stop word, 2,500
//! random texts and every code point alone), plus the Python's own tests (test_voice_e2e.py's unit checks).

mod audio_support;

use audio_support::{build, fixture};
use starling_brain::audio::utterance::{
    SILENCE_DBFS, clean_transcript, clean_transcript_opt, heard_speech, heard_speech_step, is_stop, is_stop_opt, norm,
    stop_words,
};
use serde_json::Value;

#[test]
fn heard_speech_matches_python() {
    let f = fixture("audio_utterance");
    assert_eq!(f["silence_dbfs"].as_f64().unwrap(), SILENCE_DBFS);
    let cases = f["heard_speech"].as_array().unwrap();
    assert!(cases.len() > 500);
    for c in cases {
        let pcm = build(&c[0], &f["signals"]);
        assert_eq!(
            heard_speech(&pcm, c[1].as_i64().unwrap()),
            c[2].as_bool().unwrap(),
            "{} at {}",
            c[0],
            c[1]
        );
    }
    for s in f["steps"].as_array().unwrap() {
        let rate = s[0].as_i64().unwrap_or_else(|| s[0].as_u64().unwrap() as i64);
        assert_eq!(heard_speech_step(rate) as u64, s[1].as_u64().unwrap(), "rate {rate}");
    }
}

#[test]
fn texts_match_python() {
    let f = fixture("audio_utterance");
    let rows = f["texts"].as_array().unwrap();
    assert!(rows.len() > 2500);
    let mut stops = 0;
    for r in rows {
        let t = r[0].as_str().unwrap();
        assert_eq!(clean_transcript(t), r[1].as_str().unwrap(), "clean_transcript({t:?})");
        assert_eq!(norm(t), r[2].as_str().unwrap(), "_norm({t:?})");
        assert_eq!(is_stop(t), r[3].as_bool().unwrap(), "is_stop({t:?})");
        stops += r[3].as_bool().unwrap() as usize;
    }
    assert!(stops > 200);
    assert_eq!(
        f["none"],
        Value::from(vec![
            Value::from(clean_transcript_opt(None)),
            Value::from(is_stop_opt(None))
        ])
    );
}

#[test]
fn stop_words_match_python() {
    let f = fixture("audio_utterance");
    let mut ours: Vec<&String> = stop_words().iter().collect();
    ours.sort();
    let theirs: Vec<&str> = f["stop_words"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| v.as_str().unwrap())
        .collect();
    assert_eq!(ours, theirs);
}

#[test]
fn every_code_point_matches_python() {
    let f = fixture("audio_utterance");
    let mut diff = std::collections::HashMap::new();
    for d in f["norm_diff"].as_array().unwrap() {
        diff.insert(d[0].as_u64().unwrap() as u32, d[1].as_str().unwrap().to_string());
    }
    let keeps: Vec<(u32, u32)> = f["clean_keeps"]
        .as_array()
        .unwrap()
        .iter()
        .map(|r| (r[0].as_u64().unwrap() as u32, r[1].as_u64().unwrap() as u32))
        .collect();
    for cp in (0..0xD800).chain(0xE000..0x110000) {
        let c = char::from_u32(cp).unwrap();
        let s = c.to_string();
        let want = diff.get(&cp).cloned().unwrap_or_else(|| s.clone());
        assert_eq!(norm(&s), want, "_norm(U+{cp:04X})");
        let kept = keeps.iter().any(|&(a, b)| a <= cp && cp <= b);
        assert_eq!(
            clean_transcript(&s),
            if kept { s.clone() } else { String::new() },
            "clean_transcript(U+{cp:04X})"
        );
    }
}

// ---- test_voice_e2e.py's unit checks

#[test]
fn test_silence_is_not_speech_but_a_cough_and_a_word_are() {
    let f = fixture("audio_utterance");
    let get = |name: &str| {
        let n = audio_support::b64(f["signals"][name].as_str().unwrap()).len();
        build(&serde_json::json!([{"ref": name, "n": n}]), &f["signals"])
    };
    assert!(!heard_speech(&get("silence"), 24000));
    assert!(!heard_speech(b"", 24000));
    assert!(heard_speech(&get("cough"), 24000)); // loud: left to the transcript check
    assert!(heard_speech(&get("en_stop"), 24000));
}

#[test]
fn test_noise_tags_are_not_a_request() {
    for t in [
        "[BLANK_AUDIO]",
        " [ Silence ] ",
        "(coughing)",
        "[gunshot]",
        "*cough*",
        "♪ ♪",
        "...",
        "",
    ] {
        assert_eq!(clean_transcript(t), "", "{t}");
    }
    assert_eq!(clean_transcript_opt(None), "");
    assert_eq!(clean_transcript(" Open the notes. [BLANK_AUDIO]"), "Open the notes.");
    assert_eq!(clean_transcript("افتح الملاحظات"), "افتح الملاحظات");
}

#[test]
fn test_stop_words() {
    for t in [
        "Stop.",
        "stop",
        "STOP!",
        "Stop, stop.",
        "please stop",
        "Starling, stop.",
        "stop it",
        "Cancel.",
        "never mind",
        "Arrête.",
        "arrête !",
        "Arrêtez.",
        "arrête-toi",
        "annule",
        "para",
        "Stopp!",
        "pare",
        "وقف.",
        "توقف",
        "توقّف",
        "قف!",
        "كفى",
        "停止。",
        "やめて",
        "멈춰",
        "Стоп!",
        "रुको",
    ] {
        assert!(is_stop(t), "{t}");
    }
}

#[test]
fn test_not_stop_words() {
    for t in [
        "stop the timer",
        "open the stopwatch",
        "type stop",
        "cancel my subscription",
        "para el correo",
        "arrête la musique",
        "توقف عن التشغيل الآن واغلق النافذة",
        "[BLANK_AUDIO]",
        "",
        "Open the notes fixture",
    ] {
        assert!(!is_stop(t), "{t}");
    }
}
