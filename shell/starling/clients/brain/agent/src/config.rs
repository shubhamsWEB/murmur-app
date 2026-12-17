//! Port of src/starling/config.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Typed configuration from TOML + environment + CLI overrides.
//!
//! Lookup order (later wins): defaults, ~/.config/starling/config.toml,
//! ./starling.toml, environment (STARLING_*), CLI flags. The
//! working-directory file may not set keys, endpoints or safety settings
//! (CWD_CONFIG_UNTRUSTED).
//!
//! API keys are never stored in config. Config only names the environment
//! variable that holds each key, so `secret-run exec --use NAME` style injection
//! works without the key touching disk.
//!
//! Murmur keeps its own settings, so the file locations are the embedding app's to choose: [`config_paths`] (the
//! user config and the working-directory config), [`home_dir`] (`Path.home()`, which also places the default
//! `data_dir`) and the environment ([`Env`], the process's by default) can all be set. Every default, rule and
//! message is the Python's.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use starling_pycompat::text::{digit_value, lower, repr, strip};
use serde_json::{Map, Value, json};

use crate::open_links::urlparse::{ip_address, urlsplit};

// ---------------------------------------------------------------- environment

static APP_SETTINGS_ONLY: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// Murmur: keys and URLs come from the app only (its Keychain / Credential Manager and its settings), as the Mac's
/// empty `environment` does: [`Env::process`] then leaves out `STARLING_*` variables (base URLs and switches) and every
/// key-shaped variable (`*_API_KEY`, `*_KEY`, `*_TOKEN`, `*_SECRET`), so `OPENAI_API_KEY` or
/// `STARLING_OPENAI_BASE_URL` in Murmur's environment change nothing. Proxy settings still apply. Off by default.
pub fn set_app_settings_only(on: bool) {
    APP_SETTINGS_ONLY.store(on, std::sync::atomic::Ordering::SeqCst);
}

/// A variable that would override the app's own keys or URLs.
pub fn overrides_app(name: &str) -> bool {
    let up = name.to_uppercase();
    up.starts_with("STARLING_") || crate::redact::secret_suffix(&up)
}

/// The environment variables a call reads (`os.environ`). [`Env::process`] is this process's; tests and apps
/// that keep keys elsewhere build their own. On Windows names compare without case and list in upper case, as
/// `os.environ` does there.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Env {
    vars: Vec<(String, String)>,
}

impl Env {
    /// This process's environment now (names or values that are not Unicode are left out). With
    /// [`set_app_settings_only`] on, without the variables that would override the app's own keys and URLs.
    pub fn process() -> Env {
        let only_app = APP_SETTINGS_ONLY.load(std::sync::atomic::Ordering::SeqCst);
        Env::from_pairs(
            std::env::vars_os()
                .filter_map(|(k, v)| Some((k.into_string().ok()?, v.into_string().ok()?)))
                .filter(|(k, _)| !only_app || !overrides_app(k)),
        )
    }

    pub fn from_pairs<K: Into<String>, V: Into<String>>(pairs: impl IntoIterator<Item = (K, V)>) -> Env {
        let mut env = Env::default();
        for (k, v) in pairs {
            env.set(&k.into(), &v.into());
        }
        env
    }

    pub fn empty() -> Env {
        Env::default()
    }

    fn key(name: &str) -> String {
        if cfg!(windows) {
            name.to_uppercase()
        } else {
            name.to_string()
        }
    }

    /// `os.environ.get(name)`.
    pub fn get(&self, name: &str) -> Option<&str> {
        let k = Env::key(name);
        self.vars.iter().find(|(n, _)| *n == k).map(|(_, v)| v.as_str())
    }

    pub fn set(&mut self, name: &str, value: &str) {
        let k = Env::key(name);
        match self.vars.iter_mut().find(|(n, _)| *n == k) {
            Some(p) => p.1 = value.to_string(),
            None => self.vars.push((k, value.to_string())),
        }
    }

    pub fn remove(&mut self, name: &str) {
        let k = Env::key(name);
        self.vars.retain(|(n, _)| *n != k);
    }

    pub fn with(mut self, name: &str, value: &str) -> Env {
        self.set(name, value);
        self
    }

    pub fn without(mut self, name: &str) -> Env {
        self.remove(name);
        self
    }

    /// Variable names, in order.
    pub fn names(&self) -> impl Iterator<Item = &str> {
        self.vars.iter().map(|(n, _)| n.as_str())
    }

    pub fn items(&self) -> impl Iterator<Item = (&str, &str)> {
        self.vars.iter().map(|(n, v)| (n.as_str(), v.as_str()))
    }
}

// ------------------------------------------------------------------ constants

/// vendor -> env var names tried in order
pub const DEFAULT_KEY_ENVS: &[(&str, &[&str])] = &[
    ("openai", &["OPENAI_API_KEY"]),
    ("anthropic", &["ANTHROPIC_API_KEY", "CLAUDE_API_KEY"]),
    ("gemini", &["GEMINI_API_KEY", "GOOGLE_API_KEY"]),
    ("openrouter", &["OPENROUTER_API_KEY"]),
    ("deepseek", &["DEEPSEEK_API_KEY"]),
    ("vercel", &["AI_GATEWAY_API_KEY"]),
    ("openai-compatible", &["OPENAI_COMPATIBLE_API_KEY"]),
    ("deepgram", &["DEEPGRAM_API_KEY"]),
    ("typesafe", &["TYPESAFE_API_KEY"]),
    ("dashscope", &["DASHSCOPE_API_KEY"]),
    // Bearer key of a dexter-server started with DEXTER_SERVER_KEY (optional).
    ("dexter", &["STARLING_DEXTER_KEY"]),
];

pub const DEFAULT_BASE_URLS: &[(&str, &str)] = &[
    ("openai", "https://api.openai.com/v1"),
    ("anthropic", "https://api.anthropic.com/v1"),
    ("gemini", "https://generativelanguage.googleapis.com/v1beta"),
    ("openrouter", "https://openrouter.ai/api/v1"),
    ("deepseek", "https://api.deepseek.com"),
    ("vercel", "https://ai-gateway.vercel.sh/v1"),
    ("ollama", "http://localhost:11434/v1"),
    ("lmstudio", "http://localhost:1234/v1"),
    ("vllm", "http://localhost:8000/v1"),
    ("openai-compatible", "http://localhost:8000/v1"),
    // Local Whisper server for speech-to-text (README: Voice that stays on your Mac). Loopback only:
    // audio/stt.py refuses any other host.
    ("whisper-local", "http://127.0.0.1:8178/v1"),
];

pub const STARLING_ENVS: &[(&str, &str)] = &[
    ("STARLING_POINTER", "pointer"),
    ("STARLING_DEXTER_URL", "dexter_url"),
    ("STARLING_POINTER_GUARD_BOX", "pointer_guard_box"),
    ("STARLING_DEXTER_ALLOW_CLEARTEXT", "dexter_allow_cleartext"),
];

/// `CWD_CONFIG`: the working-directory config, as a relative path.
pub const CWD_CONFIG: &str = "starling.toml";

/// A config file in the working directory can ride along with a cloned repo.
/// It may not reroute API traffic, screen frames or voice (provider, stt,
/// live_provider, grounder, decider), pick which env vars are
/// read as keys, weaken the safety check, or choose a program to run (codex_bin).
/// The user config and an explicit --config path keep full trust; environment
/// variables still apply.
pub const CWD_CONFIG_UNTRUSTED: &[&str] = &[
    "base_urls",
    "keys",
    "key_envs",
    "decider",
    "risk_check",
    "risk_threshold",
    "risk_timeout_s",
    "risk_fast_path",
    "confirmations",
    "pointer",
    "dexter_url",
    "dexter_allow_cleartext",
    "codex_bin",
    // Where the screen and the voice go: a cloned repo must not pick
    // another company than the one the user chose.
    "provider",
    "stt",
    "stt_early",
    // Live mode streams screen frames and the microphone to live_provider,
    // and sends screen crops to the grounder.
    "live_provider",
    "grounder",
    // Session logs and run records: a cloned repo must not turn logging on
    // or point it into a folder it controls, where it could be committed.
    "data_dir",
    "runs_dir",
    "log_sessions",
    // Which display is captured, and the frame guard's allowed box.
    "display",
    "pointer_guard_box",
    // Per-app notes go into the planner prompt: a user who turned them off
    // keeps them off whatever a cloned repo says.
    "app_notes",
    // Sent as-is to OpenAI-compatible servers: on a paid endpoint a higher
    // effort bills more reasoning tokens, so a cloned repo may not raise it.
    "reasoning_effort",
];

/// Turn limits when the user has not set max_turns. Drive tasks often need
/// more than six turns: 4 of 14 real Drive runs stopped at 6 before finishing.
/// The repeat detector and Esc twice still stop a run that goes nowhere.
pub const DEFAULT_MAX_TURNS: i64 = 6;
pub const DRIVE_MAX_TURNS: i64 = 10;

// ------------------------------------------------------------- file locations

static HOME: Mutex<Option<PathBuf>> = Mutex::new(None);
static PATHS: Mutex<Option<Vec<PathBuf>>> = Mutex::new(None);

/// Use `home` as `Path.home()` (None: the environment's again).
pub fn set_home_dir(home: Option<PathBuf>) {
    *HOME.lock().unwrap_or_else(|e| e.into_inner()) = home;
}

/// `Path.home()`: the app's choice, else HOME (USERPROFILE on Windows).
pub fn home_dir() -> PathBuf {
    if let Some(h) = HOME.lock().unwrap_or_else(|e| e.into_inner()).clone() {
        return h;
    }
    let var = if cfg!(windows) { "USERPROFILE" } else { "HOME" };
    std::env::var_os(var)
        .filter(|v| !v.is_empty())
        .map_or_else(|| PathBuf::from("."), PathBuf::from)
}

/// `Path(p).expanduser()`: a leading `~` is the home folder.
pub fn expanduser(p: &Path) -> PathBuf {
    let s = p.to_string_lossy();
    if s == "~" {
        return home_dir();
    }
    if let Some(rest) = s
        .strip_prefix("~/")
        .or_else(|| s.strip_prefix("~\\").filter(|_| cfg!(windows)))
    {
        return home_dir().join(rest);
    }
    p.to_path_buf()
}

/// Use these files instead of CONFIG_PATHS (None: the defaults again). A path equal to [`CWD_CONFIG`] is read as
/// the working-directory config, with its limits.
pub fn set_config_paths(paths: Option<Vec<PathBuf>>) {
    *PATHS.lock().unwrap_or_else(|e| e.into_inner()) = paths;
}

/// `CONFIG_PATHS`: ~/.config/starling/config.toml and ./starling.toml, unless the app chose others.
pub fn config_paths() -> Vec<PathBuf> {
    if let Some(p) = PATHS.lock().unwrap_or_else(|e| e.into_inner()).clone() {
        return p;
    }
    vec![
        home_dir().join(".config").join("starling").join("config.toml"),
        PathBuf::from(CWD_CONFIG),
    ]
}

// -------------------------------------------------------------------- URLs

/// "[::1]" as written in a URL, "localhost." as a fully qualified name: is this host this computer?
pub fn is_loopback(host: Option<&str>) -> bool {
    let Some(host) = host.filter(|h| !h.is_empty()) else {
        return false;
    };
    let name = lower(host.trim_matches(['[', ']']));
    let name = name.trim_end_matches('.');
    if name == "localhost" {
        return true;
    }
    // Any other name may resolve off this Mac. ::ffff:127.0.0.1 is 127.0.0.1.
    ip_address(name).is_ok_and(|ip| ip.is_loopback())
}

/// `proxy=` for websockets' connect: None (direct) for a loopback host, so
/// a local server never sends its key and frames through a proxy (as the
/// HTTP clients and dexter do); Some(true) (the system proxy) otherwise. Err: urlsplit's ValueError.
pub fn ws_proxy(url: &str) -> Result<Option<bool>, String> {
    let host = urlsplit(url)?.hostname();
    Ok(if is_loopback(host.as_deref()) { None } else { Some(true) })
}

/// Err for a provider URL that would leak keys or screenshots.
///
/// Keys and frames go to this URL. Credentials in the URL end up in logs, and
/// cleartext http to another host sends both over the network unencrypted.
/// The error never echoes the URL, which may hold a credential.
pub fn check_base_url(vendor: &str, url: &str) -> Result<(), String> {
    check_base_url_in(vendor, url, &Env::process())
}

pub fn check_base_url_in(vendor: &str, url: &str, env: &Env) -> Result<(), String> {
    let v = repr(vendor);
    let parts = urlsplit(url).map_err(|_| format!("base URL for {v} is not a valid URL"))?;
    let host = parts.hostname();
    parts
        .port()
        .map_err(|_| format!("base URL for {v} is not a valid URL"))?;
    if parts.username().is_some() || parts.password().is_some() || parts.netloc.contains('@') {
        return Err(format!("base URL for {v} must not contain credentials"));
    }
    let Some(host) = host.filter(|_| parts.scheme == "http" || parts.scheme == "https") else {
        return Err(format!("base URL for {v} must be an http:// or https:// URL"));
    };
    let cleartext_ok = env.get("STARLING_ALLOW_CLEARTEXT_BASE_URL") == Some("1");
    if parts.scheme == "http" && !is_loopback(Some(&host)) && !cleartext_ok {
        return Err(format!(
            "base URL for {v} uses cleartext http:// to {}, which would send keys and screenshots \
             unencrypted; use https://, an SSH tunnel to a local port, or set STARLING_ALLOW_CLEARTEXT_BASE_URL=1",
            repr(&host)
        ));
    }
    Ok(())
}

// ------------------------------------------------------------------- Config

#[derive(Debug, Clone, PartialEq)]
pub struct Config {
    pub provider: String,
    pub decider: String,
    pub dry_run: bool,

    // capture
    pub max_edge: i64,
    pub fps: f64,
    pub jpeg_quality: i64,
    /// mean abs diff (0..255) on a small gray thumbnail
    pub change_threshold: f64,
    /// keep a frame at least this often even if unchanged
    pub heartbeat_s: f64,
    pub ring_size: i64,
    /// 0 = display under the cursor, else CGDirectDisplayID index (1-based)
    pub display: i64,
    pub exclude_bundle_ids: Vec<String>,

    // brain
    /// 0: the mode's default, DRIVE_MAX_TURNS in Drive (and a live terminal
    /// run), DEFAULT_MAX_TURNS otherwise. Any other value, from the config
    /// file, STARLING_MAX_TURNS or --max-turns, is used in every mode.
    pub max_turns: i64,
    pub max_seconds: f64,
    pub max_tokens: i64,
    pub frames_per_turn: i64,
    pub app_response_timeout_s: f64,
    /// how the planner writes X Y: auto (per provider) | pixels | norm1000
    pub coordinate_space: String,

    // safety
    /// normalized 0..1; at or above needs confirmation
    pub risk_threshold: f64,
    pub risk_timeout_s: f64,
    /// "mutating" | "off"
    pub risk_check: String,
    /// First tier of the risk check: `press #N` on, or `type #N` of one plain
    /// line into, an ordinary named text field of the accessibility table
    /// skips the decider call; pixel lines never do (docs/safety.md layer 4).
    /// False: every mutating command waits for the decider.
    pub risk_fast_path: bool,
    /// Ask before irreversible, high-risk actions (send, delete, pay,
    /// credentials). False: never ask; deny rules still apply. A client can
    /// turn it off per session (session.create `confirmations: false`).
    pub confirmations: bool,

    // pointer lane: the planner writes `point "Click the Apply button"` and a
    // pointer model does the mouse work. Off unless set. STARLING_POINTER and
    // STARLING_DEXTER_URL set these from the environment.
    /// "" | "dexter" | "dexter:ws://host:port/ws"
    pub pointer: String,
    pub dexter_url: String,
    pub pointer_max_seconds: f64,
    /// When the screen does not show the effect, Dexter presses again. Cap it.
    pub pointer_max_presses: i64,
    /// "x0,y0,x1,y1" in frame pixels (with a target app the frame is the app
    /// crop, so these are crop-relative): refuse any frame lit outside this box
    /// (privacy.check). For benches and tests against one fixture app.
    pub pointer_guard_box: String,
    /// ws:// to a host that is not this Mac is refused unless this is set.
    pub dexter_allow_cleartext: bool,

    // voice
    /// "whisper-local" keeps the audio on this Mac
    pub stt: String,
    /// Spoken language as an ISO 639-1 code ("es", "fr", "pt-BR" -> "pt"); ""
    /// = detect. Sent to the transcription call and named in the planner prompt.
    pub stt_language: String,
    pub partial_every_s: f64,
    /// Start transcribing in the pause before push to talk is released (or the
    /// VAD closes an utterance), so the transcript is ready sooner
    /// (audio/early.py). "auto": only when speech-to-text stays on this
    /// computer; "on": any vendor (a cloud service may be called twice); "off".
    pub stt_early: String,

    // live mode (README: Live mode)
    pub live_provider: String,
    /// "" = AX only
    pub grounder: String,
    /// end-of-speech silence before the live model answers
    pub live_silence_ms: i64,

    /// ChatGPT plan (provider "chatgpt:"): runs the user's own Codex CLI. Off
    /// unless that provider is picked. "" = find a trusted `codex` in the usual
    /// install folders, then absolute PATH folders; else an absolute path. Never
    /// installed or downloaded by Starling, and never set by ./starling.toml.
    pub codex_bin: String,
    /// reasoning effort per planner turn; "" = the model's default
    pub codex_effort: String,

    /// Ollama: thinking is off by default so thinking models
    /// answer with command lines fast. [ollama] think = true keeps it on for
    /// every model; think = ["qwen3-vl:8b"] keeps it on for those models only.
    pub ollama: Map<String, Value>,
    /// OpenAI-compatible servers (openai-compatible, lmstudio, vllm, and
    /// ollama with thinking kept on): sent as `reasoning_effort` when set, e.g.
    /// "none" to turn thinking off on a server that thinks by default. "" =
    /// not sent. OpenRouter, DeepSeek and Vercel never send it.
    pub reasoning_effort: String,

    // storage
    pub runs_dir: String,
    /// serve: write one JSONL timing log per app session to runs_dir
    pub log_sessions: bool,
    pub data_dir: String,
    /// Per-app notes (data_dir/app-notes.json, `starling notes`): sent to the
    /// model only for the app they are written for. False: never sent. A
    /// client can turn them off per session (session.create `app_notes: false`).
    pub app_notes: bool,

    pub key_envs: BTreeMap<String, Vec<String>>,
    pub base_urls: BTreeMap<String, String>,
}

impl Default for Config {
    fn default() -> Self {
        Config {
            provider: "openrouter:google/gemini-3.1-flash-lite".into(),
            decider: "openai:gpt-6-luna".into(),
            dry_run: true,
            max_edge: 1280,
            fps: 4.0,
            jpeg_quality: 70,
            change_threshold: 1.5,
            heartbeat_s: 2.0,
            ring_size: 8,
            display: 0,
            exclude_bundle_ids: vec![],
            max_turns: 0,
            max_seconds: 120.0,
            max_tokens: 600,
            frames_per_turn: 1,
            app_response_timeout_s: 1.5,
            coordinate_space: "auto".into(),
            risk_threshold: 0.6,
            risk_timeout_s: 2.5,
            risk_check: "mutating".into(),
            risk_fast_path: true,
            confirmations: true,
            pointer: String::new(),
            dexter_url: String::new(),
            pointer_max_seconds: 20.0,
            pointer_max_presses: 2,
            pointer_guard_box: String::new(),
            dexter_allow_cleartext: false,
            stt: "openai:gpt-4o-mini-transcribe".into(),
            stt_language: String::new(),
            partial_every_s: 1.0,
            stt_early: "auto".into(),
            live_provider: "gemini-live:gemini-4-live".into(),
            grounder: "gemini-computer-use:gemini-3.5-flash-lite".into(),
            live_silence_ms: 300,
            codex_bin: String::new(),
            codex_effort: "low".into(),
            ollama: Map::new(),
            reasoning_effort: String::new(),
            runs_dir: "runs".into(),
            log_sessions: false,
            data_dir: home_dir().join(".starling").to_string_lossy().into_owned(),
            app_notes: true,
            key_envs: DEFAULT_KEY_ENVS
                .iter()
                .map(|(k, v)| (k.to_string(), v.iter().map(|s| s.to_string()).collect()))
                .collect(),
            base_urls: DEFAULT_BASE_URLS
                .iter()
                .map(|(k, v)| (k.to_string(), v.to_string()))
                .collect(),
        }
    }
}

/// The field names, in the dataclass's order (`dataclasses.fields(Config)`).
pub const FIELDS: &[&str] = &[
    "provider",
    "decider",
    "dry_run",
    "max_edge",
    "fps",
    "jpeg_quality",
    "change_threshold",
    "heartbeat_s",
    "ring_size",
    "display",
    "exclude_bundle_ids",
    "max_turns",
    "max_seconds",
    "max_tokens",
    "frames_per_turn",
    "app_response_timeout_s",
    "coordinate_space",
    "risk_threshold",
    "risk_timeout_s",
    "risk_check",
    "risk_fast_path",
    "confirmations",
    "pointer",
    "dexter_url",
    "pointer_max_seconds",
    "pointer_max_presses",
    "pointer_guard_box",
    "dexter_allow_cleartext",
    "stt",
    "stt_language",
    "partial_every_s",
    "stt_early",
    "live_provider",
    "grounder",
    "live_silence_ms",
    "codex_bin",
    "codex_effort",
    "ollama",
    "reasoning_effort",
    "runs_dir",
    "log_sessions",
    "data_dir",
    "app_notes",
    "key_envs",
    "base_urls",
];

/// A config value as Python sees it: what TOML, JSON overrides and the fields hold.
#[derive(Debug, Clone, PartialEq)]
pub enum ConfigValue {
    Bool(bool),
    Int(i64),
    Float(f64),
    Str(String),
    List(Vec<ConfigValue>),
    Table(Vec<(String, ConfigValue)>),
    /// A value Python has no field type for (a TOML date or time), with its repr.
    Other(String),
}

impl ConfigValue {
    /// `repr(value)`.
    pub fn repr(&self) -> String {
        match self {
            ConfigValue::Bool(true) => "True".into(),
            ConfigValue::Bool(false) => "False".into(),
            ConfigValue::Int(i) => i.to_string(),
            ConfigValue::Float(f) => crate::telemetry::float_repr(*f),
            ConfigValue::Str(s) => repr(s),
            ConfigValue::List(items) => format!(
                "[{}]",
                items.iter().map(ConfigValue::repr).collect::<Vec<_>>().join(", ")
            ),
            ConfigValue::Table(items) => format!(
                "{{{}}}",
                items
                    .iter()
                    .map(|(k, v)| format!("{}: {}", repr(k), v.repr()))
                    .collect::<Vec<_>>()
                    .join(", ")
            ),
            ConfigValue::Other(r) => r.clone(),
        }
    }

    pub fn from_json(v: &Value) -> Option<ConfigValue> {
        Some(match v {
            Value::Null => return None,
            Value::Bool(b) => ConfigValue::Bool(*b),
            Value::Number(n) => match n.as_i64() {
                Some(i) => ConfigValue::Int(i),
                None => ConfigValue::Float(n.as_f64()?),
            },
            Value::String(s) => ConfigValue::Str(s.clone()),
            Value::Array(a) => ConfigValue::List(a.iter().filter_map(ConfigValue::from_json).collect()),
            Value::Object(o) => ConfigValue::Table(
                o.iter()
                    .filter_map(|(k, v)| Some((k.clone(), ConfigValue::from_json(v)?)))
                    .collect(),
            ),
        })
    }

    pub fn from_toml(v: &toml::Value) -> ConfigValue {
        match v {
            toml::Value::String(s) => ConfigValue::Str(s.clone()),
            toml::Value::Integer(i) => ConfigValue::Int(*i),
            toml::Value::Float(f) => ConfigValue::Float(*f),
            toml::Value::Boolean(b) => ConfigValue::Bool(*b),
            toml::Value::Datetime(d) => ConfigValue::Other(datetime_repr(d)),
            toml::Value::Array(a) => ConfigValue::List(a.iter().map(ConfigValue::from_toml).collect()),
            toml::Value::Table(t) => {
                ConfigValue::Table(t.iter().map(|(k, v)| (k.clone(), ConfigValue::from_toml(v))).collect())
            }
        }
    }

    pub fn to_json(&self) -> Value {
        match self {
            ConfigValue::Bool(b) => json!(b),
            ConfigValue::Int(i) => json!(i),
            ConfigValue::Float(f) => json!(f),
            ConfigValue::Str(s) => json!(s),
            ConfigValue::List(items) => Value::Array(items.iter().map(ConfigValue::to_json).collect()),
            ConfigValue::Table(items) => Value::Object(items.iter().map(|(k, v)| (k.clone(), v.to_json())).collect()),
            ConfigValue::Other(r) => json!(r),
        }
    }

    fn as_str(&self) -> Option<&str> {
        match self {
            ConfigValue::Str(s) => Some(s),
            _ => None,
        }
    }

    fn strings(&self) -> Option<Vec<String>> {
        match self {
            ConfigValue::List(items) => items.iter().map(|i| i.as_str().map(str::to_string)).collect(),
            _ => None,
        }
    }
}

/// `repr()` of the `datetime` value tomllib reads a TOML date or time as.
pub fn datetime_repr(d: &toml::value::Datetime) -> String {
    let time = |t: &toml::value::Time| {
        let sec = t.second.unwrap_or(0);
        let micro = t.nanosecond.unwrap_or(0) / 1000;
        let mut parts = vec![t.hour.to_string(), t.minute.to_string()];
        if sec != 0 || micro != 0 {
            parts.push(sec.to_string());
        }
        if micro != 0 {
            parts.push(micro.to_string());
        }
        parts
    };
    let tz = |o: &toml::value::Offset| match o {
        toml::value::Offset::Z | toml::value::Offset::Custom { minutes: 0 } => "datetime.timezone.utc".to_string(),
        toml::value::Offset::Custom { minutes } => {
            let total = *minutes as i64 * 60;
            let days = total.div_euclid(86_400);
            let seconds = total.rem_euclid(86_400);
            let delta = if days != 0 {
                format!("days={days}, seconds={seconds}")
            } else {
                format!("seconds={seconds}")
            };
            format!("datetime.timezone(datetime.timedelta({delta}))")
        }
    };
    match (&d.date, &d.time) {
        (Some(date), None) => format!("datetime.date({}, {}, {})", date.year, date.month, date.day),
        (None, Some(t)) => format!("datetime.time({})", time(t).join(", ")),
        (Some(date), Some(t)) => {
            let mut parts = vec![date.year.to_string(), date.month.to_string(), date.day.to_string()];
            parts.extend(time(t));
            if let Some(o) = &d.offset {
                parts.push(format!("tzinfo={}", tz(o)));
            }
            format!("datetime.datetime({})", parts.join(", "))
        }
        (None, None) => d.to_string(),
    }
}

/// A config file that could not be opened or parsed, or a value no field takes (Python's ConfigError and the
/// ValueErrors of `_checked`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConfigError(pub String);

impl std::fmt::Display for ConfigError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for ConfigError {}

impl Config {
    // ---- secrets (never stored, read from env at call time) ----
    pub fn api_key(&self, vendor: &str) -> Option<String> {
        self.api_key_in(vendor, &Env::process())
    }

    pub fn api_key_in(&self, vendor: &str, env: &Env) -> Option<String> {
        self.key_envs
            .get(vendor)?
            .iter()
            .find_map(|name| env.get(name).filter(|v| !v.is_empty()).map(str::to_string))
    }

    /// Name of the env var that supplies the key (never the value).
    pub fn api_key_source(&self, vendor: &str) -> Option<String> {
        self.api_key_source_in(vendor, &Env::process())
    }

    pub fn api_key_source_in(&self, vendor: &str, env: &Env) -> Option<String> {
        self.key_envs
            .get(vendor)?
            .iter()
            .find(|name| env.get(name).is_some_and(|v| !v.is_empty()))
            .cloned()
    }

    pub fn base_url(&self, vendor: &str) -> Result<String, String> {
        self.base_url_in(vendor, &Env::process())
    }

    pub fn base_url_in(&self, vendor: &str, env: &Env) -> Result<String, String> {
        let url = self.base_url_unchecked_in(vendor, env);
        if !url.is_empty() {
            check_base_url_in(vendor, &url, env)?;
        }
        Ok(url)
    }

    /// The configured URL before check_base_url. Only for callers with a
    /// stricter check of their own (whisper-local: loopback only, in
    /// audio/stt.loopback_url).
    pub fn base_url_unchecked(&self, vendor: &str) -> String {
        self.base_url_unchecked_in(vendor, &Env::process())
    }

    pub fn base_url_unchecked_in(&self, vendor: &str, env: &Env) -> String {
        let name = format!("STARLING_{}_BASE_URL", vendor.to_uppercase().replace('-', "_"));
        let url = env
            .get(&name)
            .filter(|v| !v.is_empty())
            .map(str::to_string)
            .or_else(|| self.base_urls.get(vendor).filter(|v| !v.is_empty()).cloned())
            .unwrap_or_default();
        url.trim_end_matches('/').to_string()
    }

    /// True when config keeps Ollama thinking on for `model`.
    pub fn ollama_think(&self, model: &str) -> bool {
        match self.ollama.get("think") {
            Some(Value::Array(models)) => models.iter().any(|m| m.as_str() == Some(model)),
            Some(Value::Bool(true)) => true,
            _ => false,
        }
    }

    pub fn set_key_env(&mut self, vendor: &str, env_name: &str) {
        crate::redact::remember_env(env_name); // its value is scrubbed from provider errors
        let envs = self.key_envs.entry(vendor.to_string()).or_default();
        envs.retain(|n| n != env_name);
        envs.insert(0, env_name.to_string());
    }

    /// The turn limit for a run in `mode` (dry-run, background, drive,
    /// guide). The user's own max_turns wins; otherwise Drive gets more
    /// turns than the other modes.
    pub fn turns_for(&self, mode: &str) -> i64 {
        if self.max_turns > 0 {
            return self.max_turns;
        }
        if mode == "drive" {
            DRIVE_MAX_TURNS
        } else {
            DEFAULT_MAX_TURNS
        }
    }

    /// Config for logs. Contains env var names only, never values.
    pub fn public_dict(&self) -> Value {
        Value::Object(
            FIELDS
                .iter()
                .map(|f| (f.to_string(), self.get(f).map_or(Value::Null, |v| v.to_json())))
                .collect(),
        )
    }

    /// `getattr(cfg, name)`.
    pub fn get(&self, name: &str) -> Option<ConfigValue> {
        use ConfigValue::*;
        let s = |v: &String| Str(v.clone());
        Some(match name {
            "provider" => s(&self.provider),
            "decider" => s(&self.decider),
            "dry_run" => Bool(self.dry_run),
            "max_edge" => Int(self.max_edge),
            "fps" => Float(self.fps),
            "jpeg_quality" => Int(self.jpeg_quality),
            "change_threshold" => Float(self.change_threshold),
            "heartbeat_s" => Float(self.heartbeat_s),
            "ring_size" => Int(self.ring_size),
            "display" => Int(self.display),
            "exclude_bundle_ids" => List(self.exclude_bundle_ids.iter().map(s).collect()),
            "max_turns" => Int(self.max_turns),
            "max_seconds" => Float(self.max_seconds),
            "max_tokens" => Int(self.max_tokens),
            "frames_per_turn" => Int(self.frames_per_turn),
            "app_response_timeout_s" => Float(self.app_response_timeout_s),
            "coordinate_space" => s(&self.coordinate_space),
            "risk_threshold" => Float(self.risk_threshold),
            "risk_timeout_s" => Float(self.risk_timeout_s),
            "risk_check" => s(&self.risk_check),
            "risk_fast_path" => Bool(self.risk_fast_path),
            "confirmations" => Bool(self.confirmations),
            "pointer" => s(&self.pointer),
            "dexter_url" => s(&self.dexter_url),
            "pointer_max_seconds" => Float(self.pointer_max_seconds),
            "pointer_max_presses" => Int(self.pointer_max_presses),
            "pointer_guard_box" => s(&self.pointer_guard_box),
            "dexter_allow_cleartext" => Bool(self.dexter_allow_cleartext),
            "stt" => s(&self.stt),
            "stt_language" => s(&self.stt_language),
            "partial_every_s" => Float(self.partial_every_s),
            "stt_early" => s(&self.stt_early),
            "live_provider" => s(&self.live_provider),
            "grounder" => s(&self.grounder),
            "live_silence_ms" => Int(self.live_silence_ms),
            "codex_bin" => s(&self.codex_bin),
            "codex_effort" => s(&self.codex_effort),
            "ollama" => ConfigValue::from_json(&Value::Object(self.ollama.clone()))?,
            "reasoning_effort" => s(&self.reasoning_effort),
            "runs_dir" => s(&self.runs_dir),
            "log_sessions" => Bool(self.log_sessions),
            "data_dir" => s(&self.data_dir),
            "app_notes" => Bool(self.app_notes),
            "key_envs" => Table(
                self.key_envs
                    .iter()
                    .map(|(k, v)| (k.clone(), List(v.iter().map(s).collect())))
                    .collect(),
            ),
            "base_urls" => Table(self.base_urls.iter().map(|(k, v)| (k.clone(), s(v))).collect()),
            _ => return None,
        })
    }

    /// `setattr(cfg, name, value)` for a value already checked against the field's type.
    fn set(&mut self, name: &str, value: ConfigValue) -> Result<(), ConfigError> {
        use ConfigValue::*;
        let bad = || ConfigError(format!("config {} cannot take {}", repr(name), value.repr()));
        macro_rules! put {
            ($field:ident, $pat:pat => $v:expr) => {{
                match value.clone() {
                    $pat => self.$field = $v,
                    _ => return Err(bad()),
                }
            }};
        }
        match name {
            "provider" => put!(provider, Str(v) => v),
            "decider" => put!(decider, Str(v) => v),
            "dry_run" => put!(dry_run, Bool(v) => v),
            "max_edge" => put!(max_edge, Int(v) => v),
            "fps" => put!(fps, Float(v) => v),
            "jpeg_quality" => put!(jpeg_quality, Int(v) => v),
            "change_threshold" => put!(change_threshold, Float(v) => v),
            "heartbeat_s" => put!(heartbeat_s, Float(v) => v),
            "ring_size" => put!(ring_size, Int(v) => v),
            "display" => put!(display, Int(v) => v),
            "exclude_bundle_ids" => self.exclude_bundle_ids = value.strings().ok_or_else(bad)?,
            "max_turns" => put!(max_turns, Int(v) => v),
            "max_seconds" => put!(max_seconds, Float(v) => v),
            "max_tokens" => put!(max_tokens, Int(v) => v),
            "frames_per_turn" => put!(frames_per_turn, Int(v) => v),
            "app_response_timeout_s" => put!(app_response_timeout_s, Float(v) => v),
            "coordinate_space" => put!(coordinate_space, Str(v) => v),
            "risk_threshold" => put!(risk_threshold, Float(v) => v),
            "risk_timeout_s" => put!(risk_timeout_s, Float(v) => v),
            "risk_check" => put!(risk_check, Str(v) => v),
            "risk_fast_path" => put!(risk_fast_path, Bool(v) => v),
            "confirmations" => put!(confirmations, Bool(v) => v),
            "pointer" => put!(pointer, Str(v) => v),
            "dexter_url" => put!(dexter_url, Str(v) => v),
            "pointer_max_seconds" => put!(pointer_max_seconds, Float(v) => v),
            "pointer_max_presses" => put!(pointer_max_presses, Int(v) => v),
            "pointer_guard_box" => put!(pointer_guard_box, Str(v) => v),
            "dexter_allow_cleartext" => put!(dexter_allow_cleartext, Bool(v) => v),
            "stt" => put!(stt, Str(v) => v),
            "stt_language" => put!(stt_language, Str(v) => v),
            "partial_every_s" => put!(partial_every_s, Float(v) => v),
            "stt_early" => put!(stt_early, Str(v) => v),
            "live_provider" => put!(live_provider, Str(v) => v),
            "grounder" => put!(grounder, Str(v) => v),
            "live_silence_ms" => put!(live_silence_ms, Int(v) => v),
            "codex_bin" => put!(codex_bin, Str(v) => v),
            "codex_effort" => put!(codex_effort, Str(v) => v),
            "ollama" => match value.to_json() {
                Value::Object(m) => self.ollama = m,
                _ => return Err(bad()),
            },
            "reasoning_effort" => put!(reasoning_effort, Str(v) => v),
            "runs_dir" => put!(runs_dir, Str(v) => v),
            "log_sessions" => put!(log_sessions, Bool(v) => v),
            "data_dir" => put!(data_dir, Str(v) => v),
            "app_notes" => put!(app_notes, Bool(v) => v),
            "key_envs" => {
                let Table(items) = value.clone() else { return Err(bad()) };
                let mut out = BTreeMap::new();
                for (vendor, names) in items {
                    // Python stores the table as written and iterates each value for env names: a string
                    // reads as its characters.
                    let names = match &names {
                        Str(s) => s.chars().map(|c| c.to_string()).collect(),
                        other => other.strings().ok_or_else(|| {
                            ConfigError(format!(
                                "config 'key_envs' must map each vendor to a list of names, got {}",
                                other.repr()
                            ))
                        })?,
                    };
                    out.insert(vendor, names);
                }
                self.key_envs = out;
            }
            "base_urls" => {
                let Table(items) = value.clone() else { return Err(bad()) };
                self.base_urls = items
                    .into_iter()
                    .map(|(k, v)| Some((k, v.as_str()?.to_string())))
                    .collect::<Option<_>>()
                    .ok_or_else(bad)?;
            }
            _ => return Err(bad()),
        }
        Ok(())
    }
}

/// Validate one TOML value against the field it sets.
///
/// tomllib keeps strings, numbers and booleans apart, so without this a
/// quoted number is stored as a str and only crashes where it is used
/// (range(max_turns + 1), deque(maxlen=...), asyncio.timeout(...),
/// risk >= threshold). Ints are allowed for float fields: TOML users write
/// fps = 4, not 4.0.
pub fn checked(key: &str, current: &ConfigValue, value: ConfigValue) -> Result<ConfigValue, ConfigError> {
    use ConfigValue::*;
    let (expected, ok, value) = match current {
        Bool(_) => ("a boolean", matches!(value, Bool(_)), value),
        Int(_) => ("an integer", matches!(value, Int(_)), value),
        Float(_) => match value {
            Int(i) => ("a number", true, Float(i as f64)),
            Float(f) => ("a number", true, Float(f)),
            other => ("a number", false, other),
        },
        Str(_) => ("a string", matches!(value, Str(_)), value),
        List(_) => ("a list of strings", value.strings().is_some(), value),
        Table(_) => ("a table", matches!(value, Table(_)), value),
        Other(_) => return Ok(value),
    };
    if !ok {
        return Err(ConfigError(format!(
            "config {} must be {expected}, got {}",
            repr(key),
            value.repr()
        )));
    }
    Ok(value)
}

/// [ollama] table: think = true | false | ["model", ...].
pub fn checked_ollama(value: &ConfigValue) -> Result<Map<String, Value>, ConfigError> {
    let ConfigValue::Table(items) = value else {
        return Err(ConfigError(format!(
            "config 'ollama' must be a table, got {}",
            value.repr()
        )));
    };
    let think = items
        .iter()
        .find(|(k, _)| k == "think")
        .map_or(ConfigValue::Bool(false), |(_, v)| v.clone());
    if !(matches!(think, ConfigValue::Bool(_)) || think.strings().is_some()) {
        return Err(ConfigError(format!(
            "config 'ollama.think' must be true, false or a list of model names, got {}",
            think.repr()
        )));
    }
    let mut unknown: Vec<&str> = items
        .iter()
        .map(|(k, _)| k.as_str())
        .filter(|k| *k != "think")
        .collect();
    unknown.sort();
    unknown.dedup();
    if !unknown.is_empty() {
        return Err(ConfigError(format!(
            "config 'ollama' has unknown keys: {}",
            unknown.join(", ")
        )));
    }
    match value.to_json() {
        Value::Object(m) => Ok(m),
        _ => Ok(Map::new()),
    }
}

fn apply(cfg: &mut Config, data: &[(String, ConfigValue)]) -> Result<(), ConfigError> {
    for (key, value) in data {
        let key = key.replace('-', "_");
        if key == "keys" || key == "base_urls" {
            let table = match value {
                ConfigValue::Table(items) if items.iter().all(|(_, v)| v.as_str().is_some()) => items,
                _ => return Err(ConfigError(format!("config {} must be a table of strings", repr(&key)))),
            };
            for (vendor, v) in table {
                let v = v.as_str().unwrap_or_default();
                if key == "keys" {
                    cfg.set_key_env(vendor, v);
                } else {
                    cfg.base_urls.insert(vendor.clone(), v.to_string());
                }
            }
        } else if key == "ollama" {
            for (k, v) in checked_ollama(value)? {
                cfg.ollama.insert(k, v);
            }
        } else if let Some(current) = cfg.get(&key) {
            let v = checked(&key, &current, value.clone())?;
            cfg.set(&key, v)?;
        }
    }
    Ok(())
}

/// Python's `int(raw)` for a str: whitespace around, a sign, decimal digits of any script, single underscores
/// between digits. A value beyond i64 (Python's ints have no limit) comes back as i64::MAX or i64::MIN.
pub fn py_int(raw: &str) -> Option<i64> {
    let s = strip(raw);
    let (neg, body) = match s.chars().next() {
        Some('-') => (true, &s[1..]),
        Some('+') => (false, &s[1..]),
        _ => (false, s),
    };
    let digits = py_digits(body)?;
    if digits.len() > 4_300 {
        return None;
    }
    let digits = digits.trim_start_matches('0');
    let big = if neg { i64::MIN } else { i64::MAX };
    if digits.len() > 30 {
        return Some(big);
    }
    let v: i128 = if digits.is_empty() { 0 } else { digits.parse().ok()? };
    let v = if neg { -v } else { v };
    Some(i64::try_from(v).unwrap_or(big))
}

/// The ASCII digits of `s`, or None unless it is digits with single underscores between them.
fn py_digits(s: &str) -> Option<String> {
    let chars: Vec<char> = s.chars().collect();
    if chars.is_empty() {
        return None;
    }
    let mut out = String::new();
    for (i, c) in chars.iter().enumerate() {
        if *c == '_' {
            let ok = i > 0
                && i + 1 < chars.len()
                && digit_value(chars[i - 1]).is_some()
                && digit_value(chars[i + 1]).is_some();
            if !ok {
                return None;
            }
            continue;
        }
        out.push(char::from_digit(digit_value(*c)?, 10)?);
    }
    Some(out)
}

/// Python's `float(raw)` for a str: whitespace around, digits of any script, underscores between digits,
/// exponents, "inf", "infinity", "nan".
pub fn py_float(raw: &str) -> Option<f64> {
    let s = strip(raw);
    if s.is_empty() {
        return None;
    }
    let low = s.to_ascii_lowercase();
    let unsigned = low.trim_start_matches(['+', '-']);
    if low.len() - unsigned.len() > 1 {
        return None;
    }
    if ["inf", "infinity", "nan"].contains(&unsigned) {
        return low.parse().ok();
    }
    let chars: Vec<char> = s.chars().collect();
    let mut ascii = String::new();
    for (i, c) in chars.iter().enumerate() {
        if *c == '_' {
            let ok = i > 0
                && i + 1 < chars.len()
                && digit_value(chars[i - 1]).is_some()
                && digit_value(chars[i + 1]).is_some();
            if !ok {
                return None;
            }
            continue;
        }
        match digit_value(*c) {
            Some(d) => ascii.push(char::from_digit(d, 10)?),
            None if matches!(c, '+' | '-' | '.' | 'e' | 'E') => ascii.push(*c),
            None => return None,
        }
    }
    // Rust's grammar is Python's for these characters: sign, digits, one point, an exponent.
    if !ascii.bytes().any(|b| b.is_ascii_digit()) {
        return None;
    }
    ascii.parse().ok()
}

/// `_coerce(current, raw, env)`: an environment variable's text as the field's type.
pub fn coerce(current: &ConfigValue, raw: &str, env: &str) -> Result<ConfigValue, ConfigError> {
    let name = if env.is_empty() { "value" } else { env };
    Ok(match current {
        ConfigValue::Bool(_) => ConfigValue::Bool(["1", "true", "yes", "on"].contains(&lower(raw).as_str())),
        ConfigValue::Int(_) => ConfigValue::Int(
            py_int(raw).ok_or_else(|| ConfigError(format!("{name} must be an integer, got {}", repr(raw))))?,
        ),
        ConfigValue::Float(_) => {
            let value =
                py_float(raw).ok_or_else(|| ConfigError(format!("{name} must be a number, got {}", repr(raw))))?;
            if !value.is_finite() {
                return Err(ConfigError(format!(
                    "{name} must be a finite number, got {}",
                    repr(raw)
                )));
            }
            ConfigValue::Float(value)
        }
        ConfigValue::List(_) => ConfigValue::List(
            raw.split(',')
                .filter(|p| !p.is_empty())
                .map(|p| ConfigValue::Str(p.to_string()))
                .collect(),
        ),
        _ => ConfigValue::Str(raw.to_string()),
    })
}

type WarnHook = Box<dyn Fn(&str) + Send + Sync>;
static WARN: Mutex<Option<WarnHook>> = Mutex::new(None);

/// Where config warnings go (None: stderr, as the Python prints them).
pub fn set_warn_hook(hook: Option<WarnHook>) {
    *WARN.lock().unwrap_or_else(|e| e.into_inner()) = hook;
}

fn warn(message: &str) {
    match WARN.lock().unwrap_or_else(|e| e.into_inner()).as_ref() {
        Some(hook) => hook(message),
        None => eprintln!("{message}"),
    }
}

/// Drop keys a working-directory config may not set, and say which.
fn untrusted(data: Vec<(String, ConfigValue)>) -> Vec<(String, ConfigValue)> {
    let dropped: Vec<String> = data
        .iter()
        .map(|(k, _)| k.clone())
        .filter(|k| CWD_CONFIG_UNTRUSTED.contains(&k.replace('-', "_").as_str()))
        .collect();
    if !dropped.is_empty() {
        warn(&format!(
            "warning: ignoring {} from ./starling.toml (a working-directory config may not change keys, endpoints \
             or safety checks; use the user config or --config)",
            dropped.join(", ")
        ));
    }
    data.into_iter().filter(|(k, _)| !dropped.contains(k)).collect()
}

/// A working-directory config may hide more apps from capture, never fewer:
/// its exclude_bundle_ids joins the trusted list instead of replacing it (an
/// empty list would otherwise show a password manager in frames again).
fn only_adds_exclusions(
    cfg: &Config,
    data: Vec<(String, ConfigValue)>,
) -> Result<Vec<(String, ConfigValue)>, ConfigError> {
    let mut out = vec![];
    for (key, value) in data {
        let value = if key.replace('-', "_") == "exclude_bundle_ids" {
            let trusted = cfg.exclude_bundle_ids.clone();
            let current = ConfigValue::List(trusted.iter().map(|s| ConfigValue::Str(s.clone())).collect());
            let more = checked("exclude_bundle_ids", &current, value)?
                .strings()
                .unwrap_or_default();
            let mut all = trusted.clone();
            all.extend(more.into_iter().filter(|b| !trusted.contains(b)));
            ConfigValue::List(all.into_iter().map(ConfigValue::Str).collect())
        } else {
            value
        };
        out.push((key, value));
    }
    Ok(out)
}

/// `bytes.decode("utf-8-sig")`, with Python's UnicodeDecodeError text.
fn decode_utf8_sig(bytes: &[u8]) -> Result<&str, String> {
    let b = bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(bytes);
    std::str::from_utf8(b).map_err(|e| {
        let start = e.valid_up_to();
        let first = b[start];
        let (reason, n) = match e.error_len() {
            None => ("unexpected end of data", b.len() - start),
            Some(n) if (0xC2..=0xF4).contains(&first) => ("invalid continuation byte", n),
            Some(n) => ("invalid start byte", n),
        };
        if n == 1 {
            format!("'utf-8' codec can't decode byte 0x{first:02x} in position {start}: {reason}")
        } else {
            format!(
                "'utf-8' codec can't decode bytes in position {start}-{}: {reason}",
                start + n - 1
            )
        }
    })
}

/// `OSError.strerror`: the OS's message without Rust's " (os error N)".
fn strerror(e: &std::io::Error) -> String {
    let s = e.to_string();
    match s.rfind(" (os error ") {
        Some(i) if s.ends_with(')') => s[..i].to_string(),
        _ => s,
    }
}

/// `tomllib.loads(text)`, read by the `toml` crate: the table in the file's order, or the parser's message.
pub fn toml_loads(text: &str) -> Result<Vec<(String, ConfigValue)>, String> {
    let table: toml::Table = text.parse().map_err(|e: toml::de::Error| e.message().to_string())?;
    Ok(table
        .iter()
        .map(|(k, v)| (k.clone(), ConfigValue::from_toml(v)))
        .collect())
}

fn read_toml(p: &Path) -> Result<Vec<(String, ConfigValue)>, String> {
    let bytes = std::fs::read(p).map_err(|e| strerror(&e))?;
    // Windows PowerShell 5.1 writes a leading BOM with -Encoding UTF8.
    toml_loads(decode_utf8_sig(&bytes)?)
}

/// `load_config(path, overrides)` with this process's environment and the config paths.
pub fn load_config(path: Option<&Path>, overrides: Option<&Map<String, Value>>) -> Result<Config, ConfigError> {
    load_config_in(path, overrides, &Env::process(), &config_paths(), Path::new(CWD_CONFIG))
}

/// `load_config` reading `env` as the environment and `paths` as CONFIG_PATHS, with `cwd_config` the one of them
/// that is the working-directory config (Python's `CWD_CONFIG`, `./starling.toml`), read with its limits.
pub fn load_config_in(
    path: Option<&Path>,
    overrides: Option<&Map<String, Value>>,
    env: &Env,
    paths: &[PathBuf],
    cwd_config: &Path,
) -> Result<Config, ConfigError> {
    let mut cfg = Config::default();
    let paths: Vec<PathBuf> = match path {
        Some(p) => vec![expanduser(p)],
        None => paths.to_vec(),
    };
    for p in &paths {
        if path.is_none() && !p.is_file() {
            continue;
        }
        let mut read = || -> Result<(), String> {
            let mut data = read_toml(p)?;
            if path.is_none() && p.as_path() == cwd_config {
                data = only_adds_exclusions(&cfg, untrusted(data)).map_err(|e| e.0)?;
            }
            apply(&mut cfg, &data).map_err(|e| e.0)
        };
        read().map_err(|detail| ConfigError(format!("cannot read config {}: {detail}", p.display())))?;
    }
    for f in FIELDS {
        let name = format!("STARLING_{}", f.to_uppercase());
        let Some(raw) = env.get(&name) else { continue };
        let current = cfg.get(f).unwrap_or(ConfigValue::Other(String::new()));
        if matches!(current, ConfigValue::Table(_)) {
            continue;
        }
        let v = coerce(&current, raw, &name)?;
        cfg.set(f, v)?;
    }
    for (name, field) in STARLING_ENVS {
        if let Some(raw) = env.get(name).filter(|v| !v.is_empty()) {
            let current = cfg.get(field).unwrap_or(ConfigValue::Other(String::new()));
            let v = coerce(&current, raw, name)?;
            cfg.set(field, v)?;
        }
    }
    if let Some(overrides) = overrides {
        let data: Vec<(String, ConfigValue)> = overrides
            .iter()
            .filter_map(|(k, v)| Some((k.clone(), ConfigValue::from_json(v)?)))
            .collect();
        apply(&mut cfg, &data)?;
    }
    // Path("") is the current directory. Only store notes, tasks or logs
    // there if the user chose it explicitly (e.g. ".").
    if strip(&cfg.data_dir).is_empty() {
        return Err(ConfigError(
            "data_dir cannot be blank (check STARLING_DATA_DIR or the config file)".into(),
        ));
    }
    if strip(&cfg.runs_dir).is_empty() {
        return Err(ConfigError(
            "runs_dir cannot be blank (check --runs-dir, STARLING_RUNS_DIR or the config file)".into(),
        ));
    }
    // A zero-length deque silently drops every frame. A turn needs at least one.
    // (i64::MAX stands for a value past sys.maxsize: see py_int.)
    if !(1..i64::MAX).contains(&cfg.ring_size) {
        return Err(ConfigError(format!(
            "ring_size must be between 1 and {} (check STARLING_RING_SIZE or the config file)",
            i64::MAX
        )));
    }
    if cfg.max_turns < 0 {
        return Err(ConfigError(
            "max_turns must be 0 (the mode's default) or more (check --max-turns, STARLING_MAX_TURNS or the config file)"
                .into(),
        ));
    }
    if cfg.frames_per_turn < 1 {
        return Err(ConfigError(
            "frames_per_turn must be at least 1 (check STARLING_FRAMES_PER_TURN or the config file)".into(),
        ));
    }
    let raw = if cfg.stt_early.is_empty() {
        "auto"
    } else {
        cfg.stt_early.as_str()
    };
    let early = lower(strip(raw));
    if !["auto", "on", "off"].contains(&early.as_str()) {
        return Err(ConfigError(format!(
            "stt_early must be auto, on or off, not {} (check STARLING_STT_EARLY or the config file)",
            repr(&cfg.stt_early)
        )));
    }
    cfg.stt_early = early;
    Ok(cfg)
}

/// "openrouter:google/gemini-2.5-flash" -> ("openrouter", "google/gemini-2.5-flash").
pub fn split_spec(spec: &str) -> (String, String) {
    match spec.split_once(':') {
        None => (lower(strip(spec)), String::new()),
        Some((vendor, rest)) => (lower(strip(vendor)), strip(rest).to_string()),
    }
}
