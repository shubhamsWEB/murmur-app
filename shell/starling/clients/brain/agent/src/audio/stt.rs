//! Port of src/starling/audio/stt.py (Starling @ e369e3e, MIT): pluggable speech-to-text. Specs:
//!
//! - `openai:<model>`: OpenAI /v1/audio/transcriptions (e.g. gpt-4o-mini-transcribe)
//! - `groq:<model>`: any OpenAI-compatible transcription endpoint via base_urls
//! - `gemini:<model>`: Google Gemini generateContent with inline WAV audio
//! - `whisper-local[:<model>]`: a Whisper server on this computer, loopback only: the audio never leaves the machine
//! - `openai-compatible:<model>`: a local or self-hosted server; the key is optional
//! - `deepseek:asr`: DeepSeek /v1/tools/asr (one model, up to 120 s per request)
//! - `parakeet:v3`, `canary:180m-flash`, `whisper:small`, `whisper:turbo`: a speech model on this computer, no key
//!   (local_speech.rs: Murmur's own engine runs it)
//! - `fake:<text>`: returns fixed text (tests)
//!
//! `stt_language` (config) is an ISO 639-1 code such as "es" sent as the transcription `language` (Gemini: named in
//! its prompt); empty means the service detects it. HTTP goes through the providers' `Transport` (tests and the app
//! can give their own: `set_transport`, or an engine's `transport` field).

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex, RwLock};

use starling_pycompat::text::{lower, repr, split, strip};
use serde_json::json;

use crate::config::{Config, split_spec};
use crate::providers::http::{FullResponse, HttpError, Request, ReqwestTransport, Timeout, Transport, USER_AGENT};
use crate::providers::pyjson::{Py, loads_bytes};

/// `LOCAL_VENDOR`: the Whisper server on this computer (loopback only).
pub const LOCAL_VENDOR: &str = "whisper-local";

/// The keys of local_speech.py's `MODELS`: speech models the brain runs on this computer.
pub const LOCAL_MODELS: &[&str] = &["parakeet:v3", "canary:180m-flash", "whisper:small", "whisper:turbo"];

/// What a transcription can fail with (Python: any exception).
pub type SttError = Box<dyn std::error::Error + Send + Sync>;

/// An STT failure named as Python names its exception (`RuntimeError`, `ValueError`, `MissingSTTKey`, ...), for an
/// engine that has no error type of its own; `voice::stt_failure_reason` reads its text and name.
#[derive(Debug, Clone, PartialEq)]
pub struct SttFailure {
    pub type_name: String,
    pub message: String,
}

impl SttFailure {
    pub fn new(type_name: &str, message: impl Into<String>) -> SttFailure {
        SttFailure {
            type_name: type_name.into(),
            message: message.into(),
        }
    }

    /// `RuntimeError(message)`.
    pub fn runtime(message: impl Into<String>) -> SttFailure {
        SttFailure::new("RuntimeError", message)
    }
}

impl std::fmt::Display for SttFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for SttFailure {}

/// The future `STT::transcribe` returns.
pub type SttFuture<'a> = Pin<Box<dyn Future<Output = Result<String, SttError>> + Send + 'a>>;

/// `class STT(Protocol)`: `name` and `async transcribe(pcm, rate) -> str`. `pcm` is 16-bit little-endian mono PCM.
#[allow(clippy::upper_case_acronyms)]
pub trait STT: Send + Sync {
    fn name(&self) -> String;
    fn transcribe<'a>(&'a self, pcm: &'a [u8], rate: i64) -> SttFuture<'a>;
    /// `getattr(stt, "key_missing", False)`: it would refuse every utterance for want of a key.
    fn key_missing(&self) -> bool {
        false
    }
    /// The engine itself, for callers that need its type (tests, settings screens).
    fn as_any(&self) -> Option<&dyn std::any::Any> {
        None
    }
}

/// local_speech.py's `is_local(spec)`: `spec in MODELS` (exact).
pub fn is_local(spec: &str) -> bool {
    LOCAL_MODELS.contains(&spec)
}

/// `voice_stays_local(config)`: speech-to-text is the loopback Whisper server or a speech model run on this computer.
pub fn voice_stays_local(config: &Config) -> bool {
    split_spec(&config.stt).0 == LOCAL_VENDOR || is_local(&config.stt)
}

/// `LOCAL_RATE`: what Whisper models take; resampling here keeps the server simple.
pub const LOCAL_RATE: i64 = 16000;
/// `LOCAL_DEFAULT_MODEL`: whisper.cpp ignores the name; faster-whisper servers want a real one.
pub const LOCAL_DEFAULT_MODEL: &str = "whisper-1";

/// `LANGUAGES`: codes for the languages the docs and the app offer. Any ISO 639-1 code works.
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

/// `normalize_language(code)`: "es", "ES", "pt-BR", "pt_BR" -> "es", "es", "pt", "pt"; "", "auto" or "detect" -> "".
/// Err is the Python's ValueError text.
pub fn normalize_language(code: Option<&str>) -> Result<String, String> {
    let raw = lower(strip(code.unwrap_or(""))).replace('_', "-");
    if raw.is_empty() || raw == "auto" || raw == "detect" {
        return Ok(String::new());
    }
    let base = raw.split('-').next().unwrap_or("");
    let ok = (2..=3).contains(&base.chars().count()) && base.chars().all(|c| c.is_ascii_lowercase());
    if !ok {
        return Err(format!(
            "unknown language {}: use an ISO 639-1 code such as es, fr or pt-BR, or auto",
            code.map_or("None".to_string(), repr)
        ));
    }
    Ok(base.to_string())
}

/// `language_name(code)`: the English name of a known code, else the code.
pub fn language_name(code: Option<&str>) -> Result<String, String> {
    let base = normalize_language(code)?;
    Ok(LANGUAGES
        .iter()
        .find(|(c, _)| *c == base)
        .map_or(base.clone(), |(_, n)| n.to_string()))
}

/// `VENDOR_LABELS`.
pub const VENDOR_LABELS: &[(&str, &str)] = &[
    ("openai", "OpenAI"),
    ("groq", "Groq"),
    ("deepseek", "DeepSeek"),
    ("gemini", "Gemini"),
];

fn vendor_label(vendor: &str) -> String {
    VENDOR_LABELS
        .iter()
        .find(|(v, _)| *v == vendor)
        .map_or(vendor.to_string(), |(_, l)| l.to_string())
}

/// `MissingSTTKey(name)`: the configured speech-to-text vendor has no key ("no API key for STT <name>").
pub fn missing_stt_key(name: &str) -> SttFailure {
    SttFailure::new("MissingSTTKey", format!("no API key for STT {name}"))
}

/// `MissingSTTKey(name).vendor_label`.
pub fn missing_key_vendor_label(name: &str) -> String {
    vendor_label(&split_spec(name).0)
}

/// `AudioTooLong(vendor_label, seconds, limit_s)`: the speech service takes shorter audio than this; nothing was sent.
pub fn audio_too_long(vendor_label: &str, seconds: f64, limit_s: f64) -> SttFailure {
    SttFailure::new(
        "AudioTooLong",
        format!(
            "{vendor_label} speech-to-text takes at most {} s at a time; this was {} s, so nothing was sent",
            format_f0(limit_s),
            seconds.ceil() as i64
        ),
    )
}

/// Python's `f"{x:.0f}"` (halves to even).
fn format_f0(x: f64) -> String {
    format!("{}", x.round_ties_even() as i64)
}

/// `pcm_seconds(pcm, rate)`: length of 16-bit mono PCM.
pub fn pcm_seconds(pcm_len: usize, rate: i64) -> f64 {
    if rate > 0 {
        pcm_len as f64 / (2 * rate) as f64
    } else {
        0.0
    }
}

/// `pcm_to_wav(pcm, rate)`: Python's `wave` writer's bytes (the header carries the bytes written, an odd count too).
/// Err is `wave.Error` / `struct.error` as Python raises it.
pub fn pcm_to_wav(pcm: &[u8], rate: i64) -> Result<Vec<u8>, SttFailure> {
    if rate <= 0 {
        return Err(SttFailure::new("Error", "sampling rate not specified"));
    }
    let too_big = || SttFailure::new("error", "'L' format requires 0 <= number <= 4294967295");
    let rate32 = u32::try_from(rate).map_err(|_| too_big())?;
    let avg = u32::try_from(rate * 2).map_err(|_| too_big())?;
    let len = u32::try_from(pcm.len()).map_err(|_| too_big())?;
    let mut out = Vec::with_capacity(45 + pcm.len());
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(len + 36).to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&[1, 0, 1, 0]);
    out.extend_from_slice(&rate32.to_le_bytes());
    out.extend_from_slice(&avg.to_le_bytes());
    out.extend_from_slice(&[2, 0, 16, 0]);
    out.extend_from_slice(b"data");
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(pcm);
    Ok(out)
}

/// `KEYLESS_VENDORS`: local OpenAI-compatible servers often run without a key.
pub const KEYLESS_VENDORS: &[&str] = &["openai-compatible"];

static TRANSPORT: RwLock<Option<Arc<dyn Transport>>> = RwLock::new(None);

/// Send every speech-to-text request through `transport` (None: the default HTTP stack).
pub fn set_transport(transport: Option<Arc<dyn Transport>>) {
    *TRANSPORT.write().unwrap_or_else(|e| e.into_inner()) = transport;
}

fn transport_for(own: &Option<Arc<dyn Transport>>, trust_env: bool) -> Arc<dyn Transport> {
    own.clone()
        .or_else(|| TRANSPORT.read().unwrap_or_else(|e| e.into_inner()).clone())
        .unwrap_or_else(|| Arc::new(ReqwestTransport::new(trust_env)))
}

/// A multipart/form-data body: the fields, then the WAV file (as httpx encodes `data=..., files=...`).
fn multipart(fields: &[(String, String)], wav: &[u8]) -> (String, Vec<u8>) {
    let boundary = format!("{:032x}", {
        use std::time::{SystemTime, UNIX_EPOCH};
        SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_nanos()) ^ 0x5eed_b0a7_d0c5_u128
    });
    let mut body = Vec::new();
    for (k, v) in fields {
        body.extend_from_slice(
            format!("--{boundary}\r\nContent-Disposition: form-data; name=\"{k}\"\r\n\r\n{v}\r\n").as_bytes(),
        );
    }
    body.extend_from_slice(
        format!("--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n")
            .as_bytes(),
    );
    body.extend_from_slice(wav);
    body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
    (format!("multipart/form-data; boundary={boundary}"), body)
}

async fn send(
    transport: Arc<dyn Transport>,
    url: String,
    mut headers: Vec<(String, String)>,
    content_type: String,
    body: Vec<u8>,
    timeout: Timeout,
    trust_env: bool,
) -> Result<FullResponse, HttpError> {
    let mut all = vec![("user-agent".to_string(), USER_AGENT.to_string())];
    all.append(&mut headers);
    all.push(("content-type".into(), content_type));
    let req = Request {
        method: "POST".into(),
        url,
        headers: all,
        body,
        timeout,
        trust_env,
    };
    let mut resp = transport.send(req).await?;
    let content = resp.aread().await?;
    Ok(FullResponse {
        status_code: resp.status_code,
        headers: resp.headers,
        url: resp.url,
        content,
    })
}

fn py_failure(type_name: &str, message: impl Into<String>) -> SttError {
    Box::new(SttFailure::new(type_name, message))
}

/// `(resp.json().get("text") or "").strip()`, with Python's errors.
fn text_field(content: &[u8]) -> Result<String, SttError> {
    let data = loads_bytes(content).map_err(|e| py_failure(e.type_name(), e.to_string()))?;
    let v = data.get("text").map_err(|e| py_failure(&e.type_name, e.message))?;
    match v {
        None => Ok(String::new()),
        Some(Py::Str(s)) => Ok(strip(s).to_string()),
        Some(v) if !v.truthy() => Ok(String::new()),
        Some(v) => Err(py_failure(
            "AttributeError",
            format!("'{}' object has no attribute 'strip'", v.type_name()),
        )),
    }
}

fn status_error(prefix: &str, resp: &FullResponse) -> SttError {
    py_failure(
        "RuntimeError",
        format!(
            "{prefix} HTTP {}: {}",
            resp.status_code,
            crate::providers::http::safe_error_text(&resp.content, 200)
        ),
    )
}

/// `OpenAITranscription`: OpenAI's (or a compatible server's) /audio/transcriptions.
pub struct OpenAITranscription {
    pub model: String,
    pub vendor: String,
    pub name: String,
    key: Option<String>,
    pub base_url: String,
    pub language: String,
    pub last_ms: Mutex<f64>,
    /// The form fields of the last call (tests, logs); never the key.
    pub last_request: Mutex<Vec<(String, String)>>,
    pub transport: Option<Arc<dyn Transport>>,
}

impl OpenAITranscription {
    pub fn new(
        model: &str,
        api_key: Option<&str>,
        base_url: &str,
        vendor: &str,
        language: &str,
    ) -> Result<Self, String> {
        Ok(OpenAITranscription {
            model: model.into(),
            vendor: vendor.into(),
            name: format!("{vendor}:{model}"),
            key: api_key.map(String::from),
            base_url: base_url.into(),
            language: normalize_language(Some(language))?,
            last_ms: Mutex::new(0.0),
            last_request: Mutex::default(),
            transport: None,
        })
    }

    /// `form()`.
    pub fn form(&self) -> Vec<(String, String)> {
        let mut d = vec![
            ("model".to_string(), self.model.clone()),
            ("response_format".into(), "json".into()),
        ];
        if !self.language.is_empty() {
            d.push(("language".into(), self.language.clone()));
        }
        d
    }

    /// `key_missing`.
    pub fn key_missing(&self) -> bool {
        self.key.as_deref().unwrap_or("").is_empty() && !KEYLESS_VENDORS.contains(&self.vendor.as_str())
    }
}

impl STT for OpenAITranscription {
    fn as_any(&self) -> Option<&dyn std::any::Any> {
        Some(self)
    }

    fn name(&self) -> String {
        self.name.clone()
    }

    fn key_missing(&self) -> bool {
        OpenAITranscription::key_missing(self)
    }

    fn transcribe<'a>(&'a self, pcm: &'a [u8], rate: i64) -> SttFuture<'a> {
        Box::pin(async move {
            if self.key_missing() {
                return Err(Box::new(missing_stt_key(&self.name)) as SttError);
            }
            let t0 = super::early::perf_counter();
            let data = self.form();
            *self.last_request.lock().unwrap_or_else(|e| e.into_inner()) = data.clone();
            let (ctype, body) = multipart(&data, &pcm_to_wav(pcm, rate)?);
            let key = self.key.clone().unwrap_or_default();
            let headers = if key.is_empty() {
                vec![]
            } else {
                vec![("authorization".to_string(), format!("Bearer {key}"))]
            };
            let trust_env = !crate::config::is_loopback(crate::providers::http::host_of(&self.base_url).as_deref());
            let resp = send(
                transport_for(&self.transport, trust_env),
                format!("{}/audio/transcriptions", self.base_url),
                headers,
                ctype,
                body,
                Timeout::all(30.0),
                trust_env,
            )
            .await?;
            *self.last_ms.lock().unwrap_or_else(|e| e.into_inner()) = (super::early::perf_counter() - t0) * 1000.0;
            if resp.status_code >= 400 {
                return Err(status_error("STT", &resp));
            }
            text_field(&resp.content)
        })
    }
}

/// `GeminiTranscription`: Gemini generateContent with the audio inline.
pub struct GeminiTranscription {
    pub model: String,
    pub name: String,
    key: Option<String>,
    pub base_url: String,
    pub language: String,
    pub last_ms: Mutex<f64>,
    pub transport: Option<Arc<dyn Transport>>,
}

/// `GeminiTranscription._PROMPT`.
pub const GEMINI_PROMPT: &str =
    "Transcribe this audio verbatim. Return only the spoken words, or an empty string if there is no speech.";

impl GeminiTranscription {
    pub fn new(model: &str, api_key: Option<&str>, base_url: &str, language: &str) -> Result<Self, String> {
        let m = if model.is_empty() {
            "gemini-3.5-flash-lite"
        } else {
            model
        };
        let m = m.strip_prefix("models/").unwrap_or(m);
        Ok(GeminiTranscription {
            model: m.into(),
            name: format!("gemini:{m}"),
            key: api_key.map(String::from),
            base_url: base_url.into(),
            language: normalize_language(Some(language))?,
            last_ms: Mutex::new(0.0),
            transport: None,
        })
    }

    /// `prompt`.
    pub fn prompt(&self) -> String {
        if self.language.is_empty() {
            return GEMINI_PROMPT.into();
        }
        let name = language_name(Some(&self.language)).unwrap_or_default();
        format!("The speaker uses {name}. {GEMINI_PROMPT}")
    }

    pub fn key_missing(&self) -> bool {
        self.key.as_deref().unwrap_or("").is_empty()
    }
}

fn parse_gemini(content: &[u8]) -> Result<String, SttError> {
    let e = |p: crate::providers::pyjson::PyErr| py_failure(&p.type_name, p.message);
    let data = loads_bytes(content).map_err(|x| py_failure(x.type_name(), x.to_string()))?;
    let mut out = String::new();
    let cands = data.get_or("candidates", Py::List(vec![])).map_err(e)?;
    for cand in list_of(&cands)? {
        let content = cand.get_or("content", Py::Dict(Default::default())).map_err(e)?;
        let parts = content.get_or("parts", Py::List(vec![])).map_err(e)?;
        for part in list_of(&parts)? {
            let text = part.get("text").map_err(e)?.cloned();
            let thought = part.get("thought").map_err(e)?.cloned();
            if text.as_ref().is_some_and(|t| t.truthy()) && !thought.as_ref().is_some_and(|t| t.truthy()) {
                match part.get_or("text", Py::Str(String::new())).map_err(e)? {
                    Py::Str(s) => out.push_str(&s),
                    other => {
                        return Err(py_failure(
                            "TypeError",
                            format!("sequence item 0: expected str instance, {} found", other.type_name()),
                        ));
                    }
                }
            }
        }
    }
    Ok(strip(&out).to_string())
}

fn list_of(v: &Py) -> Result<Vec<Py>, SttError> {
    match v {
        Py::List(items) => Ok(items.clone()),
        Py::Dict(d) => Ok(d.0.iter().map(|(k, _)| Py::Str(k.clone())).collect()),
        Py::Str(s) => Ok(s.chars().map(|c| Py::Str(c.to_string())).collect()),
        other => Err(py_failure(
            "TypeError",
            format!("'{}' object is not iterable", other.type_name()),
        )),
    }
}

impl STT for GeminiTranscription {
    fn as_any(&self) -> Option<&dyn std::any::Any> {
        Some(self)
    }

    fn name(&self) -> String {
        self.name.clone()
    }

    fn key_missing(&self) -> bool {
        GeminiTranscription::key_missing(self)
    }

    fn transcribe<'a>(&'a self, pcm: &'a [u8], rate: i64) -> SttFuture<'a> {
        Box::pin(async move {
            if self.key_missing() {
                return Err(Box::new(missing_stt_key(&self.name)) as SttError);
            }
            use base64::Engine;
            let audio = base64::engine::general_purpose::STANDARD.encode(pcm_to_wav(pcm, rate)?);
            let payload = json!({
                "contents": [{"role": "user", "parts": [
                    {"inline_data": {"mime_type": "audio/wav", "data": audio}}, {"text": self.prompt()}]}],
                "generationConfig": {"temperature": 0.0, "maxOutputTokens": 256},
            });
            let t0 = super::early::perf_counter();
            let trust_env = !crate::config::is_loopback(crate::providers::http::host_of(&self.base_url).as_deref());
            let headers = vec![("x-goog-api-key".to_string(), self.key.clone().unwrap_or_default())];
            let resp = send(
                transport_for(&self.transport, trust_env),
                format!("{}/models/{}:generateContent", self.base_url, self.model),
                headers,
                "application/json".into(),
                serde_json::to_vec(&payload).unwrap_or_default(),
                Timeout::all(30.0),
                trust_env,
            )
            .await?;
            *self.last_ms.lock().unwrap_or_else(|e| e.into_inner()) = (super::early::perf_counter() - t0) * 1000.0;
            if resp.status_code >= 400 {
                return Err(status_error("STT", &resp));
            }
            parse_gemini(&resp.content)
        })
    }
}

/// httpx.URL's reading of a URL, as far as `loopback_url` needs it.
struct HttpxUrl {
    scheme: String,
    userinfo: String,
    host: String,
    port: Option<String>,
    rest: String,
}

fn quote_path(s: &str) -> String {
    let mut out = String::new();
    for c in s.chars() {
        if c.is_ascii_alphanumeric() || "-._~!$&'()*+,;=:@/%?#[]".contains(c) {
            out.push(c);
        } else {
            let mut b = [0u8; 4];
            for x in c.encode_utf8(&mut b).bytes() {
                out.push_str(&format!("%{x:02X}"));
            }
        }
    }
    out
}

fn parse_httpx_url(url: &str) -> Option<HttpxUrl> {
    let (scheme, rest) = match url.find(':') {
        Some(i)
            if url[..i].chars().next().is_some_and(|c| c.is_ascii_alphabetic())
                && url[..i].chars().all(|c| c.is_ascii_alphanumeric() || "+.-".contains(c)) =>
        {
            (url[..i].to_ascii_lowercase(), &url[i + 1..])
        }
        _ => (String::new(), url),
    };
    let Some(after) = rest.strip_prefix("//") else {
        return Some(HttpxUrl {
            scheme,
            userinfo: String::new(),
            host: String::new(),
            port: None,
            rest: quote_path(rest),
        });
    };
    let end = after.find(['/', '?', '#']).unwrap_or(after.len());
    let (authority, tail) = after.split_at(end);
    let (userinfo, hostport) = match authority.rfind('@') {
        Some(i) => (&authority[..i], &authority[i + 1..]),
        None => ("", authority),
    };
    let (host, port) = if let Some(h) = hostport.strip_prefix('[') {
        let close = h.find(']')?;
        let inner = &h[..close];
        inner.parse::<std::net::Ipv6Addr>().ok()?;
        let after = &h[close + 1..];
        let port = match after.strip_prefix(':') {
            Some(p) => Some(p.to_string()),
            None if after.is_empty() => None,
            None => return None,
        };
        (format!("[{}]", inner.to_ascii_lowercase()), port)
    } else {
        match hostport.rfind(':') {
            Some(i) => (hostport[..i].to_ascii_lowercase(), Some(hostport[i + 1..].to_string())),
            None => (hostport.to_ascii_lowercase(), None),
        }
    };
    if let Some(p) = &port
        && !p.is_empty()
        && !p.chars().all(|c| c.is_ascii_digit())
    {
        return None;
    }
    // A host that looks like IPv4 must be one (no leading zeros, every part <= 255).
    let parts: Vec<&str> = host.split('.').collect();
    if parts.len() == 4
        && parts
            .iter()
            .all(|p| !p.is_empty() && p.len() <= 3 && p.chars().all(|c| c.is_ascii_digit()))
    {
        for p in &parts {
            if (p.len() > 1 && p.starts_with('0')) || p.parse::<u32>().unwrap_or(999) > 255 {
                return None;
            }
        }
    }
    let default = match scheme.as_str() {
        "http" => Some("80"),
        "https" => Some("443"),
        _ => None,
    };
    let port = port
        .filter(|p| !p.is_empty())
        .map(|p| p.trim_start_matches('0').to_string())
        .map(|p| if p.is_empty() { "0".into() } else { p });
    let port = port.filter(|p| Some(p.as_str()) != default);
    Some(HttpxUrl {
        scheme,
        userinfo: userinfo.into(),
        host,
        port,
        rest: quote_path(tail),
    })
}

/// `LocalURLError`: the local speech-to-text URL is not a loopback address.
pub fn local_url_error(message: String) -> SttFailure {
    SttFailure::new("LocalURLError", message)
}

/// `loopback_url(url)`: the base URL if it points at this computer's loopback interface, else Err. Only literal
/// 127.0.0.0/8 or ::1 pass: a name such as "localhost" could be pointed elsewhere, and anything else would send the
/// audio off the machine.
pub fn loopback_url(url: &str) -> Result<String, SttFailure> {
    let Some(u) = parse_httpx_url(url) else {
        return Err(local_url_error(format!("bad local speech-to-text URL {}", repr(url))));
    };
    if !(u.scheme == "http" || u.scheme == "https") || u.host.is_empty() {
        return Err(local_url_error(format!(
            "local speech-to-text URL must be http://127.0.0.1:PORT/v1, got {}",
            repr(url)
        )));
    }
    let bare = u.host.trim_start_matches('[').trim_end_matches(']');
    let ok = crate::open_links::urlparse::ip_address(bare).is_ok_and(|ip| ip.is_loopback());
    if !ok {
        return Err(local_url_error(format!(
            "local speech-to-text must listen on 127.0.0.1 (this Mac only), got host {}",
            repr(bare)
        )));
    }
    if !u.userinfo.is_empty() {
        return Err(local_url_error(
            "local speech-to-text URL must not carry a user name or password".into(),
        ));
    }
    let port = u.port.map(|p| format!(":{p}")).unwrap_or_default();
    Ok(format!("{}://{}{}{}", u.scheme, u.host, port, u.rest)
        .trim_end_matches('/')
        .to_string())
}

/// `LocalWhisper`: OpenAI-compatible transcription on a Whisper server bound to loopback. Audio stays on this
/// computer: the URL must be 127.0.0.1 or ::1, redirects are refused (never followed), proxy settings are ignored and
/// no key is sent.
pub struct LocalWhisper {
    pub inner: OpenAITranscription,
    pub timeout_s: f64,
}

impl LocalWhisper {
    pub fn new(model: &str, base_url: &str, language: &str) -> Result<LocalWhisper, SttFailure> {
        let model = if model.is_empty() { LOCAL_DEFAULT_MODEL } else { model };
        let base = loopback_url(base_url)?;
        let inner = OpenAITranscription::new(model, None, &base, LOCAL_VENDOR, language)
            .map_err(|m| SttFailure::new("ValueError", m))?;
        Ok(LocalWhisper { inner, timeout_s: 60.0 })
    }
}

impl STT for LocalWhisper {
    fn as_any(&self) -> Option<&dyn std::any::Any> {
        Some(self)
    }

    fn name(&self) -> String {
        self.inner.name.clone()
    }

    fn transcribe<'a>(&'a self, pcm: &'a [u8], rate: i64) -> SttFuture<'a> {
        Box::pin(async move {
            let t0 = super::early::perf_counter();
            let data = self.inner.form();
            *self.inner.last_request.lock().unwrap_or_else(|e| e.into_inner()) = data.clone();
            let wav = pcm_to_wav(&super::sources::resample(pcm, rate, LOCAL_RATE), LOCAL_RATE)?;
            let (ctype, body) = multipart(&data, &wav);
            let url = format!("{}/audio/transcriptions", self.inner.base_url);
            let timeout = Timeout {
                connect: 2.0,
                read: self.timeout_s,
                write: self.timeout_s,
                pool: self.timeout_s,
            };
            let resp = match send(
                transport_for(&self.inner.transport, false),
                url,
                vec![],
                ctype,
                body,
                timeout,
                false,
            )
            .await
            {
                Ok(r) => r,
                Err(e) if e.kind != crate::providers::http::HttpErrorKind::HTTPStatusError => {
                    return Err(py_failure(
                        "RuntimeError",
                        format!(
                            "no local speech-to-text server answers at {} ({}). Start it as in the README section Voice that stays on your Mac, or run: starling doctor",
                            self.inner.base_url,
                            e.kind.name()
                        ),
                    ));
                }
                Err(e) => return Err(Box::new(e)),
            };
            *self.inner.last_ms.lock().unwrap_or_else(|e| e.into_inner()) =
                (super::early::perf_counter() - t0) * 1000.0;
            if (300..400).contains(&resp.status_code) {
                return Err(py_failure(
                    "RuntimeError",
                    format!(
                        "local speech-to-text answered with a redirect (HTTP {}); refused",
                        resp.status_code
                    ),
                ));
            }
            if resp.status_code >= 400 {
                return Err(status_error("local STT", &resp));
            }
            text_field(&resp.content)
        })
    }
}

/// `probe_local(base_url)`: does a local Whisper server answer? Plain words, never fails. Asks for a tiny GET (the
/// model list when the server has one, else its front page); sends no audio. Same loopback, no-redirect, no-proxy
/// rules.
pub async fn probe_local(base_url: &str, timeout_s: f64, transport: Option<Arc<dyn Transport>>) -> String {
    let base = match loopback_url(base_url) {
        Ok(b) => b,
        Err(e) => return format!("REFUSED: {e}"),
    };
    let u = parse_httpx_url(&base).expect("a URL loopback_url accepted");
    let origin = format!(
        "{}://{}{}/",
        u.scheme,
        u.host,
        u.port.map(|p| format!(":{p}")).unwrap_or_default()
    );
    let t = transport_for(&transport, false);
    let mut last = 0;
    for url in [format!("{base}/models"), origin] {
        let req = Request {
            method: "GET".into(),
            url: url.clone(),
            headers: vec![],
            body: vec![],
            timeout: Timeout::all(timeout_s),
            trust_env: false,
        };
        let resp = match t.send(req).await {
            Ok(mut r) => {
                let _ = r.aread().await;
                r
            }
            Err(_) => return format!("not running ({base})"),
        };
        // httpx's `is_redirect` (this version: the status alone).
        let redirect = [301, 302, 303, 307, 308].contains(&resp.status_code);
        if redirect {
            return format!("REFUSED: {url} redirects elsewhere");
        }
        if resp.status_code < 400 {
            return format!("answers at {base}");
        }
        last = resp.status_code;
    }
    format!("answers at {base} (HTTP {last} on GET; transcription not checked)")
}

/// `DeepSeekTranscription`: the endpoint has no model field and detects the language itself.
pub struct DeepSeekTranscription {
    pub name: String,
    key: Option<String>,
    pub base_url: String,
    pub last_ms: Mutex<f64>,
    pub transport: Option<Arc<dyn Transport>>,
}

/// `DeepSeekTranscription.MAX_SECONDS`: DeepSeek's per-request audio cap.
pub const DEEPSEEK_MAX_SECONDS: f64 = 120.0;

impl DeepSeekTranscription {
    pub fn new(api_key: Option<&str>, base_url: &str) -> DeepSeekTranscription {
        DeepSeekTranscription {
            name: "deepseek:asr".into(),
            key: api_key.map(String::from),
            base_url: base_url.into(),
            last_ms: Mutex::new(0.0),
            transport: None,
        }
    }

    pub fn key_missing(&self) -> bool {
        self.key.as_deref().unwrap_or("").is_empty()
    }
}

impl STT for DeepSeekTranscription {
    fn as_any(&self) -> Option<&dyn std::any::Any> {
        Some(self)
    }

    fn name(&self) -> String {
        self.name.clone()
    }

    fn key_missing(&self) -> bool {
        DeepSeekTranscription::key_missing(self)
    }

    fn transcribe<'a>(&'a self, pcm: &'a [u8], rate: i64) -> SttFuture<'a> {
        Box::pin(async move {
            if self.key_missing() {
                return Err(Box::new(missing_stt_key(&self.name)) as SttError);
            }
            // Checked before upload: a longer recording would only come back as an error after leaving the machine.
            let seconds = pcm_seconds(pcm.len(), rate);
            if seconds > DEEPSEEK_MAX_SECONDS {
                return Err(Box::new(audio_too_long("DeepSeek", seconds, DEEPSEEK_MAX_SECONDS)) as SttError);
            }
            let t0 = super::early::perf_counter();
            let (ctype, body) = multipart(&[], &pcm_to_wav(pcm, rate)?);
            let trust_env = !crate::config::is_loopback(crate::providers::http::host_of(&self.base_url).as_deref());
            let key = self.key.clone().unwrap_or_default();
            let resp = send(
                transport_for(&self.transport, trust_env),
                format!("{}/v1/tools/asr", self.base_url),
                vec![("authorization".into(), format!("Bearer {key}"))],
                ctype,
                body,
                Timeout::all(30.0),
                trust_env,
            )
            .await?;
            *self.last_ms.lock().unwrap_or_else(|e| e.into_inner()) = (super::early::perf_counter() - t0) * 1000.0;
            if resp.status_code >= 400 {
                return Err(status_error("STT", &resp));
            }
            text_field(&resp.content)
        })
    }
}

/// `FakeSTT(text)`: partial transcripts grow with audio length, like a real recognizer.
pub struct FakeSTT {
    pub text: String,
    pub calls: Mutex<i64>,
}

impl FakeSTT {
    pub fn new(text: &str) -> FakeSTT {
        FakeSTT {
            text: text.into(),
            calls: Mutex::new(0),
        }
    }

    /// What `transcribe` returns for this much audio.
    pub fn text_for(&self, pcm_len: usize, rate: i64) -> String {
        let words = split(&self.text);
        let secs = pcm_len as f64 / 2.0 / rate as f64;
        let n = ((secs * 3.0) as i64).min(words.len() as i64).max(1) as usize;
        words[..n.min(words.len())].join(" ")
    }
}

impl STT for FakeSTT {
    fn as_any(&self) -> Option<&dyn std::any::Any> {
        Some(self)
    }

    fn name(&self) -> String {
        "fake".into()
    }

    fn transcribe<'a>(&'a self, pcm: &'a [u8], rate: i64) -> SttFuture<'a> {
        Box::pin(async move {
            *self.calls.lock().unwrap_or_else(|e| e.into_inner()) += 1;
            Ok(self.text_for(pcm.len(), rate))
        })
    }
}

/// `missing_key(stt)`: true when `stt` would refuse every utterance for want of a key.
pub fn missing_key(stt: &dyn STT) -> bool {
    stt.key_missing()
}

/// `make_stt(spec, config)`.
pub fn make_stt(spec: &str, config: &Config) -> Result<Arc<dyn STT>, SttFailure> {
    let (vendor, model) = split_spec(spec);
    let language = config.stt_language.clone();
    let value = |m: String| SttFailure::new("ValueError", m);
    if vendor == "fake" {
        return Ok(Arc::new(FakeSTT::new(&model)));
    }
    if vendor == LOCAL_VENDOR {
        return Ok(Arc::new(LocalWhisper::new(
            &model,
            &config.base_url_unchecked(LOCAL_VENDOR),
            &language,
        )?));
    }
    if ["openai", "groq", "openai-compatible"].contains(&vendor.as_str()) {
        let base = config.base_url(&vendor).map_err(value)?;
        let key = config.api_key(&vendor);
        return Ok(Arc::new(
            OpenAITranscription::new(&model, key.as_deref(), &base, &vendor, &language).map_err(value)?,
        ));
    }
    if vendor == "deepseek" {
        let base = config.base_url("deepseek").map_err(value)?;
        return Ok(Arc::new(DeepSeekTranscription::new(
            config.api_key("deepseek").as_deref(),
            &base,
        )));
    }
    if is_local(spec) {
        let hint = normalize_language(Some(&language)).map_err(value)?;
        return Ok(Arc::new(super::local_speech::LocalTranscription::new(spec, &hint)));
    }
    if vendor == "gemini" {
        let base = config.base_url("gemini").map_err(value)?;
        let key = config.api_key("gemini");
        return Ok(Arc::new(
            GeminiTranscription::new(&model, key.as_deref(), &base, &language).map_err(value)?,
        ));
    }
    Err(value(format!("unknown STT {}", repr(spec))))
}
