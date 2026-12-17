//! src/audio/vad.rs held to tests/fixtures/audio_vad.json and audio_vad_sweeps.json (recorded from the Python's
//! audio/vad.py by docs/starling-port/recorders/audio_vad.py), plus the Python's own VAD tests (test_audio_cli.py,
//! test_vad_empty_frame.py, test_vad_noise_escape.py, test_voice_snapshots.py).

mod audio_support;

use audio_support::{bits, build, fixture, fnv, same_db, unbits};
use starling_brain::audio::vad::{EnergyVAD, VADEvent, int_true_div, rms_dbfs};
use serde_json::{Value, json};

#[test]
fn rms_dbfs_matches_python() {
    let f = fixture("audio_vad");
    let cases = f["rms"].as_array().unwrap();
    assert!(cases.len() > 400);
    for c in cases {
        let pcm = build(&c[0], &Value::Null);
        let got = rms_dbfs(&pcm);
        assert!(same_db(got, unbits(&c[1])), "{}: {got} vs {}", c[0], unbits(&c[1]));
    }
}

#[test]
fn int_true_div_rounds_like_python() {
    let f = fixture("audio_vad");
    for c in f["int_true_div"].as_array().unwrap() {
        let a: u128 = c[0].as_str().unwrap().parse().unwrap();
        let b: u128 = c[1].as_str().unwrap().parse().unwrap();
        assert_eq!(bits(int_true_div(a, b)), c[2].as_str().unwrap(), "{a} / {b}");
    }
}

fn params(p: &Value) -> EnergyVAD {
    let mut v = EnergyVAD::default();
    for (k, x) in p.as_object().unwrap() {
        match k.as_str() {
            "rate" => v.rate = x.as_i64().unwrap(),
            "margin_db" => v.margin_db = x.as_f64().unwrap(),
            "min_db" => v.min_db = x.as_f64().unwrap(),
            "start_ms" => v.start_ms = x.as_i64().unwrap(),
            "hangover_ms" => v.hangover_ms = x.as_i64().unwrap(),
            "noise_escape_ms" => v.noise_escape_ms = x.as_i64().unwrap(),
            "noise_escape_db" => v.noise_escape_db = x.as_f64().unwrap(),
            "noise_steady_db" => v.noise_steady_db = x.as_f64().unwrap(),
            "max_utterance_s" => v.max_utterance_s = x.as_f64().unwrap(),
            "noise_db" => v.noise_db = x.as_f64().unwrap(),
            _ => panic!("unknown param {k}"),
        }
    }
    v
}

fn state(v: &EnergyVAD) -> Value {
    json!([
        bits(v.noise_db),
        v.voiced_samples,
        v.silent_samples,
        v.steady_samples,
        bits(v.steady_lo),
        bits(v.steady_hi),
        bits(v.peak_db),
        v.active,
        v.buf.len(),
        v.pre.len(),
        v.total_samples
    ])
}

fn events(evs: &[VADEvent]) -> Value {
    Value::Array(
        evs.iter()
            .map(|e| json!([e.kind, e.pcm.len(), fnv(&e.pcm), bits(e.t)]))
            .collect(),
    )
}

/// Replays one recorded case; the state must match after every feed, flush and utterance().
fn replay(name: &str, c: &Value, signals: &Value) -> usize {
    let mut v = params(&c["params"]);
    let pcm = build(&c["stream"], signals);
    let trace = c["trace"].as_array().unwrap();
    let (mut pos, mut row) = (0usize, 0usize);
    let check = |got: Value, row: &mut usize| {
        assert_eq!(got, trace[*row], "{name}: row {row}", row = *row);
        *row += 1;
    };
    for op in c["ops"].as_array().unwrap() {
        match op[0].as_str().unwrap() {
            "f" => {
                let n = op[1].as_u64().unwrap() as usize;
                let evs = v.feed_speech(&pcm[pos..pos + n], op[2].as_i64().unwrap() != 0);
                pos += n;
                check(json!([events(&evs), state(&v)]), &mut row);
            }
            "fs" => {
                let (total, piece) = (op[1].as_u64().unwrap() as usize, op[2].as_u64().unwrap() as usize);
                let mut i = 0;
                while i < total {
                    let n = piece.min(total - i);
                    let evs = v.feed_speech(&pcm[pos..pos + n], op[3].as_i64().unwrap() != 0);
                    pos += n;
                    i += piece;
                    check(json!([events(&evs), state(&v)]), &mut row);
                }
            }
            "flush" => {
                let evs = v.flush();
                check(json!([events(&evs), state(&v)]), &mut row);
            }
            "utt" => {
                let u = v.utterance();
                check(json!(["utt", u.len(), fnv(&u)]), &mut row);
            }
            other => panic!("unknown op {other}"),
        }
    }
    assert_eq!(row, trace.len(), "{name}");
    row
}

#[test]
fn recorded_streams_match() {
    let f = fixture("audio_vad");
    let mut rows = 0;
    for (name, c) in f["cases"].as_object().unwrap() {
        rows += replay(name, c, &f["signals"]);
    }
    assert!(rows > 1000);
}

#[test]
fn random_streams_match() {
    let f = fixture("audio_vad_sweeps");
    let cases = f["cases"].as_array().unwrap();
    assert_eq!(cases.len(), 70);
    for (i, c) in cases.iter().enumerate() {
        replay(&format!("sweep {i}"), c, &Value::Null);
    }
}

// ---- the Python tests

const RATE: i64 = 16000;

fn tone(seconds: f64, amp: f64, freq: f64) -> Vec<u8> {
    let n = (RATE as f64 * seconds) as usize;
    (0..n)
        .flat_map(|i| ((amp * (2.0 * std::f64::consts::PI * freq * i as f64 / RATE as f64).sin()) as i16).to_le_bytes())
        .collect()
}

fn silence(seconds: f64) -> Vec<u8> {
    vec![0; 2 * (RATE as f64 * seconds) as usize]
}

fn boundaries(pcm: &[u8], vad: &mut EnergyVAD, chunk_ms: i64) -> Vec<(String, f64)> {
    let step = (RATE * chunk_ms / 1000 * 2) as usize;
    let mut out = vec![];
    for c in pcm.chunks(step) {
        for e in vad.feed(c) {
            if e.kind != "speech" {
                out.push((e.kind, (e.t * 1000.0).round() / 1000.0));
            }
        }
    }
    out
}

fn kinds(events: &[(String, f64)]) -> Vec<&str> {
    events.iter().map(|(k, _)| k.as_str()).collect()
}

#[test]
fn test_vad_finds_one_utterance() {
    let mut vad = EnergyVAD::new(RATE);
    let pcm = [silence(0.5), tone(1.0, 8000.0, 220.0), silence(1.0)].concat();
    let mut events = vec![];
    for c in pcm.chunks((RATE * 30 / 1000 * 2) as usize) {
        events.extend(vad.feed(c));
    }
    let k: Vec<_> = events
        .iter()
        .filter(|e| e.kind != "speech")
        .map(|e| e.kind.as_str())
        .collect();
    assert_eq!(k, ["start", "end"]);
    let end = events.iter().find(|e| e.kind == "end").unwrap();
    let secs = end.pcm.len() as f64 / 2.0 / RATE as f64;
    assert!(0.9 < secs && secs < 2.0);
}

#[test]
fn test_vad_wav_hangover_uses_actual_samples() {
    let rate = 22050;
    let chunk = (rate * 30 / 1000) as usize;
    let pcm = [b"\x00\x20".repeat(4 * chunk), vec![0; 2 * 17 * chunk]].concat();
    let mut vad = EnergyVAD::new(rate);
    let mut events = vec![];
    for c in pcm.chunks(2 * chunk) {
        events.extend(
            vad.feed(c)
                .into_iter()
                .filter(|e| e.kind != "speech")
                .map(|e| (e.kind, e.t)),
        );
    }
    let c = chunk as f64;
    assert_eq!(
        events,
        [
            ("start".to_string(), 4.0 * c / rate as f64),
            ("end".to_string(), 21.0 * c / rate as f64)
        ]
    );
}

#[test]
fn test_vad_counts_partial_milliseconds_at_thresholds() {
    let mut vad = EnergyVAD::new(44100);
    let voiced = b"\x00\x20";
    assert!(vad.feed(&voiced.repeat(3968)).is_empty()); // one sample short of 90 ms
    let start = vad.feed(voiced);
    assert_eq!((start[0].kind.as_str(), start[0].t), ("start", 0.09));
    let speech = vad.feed(&vec![0; 2 * 22049]); // one sample short of 500 ms
    assert_eq!(speech.len(), 1);
    assert_eq!(speech[0].kind, "speech");
    let k: Vec<_> = vad.feed(&[0, 0]).into_iter().map(|e| (e.kind, e.t)).collect();
    assert_eq!(k, [("speech".to_string(), 0.59), ("end".to_string(), 0.59)]);
}

#[test]
fn test_vad_flush_timestamp_includes_idle_samples() {
    let mut vad = EnergyVAD::new(RATE);
    for _ in 0..1000 {
        vad.feed(&[0; 34]);
    }
    vad.feed(&tone(0.09, 8000.0, 220.0));
    let end = vad.flush();
    assert_eq!(end[0].t, (17000.0 + 1440.0) / RATE as f64);
}

#[test]
fn test_empty_frame_does_not_reset_speech_onset_or_repeat_partial() {
    let mut vad = EnergyVAD {
        rate: 1000,
        start_ms: 20,
        ..EnergyVAD::default()
    };
    let pcm = b"\x00\x20".repeat(10);
    assert!(vad.feed(&pcm).is_empty());
    assert!(vad.feed(b"").is_empty());
    let start = vad.feed(&pcm);
    assert_eq!((start[0].kind.as_str(), start[0].t), ("start", 0.02));
    assert!(vad.feed(b"").is_empty());
    let end = vad.flush();
    assert_eq!(end[0].pcm, pcm.repeat(2));
}

#[test]
fn test_direct_vad_callers_still_receive_immutable_speech_snapshots() {
    let speech_pcm = b"\x00\x20".repeat(1600);
    let silence_pcm = vec![0u8; RATE as usize];
    let mut vad = EnergyVAD::new(RATE);
    assert_eq!(
        vad.feed(&speech_pcm)
            .iter()
            .map(|e| e.kind.as_str())
            .collect::<Vec<_>>(),
        ["start"]
    );
    let early = vad.feed(&speech_pcm);
    let rest = vad.feed(&silence_pcm);
    assert_eq!(
        (early[0].kind.as_str(), rest[0].kind.as_str(), rest[1].kind.as_str()),
        ("speech", "speech", "end")
    );
    assert_eq!(early[0].pcm, speech_pcm.repeat(2));
    assert_eq!(rest[0].pcm, [speech_pcm.repeat(2), silence_pcm.clone()].concat());
    assert_eq!(rest[1].pcm, rest[0].pcm);
}

/// Steady low-level noise for the noise-escape tests (the Python's `fan()` uses its own Gaussian RNG; this is the
/// integer noise of the fixtures, about -35 dBFS, which the recorded cases cover with the Python's own fan).
fn fan(seconds: f64, seed: u64) -> Vec<u8> {
    build(
        &json!([{"lcg": seed, "n": (RATE as f64 * seconds) as u64, "a": 1100}]),
        &Value::Null,
    )
}

#[test]
fn test_a_fan_after_speech_ends_the_utterance() {
    let pcm = [silence(0.3), tone(1.0, 8000.0, 220.0), fan(4.0, 3)].concat();
    let events = boundaries(&pcm, &mut EnergyVAD::new(RATE), 40);
    assert_eq!(kinds(&events), ["start", "end"]);
    let end = events[1].1;
    assert!((1.3 + 0.7..=1.3 + 0.9).contains(&end), "{events:?}"); // the escape, not the 20 s cap
    let more = [pcm.clone(), tone(1.0, 8000.0, 220.0), fan(2.0, 4)].concat();
    let events = boundaries(&more, &mut EnergyVAD::new(RATE), 40);
    assert_eq!(kinds(&events), ["start", "end", "start", "end"], "{events:?}");
    let held = boundaries(
        &pcm,
        &mut EnergyVAD {
            noise_escape_ms: 0,
            ..EnergyVAD::new(RATE)
        },
        40,
    );
    assert_eq!(kinds(&held), ["start"]);
}

#[test]
fn test_silence_still_ends_after_the_hangover() {
    let events = boundaries(
        &[silence(0.3), tone(1.0, 8000.0, 220.0), silence(1.5)].concat(),
        &mut EnergyVAD::new(RATE),
        40,
    );
    assert_eq!(kinds(&events), ["start", "end"]);
    assert!((1.3 + 0.48..=1.3 + 0.56).contains(&events[1].1));
}

fn syllables(seconds: f64, amp: f64) -> Vec<u8> {
    let n = (RATE as f64 * seconds) as usize;
    let pi = std::f64::consts::PI;
    (0..n)
        .flat_map(|i| {
            let x = i as f64;
            let env = 0.15 + 0.85 * (pi * 4.0 * x / RATE as f64).sin().abs();
            ((amp * env * (2.0 * pi * 220.0 * x / RATE as f64).sin()) as i16).to_le_bytes()
        })
        .collect()
}

#[test]
fn test_softer_speech_is_not_taken_for_noise() {
    let pcm = [
        silence(0.3),
        tone(0.5, 8000.0, 220.0),
        syllables(1.5, 1600.0),
        silence(1.0),
    ]
    .concat();
    let events = boundaries(&pcm, &mut EnergyVAD::new(RATE), 40);
    assert_eq!(kinds(&events), ["start", "end"]);
    assert!(events[1].1 >= 0.3 + 0.5 + 1.5 + 0.48);
}

#[test]
fn test_speech_loud_sound_never_escapes() {
    let events = boundaries(
        &[silence(0.3), tone(2.0, 8000.0, 220.0), silence(1.0)].concat(),
        &mut EnergyVAD::new(RATE),
        40,
    );
    assert_eq!(kinds(&events), ["start", "end"]);
    assert!(events[1].1 >= 2.3 + 0.48);
}
