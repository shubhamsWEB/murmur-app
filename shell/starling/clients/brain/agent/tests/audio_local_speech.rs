//! src/audio/local_speech.rs (and sha256.rs) held to tests/fixtures/audio_local_speech.json (recorded from the
//! Python's audio/local_speech.py by docs/starling-port/recorders/audio_local_speech.py), plus the Python's own tests
//! (test_local_speech.py's install tests, test_canary_language.py) with a fake engine and fake downloads.

mod audio_support;

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use audio_support::{b64, fixture};
use starling_brain::audio::local_speech::*;
use starling_brain::audio::sha256::Sha256;
use starling_brain::audio::stt::{SttFailure, make_stt};
use starling_brain::config::Config;
use serde_json::{Value, json};

fn sha(b: &[u8]) -> String {
    let mut h = Sha256::new();
    h.update(b);
    h.hex()
}

#[test]
fn catalog_sha256_and_language_match_python() {
    let f = fixture("audio_local_speech");
    let ours: Vec<Value> = MODELS
        .iter()
        .map(|(s, m)| {
            json!([
                s,
                m.folder,
                m.repo,
                m.revision,
                m.files
                    .iter()
                    .map(|(n, r, size, sha)| json!([n, r, size, sha]))
                    .collect::<Vec<_>>(),
                m.kind,
                m.variant,
                m.languages
            ])
        })
        .collect();
    assert_eq!(Value::Array(ours), f["models"]);
    for c in f["sha256"].as_array().unwrap() {
        let b = b64(c[0].as_str().unwrap());
        assert_eq!(sha(&b), c[1].as_str().unwrap());
        // Fed in pieces too.
        let mut h = Sha256::new();
        for piece in b.chunks(7) {
            h.update(piece);
        }
        assert_eq!(h.hex(), c[1].as_str().unwrap());
    }
    for c in f["languages"].as_array().unwrap() {
        let supported: Vec<&str> = c[0].as_array().unwrap().iter().map(|v| v.as_str().unwrap()).collect();
        let wanted: Vec<String> = c[1]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().to_string())
            .collect();
        assert_eq!(language(&supported, &wanted), c[2].as_str().unwrap(), "{c}");
    }
    assert_eq!(
        (RATE, DEFAULT),
        (f["RATE"].as_i64().unwrap(), f["DEFAULT"].as_str().unwrap())
    );
}

/// test_local_speech.py's `web()`: serves files by the last part of the URL, 404 for the rest.
struct Web(HashMap<String, Vec<u8>>, Mutex<Vec<String>>);

impl ModelFetcher for Web {
    fn get(&self, url: &str) -> Result<ModelBody<'_>, String> {
        self.1.lock().unwrap().push(url.to_string());
        let name = url.rsplit('/').next().unwrap();
        match self.0.get(name) {
            Some(d) => Ok(Box::new(
                d.chunks(1000).map(|c| Ok(c.to_vec())).collect::<Vec<_>>().into_iter(),
            )),
            None => Err("HTTPStatusError".into()),
        }
    }
}

fn tiny() -> (LocalModel, HashMap<String, Vec<u8>>) {
    let data: HashMap<String, Vec<u8>> = [
        ("a.onnx".to_string(), b"a".repeat(5000)),
        ("vocab.txt".to_string(), b"b".repeat(10)),
    ]
    .into();
    let files: Vec<(&'static str, &'static str, u64, &'static str)> = vec![
        (
            "a.onnx",
            "onnx/a.onnx",
            5000,
            Box::leak(sha(&data["a.onnx"]).into_boxed_str()),
        ),
        (
            "vocab.txt",
            "vocab.txt",
            10,
            Box::leak(sha(&data["vocab.txt"]).into_boxed_str()),
        ),
    ];
    let m = LocalModel {
        folder: "tiny",
        repo: "org/tiny",
        revision: "abc123",
        files: Box::leak(files.into_boxed_slice()),
        kind: "whisper",
        variant: "int8",
        languages: &[],
    };
    (m, data)
}

fn tmp(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("ffb-ls-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn installed_in(m: &LocalModel, folder: &Path) -> bool {
    m.files
        .iter()
        .all(|(n, _, size, _)| std::fs::metadata(folder.join(n)).is_ok_and(|md| md.len() == *size))
}

fn parts_left(folder: &Path) -> usize {
    std::fs::read_dir(folder).map_or(0, |d| {
        d.filter(|e| e.as_ref().unwrap().path().extension().is_some_and(|x| x == "part"))
            .count()
    })
}

#[test]
fn test_install_downloads_a_pinned_revision_and_reports_progress() {
    let (m, data) = tiny();
    let folder = tmp("dl").join("tiny");
    let web = Web(data.clone(), Mutex::default());
    let mut steps = vec![];
    assert!(!installed_in(&m, &folder));
    let got = install_model(&m, &folder, &mut |p| steps.push(p), Some(&[]), &web).unwrap();
    assert!(installed_in(&m, &got) && std::fs::read(got.join("a.onnx")).unwrap() == data["a.onnx"]);
    assert!(
        web.1
            .lock()
            .unwrap()
            .iter()
            .all(|u| u.starts_with("https://huggingface.co/org/tiny/resolve/abc123/"))
    );
    assert!(steps.windows(2).all(|w| w[0] <= w[1]) && *steps.last().unwrap() == 1.0);
}

#[test]
fn test_overlapping_speech_installs_keep_each_download_intact() {
    let (m, data) = tiny();
    let folder = tmp("overlap").join("tiny");
    let web = Web(data.clone(), Mutex::default());
    let mut second: Option<PathBuf> = None;
    let first = install_model(
        &m,
        &folder,
        &mut |_| {
            if second.is_none() {
                // Pause the first write while the other installer completes.
                let other = Web(data.clone(), Mutex::default());
                second = Some(install_model(&m, &folder, &mut |_| {}, Some(&[]), &other).unwrap());
            }
        },
        Some(&[]),
        &web,
    )
    .unwrap();
    assert_eq!(Some(first.clone()), second);
    for (n, d) in &data {
        assert_eq!(&std::fs::read(first.join(n)).unwrap(), d);
    }
    assert_eq!(parts_left(&first), 0);
}

#[test]
fn test_a_wrong_or_failed_download_never_looks_installed() {
    let (m, data) = tiny();
    let folder = tmp("wrong").join("tiny");
    let mut bad = data.clone();
    bad.insert("a.onnx".into(), b"x".repeat(5000));
    let e = install_model(&m, &folder, &mut |_| {}, Some(&[]), &Web(bad, Mutex::default())).unwrap_err();
    assert!(e.message.contains("not the expected"), "{e}");
    let only_a: HashMap<String, Vec<u8>> = [("a.onnx".to_string(), data["a.onnx"].clone())].into();
    let e = install_model(&m, &folder, &mut |_| {}, Some(&[]), &Web(only_a, Mutex::default())).unwrap_err();
    assert!(e.message.contains("Download failed (HTTPStatusError)"), "{e}");
    assert!(!installed_in(&m, &folder) && parts_left(&folder) == 0);
}

#[test]
fn test_install_reuses_a_verified_copy() {
    let (m, data) = tiny();
    let d = tmp("copy");
    let other = d.join("other");
    std::fs::create_dir_all(other.join("tiny/onnx")).unwrap();
    std::fs::write(other.join("tiny/onnx/a.onnx"), &data["a.onnx"]).unwrap();
    std::fs::write(other.join("tiny/vocab.txt"), b"z".repeat(10)).unwrap(); // right size, wrong content
    let web = Web(data, Mutex::default());
    let folder = install_model(&m, &d.join("models/tiny"), &mut |_| {}, Some(&[other]), &web).unwrap();
    assert!(installed_in(&m, &folder));
    let names: Vec<String> = web
        .1
        .lock()
        .unwrap()
        .iter()
        .map(|u| u.rsplit('/').next().unwrap().to_string())
        .collect();
    assert_eq!(names, ["vocab.txt"]);
}

#[test]
fn test_the_catalog_is_pinned_and_each_spec_makes_a_recognizer() {
    for (spec, m) in MODELS {
        assert!(m.revision.len() == 40 && m.files.iter().all(|f| f.3.len() == 64 && f.2 > 0));
        assert_eq!(make_stt(spec, &Config::default()).unwrap().name(), *spec);
    }
    let folders: std::collections::HashSet<_> = MODELS.iter().map(|(_, m)| m.folder).collect();
    assert_eq!(folders.len(), MODELS.len());
}

/// onnx-asr stand-in: records each load and the language each utterance was told.
#[derive(Default)]
struct Runtime {
    loads: Mutex<usize>,
    languages: Arc<Mutex<Vec<Option<String>>>>,
}

struct Loaded(String, Arc<Mutex<Vec<Option<String>>>>);

impl LoadedModel for Loaded {
    fn spec(&self) -> &str {
        &self.0
    }
    fn transcribe(&mut self, _pcm: &[u8], _rate: i64, language: Option<&str>) -> Result<String, SttFailure> {
        self.1.lock().unwrap().push(language.map(String::from));
        Ok(" test ".into())
    }
}

impl LocalSpeechEngine for Runtime {
    fn load(&self, spec: &str, _folder: &Path) -> Result<Box<dyn LoadedModel>, SttFailure> {
        *self.loads.lock().unwrap() += 1;
        Ok(Box::new(Loaded(spec.into(), self.languages.clone())))
    }
}

/// Every model "installed" (sparse files of the right sizes) and a fake runtime; the user's language is English.
fn runtime() -> Arc<Runtime> {
    let root = tmp("runtime");
    for (spec, m) in MODELS {
        let _ = spec;
        let folder = root.join(m.folder);
        std::fs::create_dir_all(&folder).unwrap();
        for (n, _, size, _) in m.files {
            std::fs::File::create(folder.join(n)).unwrap().set_len(*size).unwrap();
        }
    }
    set_models_root(Some(root));
    set_preferred_languages(vec!["en".into()]);
    unload();
    let rt = Arc::new(Runtime::default());
    set_engine(Some(rt.clone()));
    rt
}

const CANARY: &str = "canary:180m-flash";
const PCM: [u8; 6400] = [0; 6400];

async fn recognize(spec: &str, code: &str) -> String {
    let stt = make_stt(
        spec,
        &Config {
            stt_language: code.into(),
            ..Config::default()
        },
    )
    .unwrap();
    stt.transcribe(&PCM, RATE).await.unwrap()
}

#[tokio::test]
async fn test_canary_language_choices() {
    // test_canary_uses_supported_language_or_system_default
    for (code, expected) in [
        ("fr-FR", "fr"),
        ("ES", "es"),
        ("de_DE", "de"),
        ("auto", "en"),
        ("ja", "en"),
    ] {
        let rt = runtime();
        assert_eq!(recognize(CANARY, code).await, "test");
        assert_eq!(
            rt.languages.lock().unwrap().last().unwrap().as_deref(),
            Some(expected),
            "{code}"
        );
    }
    // test_preloaded_model_does_not_keep_another_requests_language
    let rt = runtime();
    run(CANARY, None, RATE, "").unwrap();
    for code in ["fr", "es", "", "fr"] {
        recognize(CANARY, code).await;
    }
    assert_eq!(*rt.loads.lock().unwrap(), 1);
    let langs: Vec<_> = rt
        .languages
        .lock()
        .unwrap()
        .iter()
        .map(|l| l.clone().unwrap())
        .collect();
    assert_eq!(langs, ["fr", "es", "en", "fr"]);
    // test_auto_detecting_models_keep_their_own_language_detection
    for spec in ["parakeet:v3", "whisper:small", "whisper:turbo"] {
        let rt = runtime();
        recognize(spec, "fr").await;
        assert_eq!(*rt.languages.lock().unwrap(), [None], "{spec}");
    }
    // Without a runtime: the user is told why.
    set_engine(None);
    unload();
    let stt = make_stt("parakeet:v3", &Config::default()).unwrap();
    let e = stt.transcribe(&PCM, RATE).await.unwrap_err();
    assert_eq!(e.to_string(), NO_RUNTIME);
    set_models_root(None);
}
