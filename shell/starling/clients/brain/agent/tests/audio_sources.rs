//! src/audio/sources.rs held to tests/fixtures/audio_sources.json (recorded from the Python's audio/sources.py by
//! docs/starling-port/recorders/audio_sources.py), plus the Python's own tests (test_audio_cli.py's WAV, resample,
//! home-path and VAD-over-a-file tests).

mod audio_support;

use std::sync::{Arc, Mutex};

use audio_support::{b64, fixture, fnv};
use starling_brain::audio::sources::{
    CHUNK_MS, MicSink, Microphone, mic_chunks, read_wav, read_wav_bytes, resample, wav_bytes, wav_chunks, write_wav,
};
use starling_brain::audio::vad::EnergyVAD;
use futures_util::StreamExt;
use serde_json::{Value, json};

fn outcome(r: Result<(Vec<u8>, i64), starling_brain::audio::sources::WavError>) -> Value {
    match r {
        Ok((pcm, rate)) => json!({"len": pcm.len(), "hash": fnv(&pcm), "rate": rate}),
        Err(e) => json!({"error": [e.type_name, e.message]}),
    }
}

#[test]
fn read_wav_matches_python() {
    let f = fixture("audio_sources");
    let reads = f["reads"].as_array().unwrap();
    assert!(reads.len() > 300);
    for r in reads {
        let blob = b64(r[0].as_str().unwrap());
        assert_eq!(outcome(read_wav_bytes(&blob)), r[1], "{}", r[0]);
    }
    assert_eq!(f["chunk_ms"], json!(CHUNK_MS));
}

#[test]
fn write_wav_matches_python() {
    let f = fixture("audio_sources");
    for w in f["writes"].as_array().unwrap() {
        let pcm = b64(w[0].as_str().unwrap());
        let got = match wav_bytes(&pcm, w[1].as_i64().unwrap()) {
            Ok(b) => json!({"len": b.len(), "hash": fnv(&b)}),
            Err(e) => json!({"error": [e.type_name, e.message]}),
        };
        assert_eq!(got, w[2], "{}", w[1]);
    }
}

#[test]
fn resample_matches_python() {
    let f = fixture("audio_sources");
    let cases = f["resample"].as_array().unwrap();
    assert!(cases.len() > 400);
    for c in cases {
        let pcm = b64(c[0].as_str().unwrap());
        let out = resample(&pcm, c[1].as_i64().unwrap(), c[2].as_i64().unwrap());
        assert_eq!(
            json!([out.len(), fnv(&out)]),
            json!([c[3], c[4]]),
            "{} -> {} ({} bytes)",
            c[1],
            c[2],
            pcm.len()
        );
    }
}

fn tone(seconds: f64) -> Vec<u8> {
    let n = (16000.0 * seconds) as usize;
    (0..n)
        .flat_map(|i| ((8000.0 * (2.0 * std::f64::consts::PI * 220.0 * i as f64 / 16000.0).sin()) as i16).to_le_bytes())
        .collect()
}

fn tmp() -> std::path::PathBuf {
    let d = std::env::temp_dir().join(format!("ffb-audio-{}-{}", std::process::id(), rand_suffix()));
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn rand_suffix() -> u64 {
    use std::sync::atomic::{AtomicU64, Ordering};
    static N: AtomicU64 = AtomicU64::new(0);
    N.fetch_add(1, Ordering::SeqCst)
}

#[test]
fn test_wav_roundtrip_and_resample() {
    let d = tmp();
    let path = d.join("a.wav");
    write_wav(&path, &tone(0.2), 16000).unwrap();
    let (pcm, rate) = read_wav(&path).unwrap();
    assert_eq!((rate, pcm.len()), (16000, tone(0.2).len()));
    assert!((resample(&pcm, 16000, 24000).len() as f64 / 2.0 - 0.2 * 24000.0).abs() <= 2.0);
}

#[tokio::test]
async fn test_vad_wav_hangover_uses_actual_samples() {
    let d = tmp();
    let rate = 22050;
    let chunk = (rate * 30 / 1000) as usize; // 661 samples, slightly less than 30 ms
    let path = d.join("speech.wav");
    write_wav(
        &path,
        &[b"\x00\x20".repeat(4 * chunk), vec![0; 2 * 17 * chunk]].concat(),
        rate,
    )
    .unwrap();
    let mut vad = EnergyVAD::new(rate);
    let mut events = vec![];
    let mut chunks = wav_chunks(path.to_str().unwrap(), false, CHUNK_MS);
    while let Some(c) = chunks.next().await {
        let (pcm, _) = c.unwrap();
        events.extend(
            vad.feed(&pcm)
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

#[tokio::test]
async fn test_voice_file_home_paths_and_missing_file() {
    // The home folder is the crate's (config::set_home_dir), so no environment is touched.
    let d = tmp();
    let home = d.join("Test 名");
    std::fs::create_dir_all(&home).unwrap();
    starling_brain::config::set_home_dir(Some(home.clone()));
    let tone01 = tone(0.01);
    write_wav(&home.join("voice sample.wav"), &tone01, 16000).unwrap();
    write_wav(&home.join("request.wav"), &tone01, 16000).unwrap();
    for arg in ["~/voice sample.wav", "~/request.wav"] {
        let got: Vec<_> = wav_chunks(arg, false, CHUNK_MS).collect().await;
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].as_ref().unwrap(), &(tone01.clone(), 16000));
    }
    std::fs::remove_file(home.join("request.wav")).unwrap();
    let got: Vec<_> = wav_chunks("~/request.wav", false, CHUNK_MS).collect().await;
    let err = got[0].as_ref().unwrap_err().to_string();
    // The user's spelling, not the expanded home path.
    assert_eq!(err, "[Errno 2] No such file or directory: '~/request.wav'");
    starling_brain::config::set_home_dir(None);
}

struct FakeMic(Mutex<Option<MicSink>>);

impl Microphone for FakeMic {
    fn start(&self, rate: i64, blocksize: i64, sink: MicSink) -> Result<Box<dyn Send>, String> {
        assert_eq!((rate, blocksize), (16000, 480));
        *self.0.lock().unwrap() = Some(sink);
        Ok(Box::new(()))
    }
}

#[tokio::test]
async fn mic_chunks_yield_what_the_microphone_delivers() {
    let mic = Arc::new(FakeMic(Mutex::new(None)));
    let mut s = mic_chunks(mic.clone(), 16000, CHUNK_MS).unwrap();
    (mic.0.lock().unwrap().as_ref().unwrap())(vec![1, 2, 3, 4]);
    assert_eq!(s.next().await.unwrap().unwrap(), (vec![1, 2, 3, 4], 16000));
}
