//! Port of src/starling/cli.py (Starling, MIT): the parts that starting a brain for the app uses.
//!
//! The app starts the brain as `starling serve`; what that command does before it listens is here: the config from
//! the command's options (`config_from_args`, with `--key-env` and the spoken language), which vendor a model spec
//! needs a key from (`key_vendor`, `vendor_has_key`), `serve_notes` (an unattended brain falls back to the offline
//! safety checker, and to DeepSeek's speech-to-text when DeepSeek is the model, and says so), and the pointer line.
//! With them, audio/stt.py's `normalize_language`, `language_name` and `loopback_url`, which serve_notes reads.
//!
//! The rest of cli.py is the terminal's: `run` (a terminal task runner with its own capture and input), `doctor`,
//! `replay`, `bench`, `models`, `notes`, `speech-model`, `mcp`, and the app-detection helpers of `doctor`
//! (`app_selection`, `selected_key_report`); the process concerns of `serve` (the interpreter line, exiting with the
//! app, the listening socket) are the app's own.

use std::path::Path;

use starling_pycompat::text::{lower, repr, strip};
use serde_json::{Map, Value, json};

use crate::config::{Config, Env, load_config_in, split_spec};

/// The env var holding each keyed vendor's key, as the apps name it.
pub const KEY_ENV_FOR: &[(&str, &str)] = &[
    ("openai", "OPENAI_API_KEY"),
    ("anthropic", "ANTHROPIC_API_KEY"),
    ("gemini", "GEMINI_API_KEY"),
    ("openrouter", "OPENROUTER_API_KEY"),
    ("deepseek", "DEEPSEEK_API_KEY"),
    ("vercel", "AI_GATEWAY_API_KEY"),
];

/// The Mac app's id: its settings domain and Keychain service.
pub const APP_ID: &str = "ai.starling.app";
/// Provider names in the app's Settings -> brain vendor.
pub const APP_PROVIDERS: &[(&str, &str)] = &[
    ("openrouter", "openrouter"),
    ("openai", "openai"),
    ("anthropic", "anthropic"),
    ("gemini", "gemini"),
    ("deepseek", "deepseek"),
    ("vercel", "vercel"),
    ("vercel ai gateway", "vercel"),
    ("local", "ollama"),
    ("demo", "fake"),
];
/// Set by the app on the brain it starts: the key env var names it supplied (names only, never values).
pub const APP_KEYS_ENV: &str = "STARLING_APP_KEYS";

fn lookup<'a>(table: &'a [(&str, &'a str)], key: &str) -> Option<&'a str> {
    table.iter().find(|(k, _)| *k == key).map(|(_, v)| *v)
}

/// `app_keychain_service()`
pub fn app_keychain_service(env: &Env) -> String {
    env.get("STARLING_KEYCHAIN_SERVICE")
        .filter(|s| !s.is_empty())
        .map_or_else(|| APP_ID.to_string(), str::to_string)
}

/// `_key_vendor(spec)`: the vendor whose key a spec needs (None = no key needed).
pub fn key_vendor(spec: &str) -> Option<String> {
    let (vendor, rest) = split_spec(spec);
    const NO_KEY: [&str; 15] = [
        "local",
        "heuristic",
        "none",
        "fake",
        "nemotron",
        "ollama",
        "lmstudio",
        "vllm",
        "openai-compatible",
        "whisper-local",
        "chatgpt",
        "codex",
        "parakeet",
        "canary",
        "whisper",
    ];
    if NO_KEY.contains(&vendor.as_str()) {
        return None;
    }
    if vendor == "structured" {
        return key_vendor(&rest);
    }
    if (vendor == "jev" || vendor == "typesafe") && rest.starts_with("openrouter:") {
        return Some("openrouter".into());
    }
    let mapped = match vendor.as_str() {
        "openai-decisions" | "decisions" => "openai",
        "jev" => "typesafe",
        "claude" => "anthropic",
        "google" | "gemini-live" | "gemini-computer-use" => "gemini",
        "openai-responses" | "openai-realtime" | "realtime" => "openai",
        "qwen" | "qwen-omni" => "dashscope",
        other => other,
    };
    Some(mapped.to_string())
}

/// `_vendor_has_key(cfg, spec)`
pub fn vendor_has_key(cfg: &Config, spec: &str, env: &Env) -> bool {
    match key_vendor(spec) {
        None => true,
        Some(v) => cfg.api_key_in(&v, env).is_some(),
    }
}

/// `_apply_key_envs(cfg, pairs)`: `--key-env VENDOR=ENV_NAME`. Err: the Python's SystemExit text.
pub fn apply_key_envs(cfg: &mut Config, pairs: &[String]) -> Result<(), String> {
    for pair in pairs {
        let (vendor, env) = match pair.split_once('=') {
            Some((v, e)) if !e.is_empty() => (v, e),
            _ => return Err(format!("--key-env expects VENDOR=ENV_NAME, got {}", repr(pair))),
        };
        cfg.set_key_env(&lower(strip(vendor)), strip(env));
    }
    Ok(())
}

// ---------------------------------------------------------------- audio/stt.py's language and loopback helpers

/// The language codes the docs and the app offer. Any ISO 639-1 code works.
pub const LANGUAGES: &[(&str, &str)] = &[
    ("en", "English"),
    ("es", "Spanish"),
    ("fr", "French"),
    ("de", "German"),
    ("pt", "Portuguese"),
    ("ar", "Arabic"),
    ("hi", "Hindi"),
    ("zh", "Chinese"),
    ("ja", "Japanese"),
    ("ko", "Korean"),
    ("ru", "Russian"),
    ("it", "Italian"),
    ("nl", "Dutch"),
    ("pl", "Polish"),
    ("tr", "Turkish"),
    ("uk", "Ukrainian"),
];

/// `normalize_language(code)`: "es", "ES", "pt-BR", "pt_BR" -> "es", "es", "pt", "pt"; "" or "auto" -> "". Err: the
/// ValueError's text.
pub fn normalize_language(code: Option<&str>) -> Result<String, String> {
    let raw = lower(strip(code.unwrap_or(""))).replace('_', "-");
    if ["", "auto", "detect"].contains(&raw.as_str()) {
        return Ok(String::new());
    }
    let base = raw.split('-').next().unwrap_or("");
    if !(2..=3).contains(&base.len()) || !base.bytes().all(|b| b.is_ascii_lowercase()) {
        return Err(format!(
            "unknown language {}: use an ISO 639-1 code such as es, fr or pt-BR, or auto",
            code.map_or_else(|| "None".to_string(), repr)
        ));
    }
    Ok(base.to_string())
}

/// `language_name(code)`
pub fn language_name(code: Option<&str>) -> Result<String, String> {
    let base = normalize_language(code)?;
    Ok(lookup(LANGUAGES, &base).map_or(base.clone(), str::to_string))
}

/// `loopback_url(url)`: the base URL if it points at this computer's loopback interface (literal 127.0.0.0/8 or
/// ::1), without a trailing slash; Err: the LocalURLError's text.
pub fn loopback_url(url: &str) -> Result<String, String> {
    use crate::open_links::urlparse::{ip_address, urlsplit};
    let bad_form = || {
        format!(
            "local speech-to-text URL must be http://127.0.0.1:PORT/v1, got {}",
            repr(url)
        )
    };
    let u = urlsplit(url).map_err(|_| format!("bad local speech-to-text URL {}", repr(url)))?;
    let scheme = lower(&u.scheme);
    let host = u.hostname().unwrap_or_default();
    if !(scheme == "http" || scheme == "https") || host.is_empty() {
        return Err(bad_form());
    }
    if !ip_address(&host).is_ok_and(|ip| ip.is_loopback()) {
        return Err(format!(
            "local speech-to-text must listen on 127.0.0.1 (this Mac only), got host {}",
            repr(&host)
        ));
    }
    if u.netloc.contains('@') {
        return Err("local speech-to-text URL must not carry a user name or password".into());
    }
    let mut out = format!("{scheme}://{}{}", lower(&u.netloc), u.path);
    if !u.query.is_empty() {
        out.push('?');
        out.push_str(&u.query);
    }
    if !u.fragment.is_empty() {
        out.push('#');
        out.push_str(&u.fragment);
    }
    Ok(out.trim_end_matches('/').to_string())
}

// ----------------------------------------------------------------------------------------- serve

/// The options of `starling serve` (and `run`) that shape the config.
#[derive(Debug, Clone, Default)]
pub struct ServeArgs {
    pub config: Option<String>,
    pub provider: Option<String>,
    pub decider: Option<String>,
    pub max_turns: Option<i64>,
    pub fps: Option<f64>,
    pub display: Option<i64>,
    pub stt: Option<String>,
    pub stt_language: Option<String>,
    pub runs_dir: Option<String>,
    pub pointer: Option<String>,
    pub exclude_app: Vec<String>,
    pub key_env: Vec<String>,
}

/// `_config_from_args(args)`, plus `cmd_serve`'s rule that a `--runs-dir` logs sessions. Err: the text the Python
/// exits with.
pub fn config_from_args(args: &ServeArgs, env: &Env, config_paths: &[std::path::PathBuf]) -> Result<Config, String> {
    let mut overrides = Map::new();
    let mut put = |k: &str, v: Option<Value>| {
        if let Some(v) = v {
            overrides.insert(k.into(), v);
        }
    };
    put("provider", args.provider.as_ref().map(|v| json!(v)));
    put("decider", args.decider.as_ref().map(|v| json!(v)));
    put("max_turns", args.max_turns.map(|v| json!(v)));
    put("fps", args.fps.map(|v| json!(v)));
    put("display", args.display.map(|v| json!(v)));
    put("stt", args.stt.as_ref().map(|v| json!(v)));
    put("stt_language", args.stt_language.as_ref().map(|v| json!(v)));
    put("runs_dir", args.runs_dir.as_ref().map(|v| json!(v)));
    put("pointer", args.pointer.as_ref().map(|v| json!(v)));
    let mut cfg = load_config_in(
        args.config.as_deref().map(Path::new),
        Some(&overrides),
        env,
        config_paths,
        Path::new(crate::config::CWD_CONFIG),
    )
    .map_err(|e| e.0)?;
    cfg.stt_language = normalize_language(Some(&cfg.stt_language))?;
    if !args.exclude_app.is_empty() {
        cfg.exclude_bundle_ids.extend(args.exclude_app.iter().cloned());
    }
    apply_key_envs(&mut cfg, &args.key_env)?;
    if args.runs_dir.as_deref().is_some_and(|d| !d.is_empty()) {
        cfg.log_sessions = true;
    }
    Ok(cfg)
}

/// `serve_notes(cfg)`: adjust the config for an unattended brain and say what changed, in plain words. Err: an
/// unreadable spoken language (the Python raises).
pub fn serve_notes(cfg: &mut Config, env: &Env) -> Result<Vec<String>, String> {
    let mut notes = vec![];
    if !vendor_has_key(cfg, &cfg.decider.clone(), env) {
        notes.push(format!(
            "safety checker {} has no key, using the offline 'local' checker",
            cfg.decider
        ));
        cfg.decider = "local".into();
    }
    if !vendor_has_key(cfg, &cfg.stt.clone(), env)
        && key_vendor(&cfg.provider).as_deref() == Some("deepseek")
        && vendor_has_key(cfg, &cfg.provider.clone(), env)
    {
        // Only when DeepSeek is the planner: it already gets the screen, so
        // voice never goes to a company the app did not name.
        notes.push(format!("speech-to-text {} has no key, using deepseek:asr", cfg.stt));
        cfg.stt = "deepseek:asr".into();
    }
    let from_app = env.get(APP_KEYS_ENV);
    let vendor = key_vendor(&cfg.provider);
    if !vendor_has_key(cfg, &cfg.provider.clone(), env) {
        let v = vendor.clone().unwrap_or_default();
        let key = lookup(KEY_ENV_FOR, &v).map_or_else(|| format!("a {v} key"), str::to_string);
        if from_app.is_some() {
            notes.push(format!(
                "model {} needs {key}, which is not saved in Starling.app: tasks will fail until you paste it in \
                 Settings > Models or pick another model",
                cfg.provider
            ));
        } else {
            notes.push(format!(
                "model {} needs {key}, which is not set: tasks will fail until you export {key}=... before \
                 starting this brain, or pick another model. Keys saved in Starling.app reach only the brain the \
                 app starts",
                cfg.provider
            ));
        }
    } else if let Some(v) = vendor {
        let src = cfg.api_key_source_in(&v, env).unwrap_or_default();
        let supplied: Vec<&str> = from_app.unwrap_or("").split(',').filter(|s| !s.is_empty()).collect();
        let place = if supplied.contains(&src.as_str()) {
            "from Starling.app (Keychain)"
        } else {
            "from this environment"
        };
        notes.push(format!("model {} uses {src}, {place}", cfg.provider));
    }
    if split_spec(&cfg.stt).0 == crate::audio::stt::LOCAL_VENDOR {
        match loopback_url(&cfg.base_url_unchecked_in(crate::audio::stt::LOCAL_VENDOR, env)) {
            Ok(url) => notes.push(format!("speech-to-text {} at {url}: audio stays on this Mac", cfg.stt)),
            Err(e) => notes.push(format!("speech-to-text {} is refused: {e}", cfg.stt)),
        }
    }
    if !cfg.stt_language.is_empty() {
        notes.push(format!(
            "spoken language: {} ({})",
            language_name(Some(&cfg.stt_language))?,
            cfg.stt_language
        ));
    }
    Ok(notes)
}

/// `cmd_serve`'s pointer line: None without a pointer lane; Err: the PointerError's text (the Python exits with 2).
pub fn pointer_note(cfg: &Config) -> Result<Option<String>, String> {
    let spec = &cfg.pointer;
    if spec.is_empty() || ["off", "none"].contains(&lower(strip(spec)).as_str()) {
        return Ok(None);
    }
    let url = crate::point::pointer_url(spec, cfg).map_err(|e| e.0)?;
    Ok(Some(format!(
        "pointer lane: {spec} at {url} (used only by clients with a target app)"
    )))
}
