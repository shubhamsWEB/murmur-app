//! Port of src/starling/catalog.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Live model catalogs (OpenRouter, Vercel AI Gateway) filtered to models that
//! can drive Starling: they take images and call tools.
//!
//! The catalog request is a plain GET of the public model list: no key, no
//! cookie, no prompt, no screen. It goes to the same host as the provider
//! (`config.base_url(vendor) + "/models"`), with a client of its own so no
//! default header of the model clients can ride along. The result is cached in
//! the profile folder (`data_dir/catalog/<vendor>.json`) with its fetch date for
//! 24 hours; when the network fails, the cache is used whatever its age and its
//! date is shown.
//!
//! `tested_models.json` (committed next to the Python module) lists the models that
//! passed the Starling benchmark (item 395); they are marked "tested with
//! Starling". Its content is [`TESTED_MODELS_JSON`] here.
//!
//! The GET is reqwest's (no proxy, no redirects, 15 s), or a [`Transport`] the caller passes (tests). Python's
//! `httpx.HTTPError` is [`HttpError`], named by the httpx class the failure would be. reqwest is built without a
//! TLS crypto provider: the embedding app installs one (as for the model providers) before an https fetch.

use std::collections::BTreeSet;
use std::future::Future;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;

use starling_pycompat::text::{repr, strip};
use serde_json::{Map, Value, json};

use crate::app_notes::{Replace, SharingViolation};
use crate::config::{Config, expanduser};
use crate::telemetry::{float_repr, json_str};

pub const CATALOG_VENDORS: [&str; 2] = ["openrouter", "vercel"];
pub const TTL_S: f64 = 24.0 * 3600.0;
pub const TIMEOUT_S: f64 = 15.0;
pub const USER_AGENT: &str = "starling-catalog/1";
/// A model list, not a download.
pub const MAX_BYTES: usize = 16 * 1024 * 1024;

/// src/starling/tested_models.json at Starling e369e3e.
pub const TESTED_MODELS_JSON: &str = r#"{
  "about": "Models that passed the Starling benchmark (item 395). starling models marks them 'tested with Starling'. Add an id only after it passes the benchmark.",
  "updated": "2026-12-15",
  "models": {
    "openrouter": [],
    "vercel": []
  }
}
"#;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CatalogError(pub String);

impl std::fmt::Display for CatalogError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for CatalogError {}

/// What `load` raises: a CatalogError, a ValueError (a base URL that `check_base_url` refuses, an unknown vendor's
/// parser), or another exception the Python lets through (an AttributeError on a malformed entry).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LoadError {
    Catalog(CatalogError),
    Value(String),
    Other(String),
}

impl std::fmt::Display for LoadError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            LoadError::Catalog(e) => e.fmt(f),
            LoadError::Value(s) | LoadError::Other(s) => f.write_str(s),
        }
    }
}

impl std::error::Error for LoadError {}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Model {
    pub id: String,
    pub name: String,
    pub vision: bool,
    pub tools: bool,
    pub context: i64,
    pub tested: bool,
}

impl Model {
    pub fn drives_starling(&self) -> bool {
        self.vision && self.tools
    }

    /// `dataclasses.asdict(model)`.
    pub fn to_json(&self) -> Value {
        json!({
            "id": self.id, "name": self.name, "vision": self.vision, "tools": self.tools,
            "context": self.context, "tested": self.tested,
        })
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Catalog {
    pub vendor: String,
    pub models: Vec<Model>,
    /// epoch seconds
    pub fetched_at: f64,
    /// network, cache or stale cache, plus any fetch or write failure
    pub source: String,
}

/// (year, month, day, hour, minute) in UTC of epoch seconds.
pub fn utc_parts(t: f64) -> (i64, u32, u32, u32, u32) {
    let secs = t.floor() as i64;
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    // Howard Hinnant's civil_from_days.
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    let y = yoe + era * 400 + i64::from(m <= 2);
    (y, m, d, (rem / 3600) as u32, (rem % 3600 / 60) as u32)
}

impl Catalog {
    /// The fetch time as "YYYY-MM-DD HH:MM UTC".
    pub fn date(&self) -> String {
        let (y, mo, d, h, mi) = utc_parts(self.fetched_at);
        format!("{y:04}-{mo:02}-{d:02} {h:02}:{mi:02} UTC")
    }

    pub fn filtered(&self, vision: bool, tools: bool) -> Vec<Model> {
        self.models
            .iter()
            .filter(|m| (m.vision || !vision) && (m.tools || !tools))
            .cloned()
            .collect()
    }
}

// ------------------------------------------------------------------ parsing

/// Python's truthiness of a JSON value.
fn truthy(v: &Value) -> bool {
    match v {
        Value::Null => false,
        Value::Bool(b) => *b,
        Value::Number(n) => n.as_f64().is_some_and(|f| f != 0.0),
        Value::String(s) => !s.is_empty(),
        Value::Array(a) => !a.is_empty(),
        Value::Object(o) => !o.is_empty(),
    }
}

/// `entry.get(k) or default`.
fn get_or(entry: &Map<String, Value>, k: &str, default: Value) -> Value {
    entry.get(k).filter(|v| truthy(v)).cloned().unwrap_or(default)
}

fn type_name(v: &Value) -> &'static str {
    match v {
        Value::Null => "NoneType",
        Value::Bool(_) => "bool",
        Value::Number(n) if n.is_f64() => "float",
        Value::Number(_) => "int",
        Value::String(_) => "str",
        Value::Array(_) => "list",
        Value::Object(_) => "dict",
    }
}

/// A failed entry: TypeError and ValueError skip it; anything else is raised.
enum EntryError {
    Skip,
    Raise(String),
}

/// `x.get(k)` on a value that must be a dict (AttributeError otherwise).
fn dict(v: &Value) -> Result<&Map<String, Value>, EntryError> {
    v.as_object()
        .ok_or_else(|| EntryError::Raise(format!("'{}' object has no attribute 'get'", type_name(v))))
}

/// `needle in container`.
fn py_in(needle: &str, container: &Value) -> Result<bool, EntryError> {
    match container {
        Value::Array(a) => Ok(a.iter().any(|v| v.as_str() == Some(needle))),
        Value::String(s) => Ok(s.contains(needle)),
        Value::Object(o) => Ok(o.contains_key(needle)),
        _ => Err(EntryError::Skip),
    }
}

/// Python's `str(value)` of a JSON value.
pub fn py_str(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        other => py_repr(other),
    }
}

/// Python's `repr(value)` of a JSON value.
pub fn py_repr(v: &Value) -> String {
    match v {
        Value::Null => "None".into(),
        Value::Bool(true) => "True".into(),
        Value::Bool(false) => "False".into(),
        Value::Number(n) => match n
            .as_i64()
            .map(|i| i.to_string())
            .or_else(|| n.as_u64().map(|u| u.to_string()))
        {
            Some(s) => s,
            None => float_repr(n.as_f64().unwrap_or(f64::NAN)),
        },
        Value::String(s) => repr(s),
        Value::Array(a) => format!("[{}]", a.iter().map(py_repr).collect::<Vec<_>>().join(", ")),
        Value::Object(o) => format!(
            "{{{}}}",
            o.iter()
                .map(|(k, v)| format!("{}: {}", repr(k), py_repr(v)))
                .collect::<Vec<_>>()
                .join(", ")
        ),
    }
}

/// `int(value)` (TypeError and ValueError skip the entry).
fn py_int(v: &Value) -> Result<i64, EntryError> {
    match v {
        Value::Bool(b) => Ok(*b as i64),
        Value::Number(n) => match n.as_i64() {
            Some(i) => Ok(i),
            None => {
                let f = n.as_f64().ok_or(EntryError::Skip)?;
                if !f.is_finite() {
                    return Err(EntryError::Raise("cannot convert float infinity to integer".into()));
                }
                Ok(f.trunc() as i64)
            }
        },
        Value::String(s) => crate::config::py_int(s).ok_or(EntryError::Skip),
        _ => Err(EntryError::Skip),
    }
}

fn id_and_name(entry: &Map<String, Value>) -> Result<(String, String), EntryError> {
    let id = entry.get("id").ok_or_else(|| EntryError::Raise("'id'".into()))?;
    let name = get_or(entry, "name", id.clone());
    Ok((py_str(id), py_str(&name)))
}

fn openrouter(entry: &Map<String, Value>) -> Result<Option<Model>, EntryError> {
    let arch = get_or(entry, "architecture", json!({}));
    let arch = dict(&arch)?;
    let inputs = get_or(arch, "input_modalities", json!([]));
    let outputs = get_or(arch, "output_modalities", json!(["text"]));
    if !py_in("text", &outputs)? {
        return Ok(None);
    }
    let params = get_or(entry, "supported_parameters", json!([]));
    let (id, name) = id_and_name(entry)?;
    let vision = py_in("image", &inputs)?;
    let tools = py_in("tools", &params)?;
    let context = py_int(&get_or(entry, "context_length", json!(0)))?;
    Ok(Some(Model {
        id,
        name,
        vision,
        tools,
        context,
        tested: false,
    }))
}

fn vercel(entry: &Map<String, Value>) -> Result<Option<Model>, EntryError> {
    if entry.get("type").cloned().unwrap_or(json!("language")) != json!("language") {
        return Ok(None);
    }
    let tags = get_or(entry, "tags", json!([]));
    let mods = get_or(entry, "modalities", json!({}));
    let mods = dict(&mods)?;
    if !py_in("text", &get_or(mods, "output", json!(["text"])))? {
        return Ok(None);
    }
    let (id, name) = id_and_name(entry)?;
    let vision = py_in("vision", &tags)? || py_in("image", &get_or(mods, "input", json!([])))?;
    let tools = py_in("tool-use", &tags)? || py_in("tools", &get_or(entry, "supported_parameters", json!([])))?;
    let context = py_int(&get_or(entry, "context_window", json!(0)))?;
    Ok(Some(Model {
        id,
        name,
        vision,
        tools,
        context,
        tested: false,
    }))
}

/// The models of a catalog answer that can drive Starling's lines, by id.
pub fn parse(vendor: &str, body: &Value) -> Result<Vec<Model>, LoadError> {
    let Some(Value::Array(data)) = body.as_object().and_then(|b| b.get("data")) else {
        return Err(LoadError::Catalog(CatalogError(format!(
            "{vendor} catalog: no model list in the answer"
        ))));
    };
    let parser = match vendor {
        "openrouter" => openrouter,
        "vercel" => vercel,
        other => return Err(LoadError::Other(repr(other))),
    };
    let mut out = vec![];
    for entry in data {
        let Some(entry) = entry.as_object() else { continue };
        if !entry.get("id").is_some_and(truthy) {
            continue;
        }
        match parser(entry) {
            Ok(Some(m)) => out.push(m),
            Ok(None) | Err(EntryError::Skip) => {}
            Err(EntryError::Raise(e)) => return Err(LoadError::Other(e)),
        }
    }
    out.sort_by(|a, b| a.id.cmp(&b.id));
    Ok(out)
}

// ------------------------------------------------------------------- tested

/// The ids tested_models.json marks tested for `vendor` (`path`: another file than the built-in one).
pub fn tested_ids(vendor: &str, path: Option<&Path>) -> BTreeSet<String> {
    let text = match path {
        Some(p) => match std::fs::read(p).ok().and_then(|b| String::from_utf8(b).ok()) {
            Some(t) => t,
            None => return BTreeSet::new(),
        },
        None => TESTED_MODELS_JSON.to_string(),
    };
    let Ok(data) = serde_json::from_str::<Value>(&text) else {
        return BTreeSet::new();
    };
    let ids = data
        .as_object()
        .and_then(|d| d.get("models"))
        .and_then(Value::as_object)
        .and_then(|m| m.get(vendor));
    match ids {
        Some(Value::Array(ids)) => ids.iter().filter_map(|i| i.as_str().map(str::to_string)).collect(),
        _ => BTreeSet::new(),
    }
}

// -------------------------------------------------------------------- fetch

pub fn catalog_url(vendor: &str, cfg: &Config) -> Result<String, LoadError> {
    if !CATALOG_VENDORS.contains(&vendor) {
        return Err(LoadError::Catalog(CatalogError(format!(
            "no public catalog for {}; pick one of: {}",
            repr(vendor),
            CATALOG_VENDORS.join(", ")
        ))));
    }
    Ok(format!("{}/models", cfg.base_url(vendor).map_err(LoadError::Value)?))
}

/// A response to the catalog GET.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HttpResponse {
    pub status: u16,
    pub body: Vec<u8>,
}

/// `httpx.HTTPError`: `name` is the httpx exception class ("ConnectError", "ReadTimeout", ...).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HttpError {
    pub name: String,
}

pub type BoxFuture<T> = Pin<Box<dyn Future<Output = T> + Send>>;

/// `httpx.BaseTransport`: GET this URL.
pub type Transport = Arc<dyn Fn(String) -> BoxFuture<Result<HttpResponse, HttpError>> + Send + Sync>;

/// What `fetch` raises.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FetchError {
    Catalog(CatalogError),
    Http(HttpError),
}

fn http_error_name(e: &reqwest::Error) -> &'static str {
    if e.is_connect() && e.is_timeout() {
        "ConnectTimeout"
    } else if e.is_timeout() {
        "ReadTimeout"
    } else if e.is_connect() {
        "ConnectError"
    } else if e.is_builder() {
        "UnsupportedProtocol"
    } else if e.is_body() || e.is_decode() {
        "ReadError"
    } else {
        "RemoteProtocolError"
    }
}

/// The default transport: a fresh client with no proxy, no redirects, no cookies, 15 s; reads at most one byte
/// past MAX_BYTES.
async fn reqwest_get(url: String) -> Result<HttpResponse, HttpError> {
    let err = |e: reqwest::Error| HttpError {
        name: http_error_name(&e).into(),
    };
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs_f64(TIMEOUT_S))
        .redirect(reqwest::redirect::Policy::none())
        .no_proxy()
        .build()
        .map_err(err)?;
    let mut resp = client
        .get(&url)
        .header("user-agent", USER_AGENT)
        .header("accept", "application/json")
        .send()
        .await
        .map_err(err)?;
    let status = resp.status().as_u16();
    let mut body = vec![];
    while let Some(chunk) = resp.chunk().await.map_err(err)? {
        body.extend_from_slice(&chunk);
        if body.len() > MAX_BYTES {
            break;
        }
    }
    Ok(HttpResponse { status, body })
}

/// GET the public model list. Only user-agent and accept headers are sent:
/// no key, no cookie (a fresh client with no cookie jar shared with anything).
pub async fn fetch(url: &str, transport: Option<&Transport>) -> Result<Value, FetchError> {
    let resp = match transport {
        Some(t) => t(url.to_string()).await,
        None => reqwest_get(url.to_string()).await,
    }
    .map_err(FetchError::Http)?;
    let host = crate::open_links::urlparse::urlsplit(url)
        .ok()
        .and_then(|u| u.hostname())
        .unwrap_or_default();
    if resp.status >= 400 {
        return Err(FetchError::Catalog(CatalogError(format!(
            "HTTP {} from {host}",
            resp.status
        ))));
    }
    if resp.body.len() > MAX_BYTES {
        return Err(FetchError::Catalog(CatalogError(format!(
            "catalog from {host} is larger than {} MB",
            MAX_BYTES / (1 << 20)
        ))));
    }
    serde_json::from_slice(&resp.body)
        .map_err(|_| FetchError::Catalog(CatalogError(format!("catalog from {host} is not JSON"))))
}

pub fn cache_path(cfg: &Config, vendor: &str) -> PathBuf {
    expanduser(Path::new(&cfg.data_dir))
        .join("catalog")
        .join(format!("{vendor}.json"))
}

/// `_valid_cached_model`: a string such as "false" would pass the capability filters by truthiness.
pub fn valid_cached_model(row: &Value) -> bool {
    let Some(row) = row.as_object() else { return false };
    row.get("id")
        .and_then(Value::as_str)
        .is_some_and(|id| !strip(id).is_empty())
        && row.get("name").is_some_and(Value::is_string)
        && row.get("vision").is_some_and(Value::is_boolean)
        && row.get("tools").is_some_and(Value::is_boolean)
        && row.get("context").and_then(Value::as_i64).is_some_and(|c| c >= 0)
        && !row.get("context").is_some_and(Value::is_f64)
}

/// `float(x)` of a JSON value, or None where Python raises.
fn py_float(v: &Value) -> Option<f64> {
    match v {
        Value::Bool(b) => Some(*b as i64 as f64),
        Value::Number(n) => n.as_f64(),
        Value::String(s) => crate::config::py_float(s),
        _ => None,
    }
}

/// `_read_cache`: (fetched_at, models), or None for a missing or malformed cache.
pub fn read_cache(path: &Path) -> Option<(f64, Vec<Model>)> {
    let text = std::fs::read(path).ok().and_then(|b| String::from_utf8(b).ok())?;
    let data: Value = serde_json::from_str(&text).ok()?;
    let data = data.as_object()?;
    let rows = data.get("models")?.as_array()?;
    if !rows.iter().all(valid_cached_model) {
        return None;
    }
    let models = rows
        .iter()
        .map(|m| Model {
            id: m["id"].as_str().unwrap_or_default().to_string(),
            name: m["name"].as_str().unwrap_or_default().to_string(),
            vision: m["vision"].as_bool().unwrap_or(false),
            tools: m["tools"].as_bool().unwrap_or(false),
            context: m["context"].as_i64().unwrap_or(0),
            tested: false,
        })
        .collect();
    Some((py_float(data.get("fetched_at")?)?, models))
}

/// On Windows another refresh can briefly hold the destination open.
/// Retry only the rename, never the download.
fn replace_cache(src: &Path, path: &Path, replace: Option<&Replace>) -> std::io::Result<()> {
    let op = || match replace {
        Some(f) => f(src, path),
        None => std::fs::rename(src, path),
    };
    let shared = |e: &std::io::Error| {
        e.get_ref()
            .and_then(|i| i.downcast_ref::<SharingViolation>())
            .is_some_and(|v| matches!(v.0, 5 | 32))
            || cfg!(windows) && matches!(e.raw_os_error(), Some(5 | 32))
    };
    for delay in [0.001, 0.004, 0.016, 0.032] {
        match op() {
            Err(e) if shared(&e) => std::thread::sleep(Duration::from_secs_f64(delay)),
            r => return r,
        }
    }
    op()
}

/// `tempfile.NamedTemporaryFile("w", dir=dir, delete=False)`: a new private file named tmpXXXXXXXX.
fn named_temp(dir: &Path) -> std::io::Result<(PathBuf, std::fs::File)> {
    use std::hash::{BuildHasher, Hasher};
    for _ in 0..100 {
        let mut h = std::collections::hash_map::RandomState::new().build_hasher();
        h.write_u32(std::process::id());
        let path = dir.join(format!("tmp{:08x}", h.finish() as u32));
        let mut o = std::fs::OpenOptions::new();
        o.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            o.mode(0o600);
        }
        match o.open(&path) {
            Ok(f) => return Ok((path, f)),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
    Err(std::io::Error::new(
        std::io::ErrorKind::AlreadyExists,
        "No usable temporary file name found",
    ))
}

/// The cache file's text: `json.dump({"fetched_at": t, "models": rows})`, rows without `tested`.
pub fn cache_text(fetched_at: f64, models: &[Model]) -> String {
    let rows: Vec<String> = models
        .iter()
        .map(|m| {
            format!(
                "{{\"id\": {}, \"name\": {}, \"vision\": {}, \"tools\": {}, \"context\": {}}}",
                json_str(&m.id, true),
                json_str(&m.name, true),
                m.vision,
                m.tools,
                m.context
            )
        })
        .collect();
    format!(
        "{{\"fetched_at\": {}, \"models\": [{}]}}",
        float_repr(fetched_at),
        rows.join(", ")
    )
}

/// `_write_cache`: through a new temp file in the same folder and an atomic replace.
pub fn write_cache(path: &Path, fetched_at: f64, models: &[Model], replace: Option<&Replace>) -> std::io::Result<()> {
    let dir = path.parent().unwrap_or(Path::new("."));
    std::fs::create_dir_all(dir)?;
    // Concurrent refreshes need separate files. Close before replacing on Windows.
    let (tmp, mut fh) = named_temp(dir)?;
    let result = (|| {
        fh.write_all(cache_text(fetched_at, models).as_bytes())?;
        fh.flush()?;
        drop(fh);
        replace_cache(&tmp, path, replace)
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    result
}

/// `load`'s keyword arguments.
#[derive(Clone, Default)]
pub struct LoadOptions {
    pub refresh: bool,
    /// `now` (time.time by default).
    pub now: Option<Arc<dyn Fn() -> f64 + Send + Sync>>,
    pub transport: Option<Transport>,
    pub tested_path: Option<PathBuf>,
    /// `os.replace` for the cache file (tests).
    pub replace: Option<Replace>,
}

/// The catalog for `vendor`: from the cache when under 24 h old (unless
/// `refresh`), else from the network, else the stale cache with its date.
pub async fn load(vendor: &str, cfg: &Config, opts: &LoadOptions) -> Result<Catalog, LoadError> {
    let url = catalog_url(vendor, cfg)?;
    let path = cache_path(cfg, vendor);
    let cached = read_cache(&path);
    let t = match &opts.now {
        Some(now) => now(),
        None => crate::clock::wall_now(),
    };
    let mut cat = match &cached {
        Some((at, models)) if !opts.refresh && 0.0 <= t - at && t - at < TTL_S => Catalog {
            vendor: vendor.into(),
            models: models.clone(),
            fetched_at: *at,
            source: "cache".into(),
        },
        _ => {
            let fetched = match fetch(&url, opts.transport.as_ref()).await {
                Ok(body) => match parse(vendor, &body) {
                    Ok(models) => Ok(models),
                    Err(LoadError::Catalog(c)) => Err(FetchError::Catalog(c)),
                    // Not a CatalogError: an exception the Python does not catch here.
                    Err(other) => return Err(other),
                },
                Err(e) => Err(e),
            };
            match fetched {
                Ok(models) => {
                    let mut cat = Catalog {
                        vendor: vendor.into(),
                        models,
                        fetched_at: t,
                        source: "network".into(),
                    };
                    if write_cache(&path, t, &cat.models, opts.replace.as_ref()).is_err() {
                        cat.source = "network (cache write failed)".into();
                    }
                    cat
                }
                Err(e) => {
                    let reason = match e {
                        FetchError::Catalog(c) => c.0,
                        FetchError::Http(h) => h.name,
                    };
                    let Some((at, models)) = cached else {
                        return Err(LoadError::Catalog(CatalogError(format!(
                            "could not fetch the {vendor} catalog ({reason}) and there is no cached copy"
                        ))));
                    };
                    Catalog {
                        vendor: vendor.into(),
                        models,
                        fetched_at: at,
                        source: format!("stale cache (network failed: {reason})"),
                    }
                }
            }
        }
    };
    let tested = tested_ids(vendor, opts.tested_path.as_deref());
    for m in cat.models.iter_mut() {
        m.tested = tested.contains(&m.id);
    }
    Ok(cat)
}

/// Shape the app reads (`starling models --json`).
pub fn to_json(cat: &Catalog, models: &[Model]) -> Value {
    json!({
        "vendor": cat.vendor,
        "fetched_at": cat.date(),
        "source": cat.source,
        "models": models.iter().map(Model::to_json).collect::<Vec<_>>(),
    })
}
