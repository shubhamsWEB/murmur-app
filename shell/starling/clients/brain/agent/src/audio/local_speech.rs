//! Port of src/starling/audio/local_speech.py (Starling @ e369e3e, MIT).
//!
//! Speech-to-text on this computer: a small catalog of open models (`parakeet:v3`, `canary:180m-flash`,
//! `whisper:small`, `whisper:turbo`). A model is fetched once, pinned to one revision and checked against the hashes
//! below; after that nothing leaves the machine to transcribe.
//!
//! The Python runs the models with ONNX Runtime through onnx-asr; here the app runs them (Murmur's own engine, behind
//! `LocalSpeechEngine`), and downloads go through the app's `ModelFetcher`. What is ported is the catalog, where the
//! files live, the install (copy or download, size and SHA-256 checked before a file appears under its name), the
//! language choice, and the one-model-at-a-time runner.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock, RwLock};

use super::stt::{STT, SttFailure, SttFuture};

pub const RATE: i64 = 16_000;
/// More is slower for Parakeet on the machines measured.
pub const THREADS: usize = 4;
pub const CHUNK: usize = 1 << 20;

/// `NO_RUNTIME`: no engine runs local models in this app.
pub const NO_RUNTIME: &str = "On-device speech is not part of this brain (the local-stt extra). Starling.dmg includes it; for a source install with Python 3.12 or 3.13, run in the Starling folder: make app";

/// `LocalSpeechError(message)`: the local model cannot run. The message is for the user.
pub fn local_speech_error(message: impl Into<String>) -> SttFailure {
    SttFailure::new("LocalSpeechError", message)
}

/// `LocalModel`: saved files are (saved name, name in the repo, bytes, sha256).
#[derive(Debug, Clone, PartialEq)]
pub struct LocalModel {
    pub folder: &'static str,
    pub repo: &'static str,
    pub revision: &'static str,
    pub files: &'static [(&'static str, &'static str, u64, &'static str)],
    /// onnx-asr's model type.
    pub kind: &'static str,
    /// The file name suffix onnx-asr looks for.
    pub variant: &'static str,
    /// Must be told the language, one of these; empty detects it.
    pub languages: &'static [&'static str],
}

/// `MODELS`, in the Python's order.
pub const MODELS: &[(&str, LocalModel)] = &[
    (
        "parakeet:v3",
        LocalModel {
            folder: "parakeet-tdt-0.6b-v3-int8",
            repo: "istupakov/parakeet-tdt-0.6b-v3-onnx",
            revision: "36f28a2de19134f6ff12d6fe9da639041b92ae7f",
            files: &[
                (
                    "config.json",
                    "config.json",
                    131,
                    "7bca5613d27a6afbd685bc7fed04a216e75370c5e62db1d14dbd97bbdc8b29cd",
                ),
                (
                    "vocab.txt",
                    "vocab.txt",
                    93939,
                    "d58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d",
                ),
                (
                    "decoder_joint-model.int8.onnx",
                    "decoder_joint-model.int8.onnx",
                    18202004,
                    "eea7483ee3d1a30375daedc8ed83e3960c91b098812127a0d99d1c8977667a70",
                ),
                (
                    "encoder-model.int8.onnx",
                    "encoder-model.int8.onnx",
                    652183999,
                    "6139d2fa7e1b086097b277c7149725edbab89cc7c7ae64b23c741be4055aff09",
                ),
            ],
            kind: "nemo-conformer-tdt",
            variant: "int8",
            languages: &[],
        },
    ),
    (
        "canary:180m-flash",
        LocalModel {
            folder: "canary-180m-flash-mix",
            repo: "istupakov/canary-180m-flash-onnx",
            revision: "a9b578f6113a23995e1e75224ead44db1582e74b",
            files: &[
                (
                    "config.json",
                    "config.json",
                    193,
                    "9aaa81c1b2c812b338e9ad4fbe008ce5e8f0dea54adcf7730b5409af0e494734",
                ),
                (
                    "vocab.txt",
                    "vocab.txt",
                    53555,
                    "2dae6fc7815f9640645e0c765522b278ee0cef49b482d91f6913e334628d3e77",
                ),
                (
                    "decoder-model.mix.onnx",
                    "decoder-model.int8.onnx",
                    85218444,
                    "e606b2a5560c1d6f2438c81bca47788ba2a23fa084d2175bb3671d164dc80a2a",
                ),
                (
                    "encoder-model.mix.onnx",
                    "encoder-model.onnx",
                    497039619,
                    "412ba7a5e2c8c4b925ac3a3d7c2447e631c4d19c7908311a0709c3db36eb051f",
                ),
            ],
            kind: "nemo-conformer-aed",
            variant: "mix",
            languages: &["en", "de", "es", "fr"],
        },
    ),
    (
        "whisper:small",
        LocalModel {
            folder: "whisper-small-quantized",
            repo: "onnx-community/whisper-small",
            revision: "36050c46d777d46dc4b5f43f6d90574fc38f8732",
            files: &[
                (
                    "config.json",
                    "config.json",
                    2227,
                    "457854d452f17661e197d74aee12b8e74fb75ba30ebfaa7426d0d61ea1e08a18",
                ),
                (
                    "vocab.json",
                    "vocab.json",
                    1036584,
                    "50d6a919f0a0601d56a04eb583c780d18553aa388254ba3158eb6a00f13e2c1a",
                ),
                (
                    "added_tokens.json",
                    "added_tokens.json",
                    34604,
                    "9715fd2243b6f06a5858b5e32950d2853f73dd5bc201aafcf76f5082a2d8acd1",
                ),
                (
                    "encoder_model_quantized.onnx",
                    "onnx/encoder_model_quantized.onnx",
                    92326160,
                    "a43a83f3c5361cd591cfa7c36f14b43cf7cb22f47a415cc14a8d557be800fa92",
                ),
                (
                    "decoder_model_merged_quantized.onnx",
                    "onnx/decoder_model_merged_quantized.onnx",
                    156750845,
                    "ec07c3cbb64172c39791e26ee870a65ac22b458c36722bfe2776b3dbf741e0c9",
                ),
            ],
            kind: "whisper",
            variant: "quantized",
            languages: &[],
        },
    ),
    (
        "whisper:turbo",
        LocalModel {
            folder: "whisper-large-v3-turbo-quantized",
            repo: "onnx-community/whisper-large-v3-turbo",
            revision: "360ebcde2559d60bb474678be3c1de9ef347d01a",
            files: &[
                (
                    "config.json",
                    "config.json",
                    1332,
                    "35cd83669f75bc2867f3b3a4461850392d5e308cd6ea951c3700539883c28df1",
                ),
                (
                    "vocab.json",
                    "vocab.json",
                    1036558,
                    "e2aa043ef015641d363d8288e7c241c85e36a5c761fb303598e0710233344387",
                ),
                (
                    "added_tokens.json",
                    "added_tokens.json",
                    34648,
                    "3c51f66c4c21f9e126970078f11ae77a78c74aee8df606ee9daba86e467108e0",
                ),
                (
                    "encoder_model_quantized.onnx",
                    "onnx/encoder_model_quantized.onnx",
                    644822195,
                    "d2f853dc3254fdc0079f55dd4433ea716ac98ec5574d3b475f288f2a77cebba9",
                ),
                (
                    "decoder_model_merged_quantized.onnx",
                    "onnx/decoder_model_merged_quantized.onnx",
                    439936716,
                    "61481bd3be3a445d5a4b9070e8f8b2c6cc4fbbbbdc9f0e7ed048a132b8b84e0d",
                ),
            ],
            kind: "whisper",
            variant: "quantized",
            languages: &[],
        },
    ),
];

pub const DEFAULT: &str = "parakeet:v3";

/// `MODELS[spec]`.
pub fn model(spec: &str) -> Option<&'static LocalModel> {
    MODELS.iter().find(|(s, _)| *s == spec).map(|(_, m)| m)
}

static MODELS_ROOT: RwLock<Option<PathBuf>> = RwLock::new(None);

/// Where the app keeps the models (the Python reads STARLING_MODELS_DIR, else the platform's folder).
pub fn set_models_root(root: Option<PathBuf>) {
    *MODELS_ROOT.write().unwrap_or_else(|e| e.into_inner()) = root;
}

/// `models_root()`: STARLING_MODELS_DIR (with ~), else ~/Library/Application Support/Starling/models on macOS and
/// ~/.starling/models elsewhere; `set_models_root` overrides it.
pub fn models_root() -> PathBuf {
    if let Some(r) = MODELS_ROOT.read().unwrap_or_else(|e| e.into_inner()).clone() {
        return r;
    }
    if let Some(r) = crate::config::Env::process()
        .get("STARLING_MODELS_DIR")
        .map(str::to_string)
        && !r.is_empty()
    {
        return crate::config::expanduser(Path::new(&r));
    }
    let home = crate::config::home_dir();
    if crate::platforms::sys_platform() == "darwin" {
        home.join("Library/Application Support/Starling/models")
    } else {
        home.join(".starling/models")
    }
}

/// `model_dir(spec)`.
pub fn model_dir(spec: &str) -> PathBuf {
    models_root().join(model(spec).map_or("", |m| m.folder))
}

/// `other_copies()`: model folders of another app that may hold the same files (Handy).
pub fn other_copies() -> Vec<PathBuf> {
    if crate::platforms::sys_platform() == "darwin" {
        vec![crate::config::home_dir().join("Library/Application Support/com.pais.handy/models")]
    } else {
        vec![]
    }
}

/// `installed(spec)`: sizes only (the hashes were checked when the files were written).
pub fn installed(spec: &str) -> bool {
    let (Some(m), folder) = (model(spec), model_dir(spec)) else {
        return false;
    };
    m.files
        .iter()
        .all(|(n, _, size, _)| std::fs::metadata(folder.join(n)).is_ok_and(|md| md.is_file() && md.len() == *size))
}

/// `problem(spec)`: why this model cannot run now and what to do about it, or None.
pub fn problem(spec: &str) -> Option<String> {
    let fix = format!("Download it in Settings > Voice, or run: starling speech-model install {spec}");
    if engine().is_none() {
        return Some(NO_RUNTIME.into());
    }
    if !installed(spec) {
        return Some(format!("The speech model {spec} is not downloaded. {fix}"));
    }
    None
}

/// Downloads for `install`: `get(url)` streams the body of a GET that follows redirects and has checked the status
/// (httpx's `raise_for_status`); Err is the httpx exception's class name ("ConnectError", "HTTPStatusError", ...).
pub trait ModelFetcher: Send + Sync {
    fn get(&self, url: &str) -> Result<ModelBody<'_>, String>;
}

/// A download's body, in chunks (an Err ends it with the httpx exception's class name).
pub type ModelBody<'a> = Box<dyn Iterator<Item = Result<Vec<u8>, String>> + 'a>;

fn os_error(prefix: &str, e: &std::io::Error) -> SttFailure {
    let s = e.to_string();
    let s = s.rfind(" (os error ").map_or(s.clone(), |i| s[..i].to_string());
    local_speech_error(format!("{prefix}: {s}"))
}

/// What saving one file came to: Ok(Ok(verified)), Ok(Err(download error class)) or Err(an OS error).
type Saved = Result<Result<bool, String>, SttFailure>;

/// `install(spec, progress, copies, http)`: copy or download the model. A file appears under its name only after its
/// hash matched, so a stopped download never looks installed.
pub fn install(
    spec: &str,
    progress: &mut dyn FnMut(f64),
    copies: Option<&[PathBuf]>,
    fetcher: &dyn ModelFetcher,
) -> Result<PathBuf, SttFailure> {
    let m = model(spec).ok_or_else(|| SttFailure::new("KeyError", starling_pycompat::text::repr(spec)))?;
    install_model(m, &model_dir(spec), progress, copies, fetcher)
}

/// `install` for a model of the caller's (tests; the app's own catalog).
pub fn install_model(
    m: &LocalModel,
    folder: &Path,
    progress: &mut dyn FnMut(f64),
    copies: Option<&[PathBuf]>,
    fetcher: &dyn ModelFetcher,
) -> Result<PathBuf, SttFailure> {
    use std::sync::atomic::{AtomicU64, Ordering};
    static PARTS: AtomicU64 = AtomicU64::new(0);
    std::fs::create_dir_all(folder).map_err(|e| os_error("Cannot create the speech model folder", &e))?;
    let total: u64 = m.files.iter().map(|f| f.2).sum();
    let mut done = 0u64;
    let others = copies.map(|c| c.to_vec()).unwrap_or_else(other_copies);
    for (name, remote, size, sha) in m.files {
        let target = folder.join(name);
        // tempfile.mkstemp: a part file of this writer's own, so overlapping installs keep each download intact.
        let mut save = |chunks: &mut dyn Iterator<Item = Result<Vec<u8>, String>>| -> Saved {
            let n = PARTS.fetch_add(1, Ordering::SeqCst);
            let part = folder.join(format!("{name}.{}-{n}.part", std::process::id()));
            let result = (|| -> Result<Result<bool, String>, std::io::Error> {
                use std::io::Write;
                let mut f = std::fs::File::create(&part)?;
                let mut digest = super::sha256::Sha256::new();
                let mut got = 0u64;
                for chunk in chunks {
                    let chunk = match chunk {
                        Ok(c) => c,
                        Err(e) => return Ok(Err(e)),
                    };
                    got += chunk.len() as u64;
                    if got > *size {
                        return Ok(Ok(false));
                    }
                    f.write_all(&chunk)?;
                    digest.update(&chunk);
                    progress(((done + got) as f64 / total as f64).min(1.0));
                }
                if digest.hex() != *sha {
                    return Ok(Ok(false));
                }
                std::fs::rename(&part, &target)?;
                Ok(Ok(true))
            })();
            let _ = std::fs::remove_file(&part);
            result.map_err(|e| os_error("Cannot save the speech model", &e))
        };
        let mut sources = vec![target.clone()];
        sources.extend(others.iter().map(|d| d.join(m.folder).join(remote)));
        let mut ok = false;
        for p in &sources {
            if std::fs::metadata(p).is_ok_and(|md| md.is_file() && md.len() == *size) {
                let file = std::fs::File::open(p).map_err(|e| os_error("Cannot save the speech model", &e))?;
                let mut reader = read_chunks(file);
                if save(&mut reader)?.unwrap_or(false) {
                    ok = true;
                    break;
                }
            }
        }
        if !ok {
            let url = format!("https://huggingface.co/{}/resolve/{}/{remote}", m.repo, m.revision);
            let failed = |kind: String| {
                local_speech_error(format!(
                    "Download failed ({kind}). Check your connection and try again."
                ))
            };
            let mut body = fetcher.get(&url).map_err(failed)?;
            ok = save(&mut body)?.map_err(failed)?;
        }
        if !ok {
            return Err(local_speech_error(format!(
                "The downloaded file {name} is not the expected one. Try again."
            )));
        }
        done += size;
    }
    Ok(folder.to_path_buf())
}

fn read_chunks(mut f: std::fs::File) -> impl Iterator<Item = Result<Vec<u8>, String>> {
    std::iter::from_fn(move || {
        use std::io::Read;
        let mut buf = vec![0u8; CHUNK];
        match f.read(&mut buf) {
            Ok(0) => None,
            Ok(n) => {
                buf.truncate(n);
                Some(Ok(buf))
            }
            Err(e) => Some(Err(e.to_string())),
        }
    })
}

/// `remove(spec)`.
pub fn remove(spec: &str) -> Result<(), SttFailure> {
    let folder = model_dir(spec);
    match std::fs::remove_dir_all(&folder) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound && !folder.exists() => Ok(()),
        Err(e) => Err(os_error("Cannot remove the speech model", &e)),
    }
}

static PREFERRED: RwLock<Vec<String>> = RwLock::new(Vec::new());

/// The system's preferred languages (macOS: NSLocale.preferredLanguages), given by the app.
pub fn set_preferred_languages(tags: Vec<String>) {
    *PREFERRED.write().unwrap_or_else(|e| e.into_inner()) = tags;
}

/// What `language()` reads, in order: STARLING_SPEECH_LANGUAGE, the preferred languages, LANG.
pub fn wanted_languages() -> Vec<String> {
    let mut w = vec![std::env::var("STARLING_SPEECH_LANGUAGE").unwrap_or_default()];
    w.extend(PREFERRED.read().unwrap_or_else(|e| e.into_inner()).iter().cloned());
    w.push(std::env::var("LANG").unwrap_or_default());
    w
}

/// `language(supported)`: the user's first preferred language the model knows, else its first.
pub fn language(supported: &[&str], wanted: &[String]) -> String {
    for tag in wanted {
        let t = tag.replace('_', "-");
        let code = starling_pycompat::text::lower(t.split('-').next().unwrap_or(""));
        if supported.contains(&code.as_str()) {
            return code;
        }
    }
    supported.first().map_or(String::new(), |s| s.to_string())
}

/// The language the model is told for one utterance: the request's when the model knows it, else the one chosen when
/// it was loaded (`Model.options`); None for a model that detects the language itself.
pub fn language_option(spec: &str, hint: &str, default: Option<&str>) -> Option<String> {
    let m = model(spec)?;
    if m.languages.is_empty() {
        return None;
    }
    if m.languages.contains(&hint) {
        return Some(hint.to_string());
    }
    default.map(String::from)
}

/// A loaded model (the Python's `Model`): `transcribe(pcm, rate, language)` on PCM16 at any rate (the engine
/// resamples to 16 kHz); `language` is the one to tell it (`language_option`), None to let it detect.
pub trait LoadedModel: Send {
    fn spec(&self) -> &str;
    fn transcribe(&mut self, pcm: &[u8], rate: i64, language: Option<&str>) -> Result<String, SttFailure>;
}

/// What runs local models: Murmur's engine (Parakeet and the rest). `load` reads the files in `folder`.
pub trait LocalSpeechEngine: Send + Sync {
    fn load(&self, spec: &str, folder: &Path) -> Result<Box<dyn LoadedModel>, SttFailure>;
}

static ENGINE: RwLock<Option<Arc<dyn LocalSpeechEngine>>> = RwLock::new(None);

/// The app's engine for local models (None: `NO_RUNTIME`).
pub fn set_engine(e: Option<Arc<dyn LocalSpeechEngine>>) {
    *ENGINE.write().unwrap_or_else(|e| e.into_inner()) = e;
}

fn engine() -> Option<Arc<dyn LocalSpeechEngine>> {
    ENGINE.read().unwrap_or_else(|e| e.into_inner()).clone()
}

/// `_model` and `_lock`: one load, and one utterance at a time. With the model, the language chosen when it loaded.
type Current = Option<(Box<dyn LoadedModel>, Option<String>)>;

fn current() -> &'static Mutex<Current> {
    static M: OnceLock<Mutex<Current>> = OnceLock::new();
    M.get_or_init(|| Mutex::new(None))
}

/// `_run(spec, pcm, rate, language_hint)`: loads the model if another (or none) is loaded, then transcribes; `None`
/// only loads.
pub fn run(spec: &str, pcm: Option<&[u8]>, rate: i64, language_hint: &str) -> Result<String, SttFailure> {
    let mut cur = current().lock().unwrap_or_else(|e| e.into_inner());
    if cur.as_ref().is_none_or(|(x, _)| x.spec() != spec) {
        if let Some(why) = problem(spec) {
            return Err(local_speech_error(why));
        }
        *cur = None; // free the other one first
        let e = engine().ok_or_else(|| local_speech_error(NO_RUNTIME))?;
        let loaded = e.load(spec, &model_dir(spec))?;
        let default = model(spec)
            .filter(|m| !m.languages.is_empty())
            .map(|m| language(m.languages, &wanted_languages()));
        *cur = Some((loaded, default));
    }
    let Some(p) = pcm else { return Ok(String::new()) };
    // Under a tenth of a second at 16 kHz (after resampling): nothing to recognize.
    let n = p.len() / 2;
    let resampled = if rate != RATE && n > 0 {
        ((n as i128 * RATE as i128) / rate as i128) as usize
    } else {
        n
    };
    if resampled < (RATE / 10) as usize {
        return Ok(String::new());
    }
    let (m, default) = cur.as_mut().unwrap();
    // The loaded model is shared: the request's language applies to this utterance only.
    let lang = language_option(spec, language_hint, default.as_deref());
    Ok(starling_pycompat::text::strip(&m.transcribe(p, rate, lang.as_deref())?).to_string())
}

/// Lets go of the loaded model (tests; the app when memory is short).
pub fn unload() {
    *current().lock().unwrap_or_else(|e| e.into_inner()) = None;
}

/// `preload(spec)`: load the model in the background, so the first request does not wait.
pub fn preload(spec: &str) {
    if problem(spec).is_none() {
        let s = spec.to_string();
        std::thread::Builder::new()
            .name("speech-model".into())
            .spawn(move || run(&s, None, RATE, ""))
            .ok();
    }
}

/// `LocalTranscription(spec, language_hint)`.
pub struct LocalTranscription {
    pub name: String,
    pub language_hint: String,
    pub last_ms: Mutex<f64>,
}

impl LocalTranscription {
    pub fn new(spec: &str, language_hint: &str) -> LocalTranscription {
        LocalTranscription {
            name: spec.into(),
            language_hint: language_hint.into(),
            last_ms: Mutex::new(0.0),
        }
    }

    /// `warm()`: load the model now (seconds), so the first request does not wait.
    pub async fn warm(&self) -> Result<(), SttFailure> {
        let spec = self.name.clone();
        tokio::task::spawn_blocking(move || run(&spec, None, RATE, ""))
            .await
            .map_err(|e| local_speech_error(e.to_string()))?
            .map(|_| ())
    }
}

impl STT for LocalTranscription {
    fn as_any(&self) -> Option<&dyn std::any::Any> {
        Some(self)
    }

    fn name(&self) -> String {
        self.name.clone()
    }

    fn transcribe<'a>(&'a self, pcm: &'a [u8], rate: i64) -> SttFuture<'a> {
        Box::pin(async move {
            let t0 = super::early::perf_counter();
            let (spec, hint, pcm) = (self.name.clone(), self.language_hint.clone(), pcm.to_vec());
            let text = tokio::task::spawn_blocking(move || run(&spec, Some(&pcm), rate, &hint))
                .await
                .map_err(|e| local_speech_error(e.to_string()))??;
            *self.last_ms.lock().unwrap_or_else(|e| e.into_inner()) = (super::early::perf_counter() - t0) * 1000.0;
            Ok(text)
        })
    }
}
