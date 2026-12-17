//! Port of src/starling/providers/_http.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Small shared HTTP helpers for adapters (one HTTP client, no vendor SDKs).
//!
//! The Python uses httpx; this is reqwest (rustls, the system proxy) behind a small [`Transport`] trait, so a test or
//! the embedding app can hand in its own ([`set_transport`]) and see every request whole. What httpx does that the
//! adapters rely on is kept here:
//!
//! - one pooled client per base URL and runtime (httpx: per event loop), with `user-agent: starling/0.1`;
//! - no proxy and no environment for a loopback base URL (`trust_env=False`), the system proxy otherwise;
//! - redirects are not followed; a JSON body is sent compact with `content-type: application/json`;
//! - the timeouts: 10 s to connect, 60 s for each read (httpx's read timeout is per read, so a reply that keeps
//!   streaming never times out); `post_json(timeout=t)` uses `t` for both;
//! - `aiter_lines`: incremental UTF-8 with U+FFFD for bad bytes, Python's `str.splitlines` line ends (CR, LF, CRLF,
//!   VT, FF, FS, GS, RS, NEL, LS, PS), a trailing CR held until the next chunk says whether LF follows;
//! - transport failures keep httpx's class names (`ConnectError`, `ReadTimeout`, ...) for `redact.error_text`.
//!
//! Differences: reqwest has no separate write and pool timeouts (the read timeout also covers the wait for the
//! response headers); no `accept-encoding` is sent (no compression is built in), so replies come uncompressed. With
//! `rustls-no-provider` (as murmur-shell builds reqwest) the app installs the TLS crypto provider at start; without one
//! a request fails with a ConnectError saying so instead of panicking.

use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex, RwLock};
use std::time::Duration;

use futures_util::{Stream, StreamExt};
use serde_json::Value;

use crate::providers::base::{Co, Generator, ProviderError, StreamError, TimingCell, generator};
use crate::providers::pyjson::{self, Py, PyDict, loads};

/// `httpx.Timeout(connect=10.0, read=60.0, write=30.0, pool=10.0)`
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Timeout {
    pub connect: f64,
    pub read: f64,
    pub write: f64,
    pub pool: f64,
}

impl Timeout {
    /// `httpx.Timeout(t)`: one value for all four.
    pub fn all(t: f64) -> Timeout {
        Timeout {
            connect: t,
            read: t,
            write: t,
            pool: t,
        }
    }
}

pub const DEFAULT_TIMEOUT: Timeout = Timeout {
    connect: 10.0,
    read: 60.0,
    write: 30.0,
    pool: 10.0,
};
pub const USER_AGENT: &str = "starling/0.1";

// ------------------------------------------------------------------------------------------------------ errors

/// The httpx exception classes a request can raise.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HttpErrorKind {
    ConnectError,
    ConnectTimeout,
    ReadTimeout,
    WriteTimeout,
    PoolTimeout,
    ReadError,
    WriteError,
    RemoteProtocolError,
    LocalProtocolError,
    ProxyError,
    UnsupportedProtocol,
    InvalidURL,
    DecodingError,
    HTTPStatusError,
}

impl HttpErrorKind {
    /// The class name, as `type(exc).__name__`.
    pub fn name(&self) -> &'static str {
        match self {
            HttpErrorKind::ConnectError => "ConnectError",
            HttpErrorKind::ConnectTimeout => "ConnectTimeout",
            HttpErrorKind::ReadTimeout => "ReadTimeout",
            HttpErrorKind::WriteTimeout => "WriteTimeout",
            HttpErrorKind::PoolTimeout => "PoolTimeout",
            HttpErrorKind::ReadError => "ReadError",
            HttpErrorKind::WriteError => "WriteError",
            HttpErrorKind::RemoteProtocolError => "RemoteProtocolError",
            HttpErrorKind::LocalProtocolError => "LocalProtocolError",
            HttpErrorKind::ProxyError => "ProxyError",
            HttpErrorKind::UnsupportedProtocol => "UnsupportedProtocol",
            HttpErrorKind::InvalidURL => "InvalidURL",
            HttpErrorKind::DecodingError => "DecodingError",
            HttpErrorKind::HTTPStatusError => "HTTPStatusError",
        }
    }

    /// By class name (a test transport raising `httpx.ConnectError`).
    pub fn from_name(name: &str) -> Option<HttpErrorKind> {
        use HttpErrorKind::*;
        [
            ConnectError,
            ConnectTimeout,
            ReadTimeout,
            WriteTimeout,
            PoolTimeout,
            ReadError,
            WriteError,
            RemoteProtocolError,
            LocalProtocolError,
            ProxyError,
            UnsupportedProtocol,
            InvalidURL,
            DecodingError,
            HTTPStatusError,
        ]
        .into_iter()
        .find(|k| k.name() == name)
    }

    /// `httpx.TimeoutException`
    pub fn is_timeout(&self) -> bool {
        matches!(
            self,
            HttpErrorKind::ConnectTimeout
                | HttpErrorKind::ReadTimeout
                | HttpErrorKind::WriteTimeout
                | HttpErrorKind::PoolTimeout
        )
    }
}

/// An httpx exception: its class, its message and the host of the request it carries.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HttpError {
    pub kind: HttpErrorKind,
    pub message: String,
    pub host: Option<String>,
}

impl HttpError {
    pub fn new(kind: HttpErrorKind, message: impl Into<String>, url: &str) -> HttpError {
        HttpError {
            kind,
            message: message.into(),
            host: host_of(url),
        }
    }
}

impl std::fmt::Display for HttpError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for HttpError {}

// ------------------------------------------------------------------------------------------------- transport

/// One request as it goes on the wire.
#[derive(Clone, Debug, PartialEq)]
pub struct Request {
    pub method: String,
    pub url: String,
    /// Names as written, in order: the client's (`user-agent`) first, then the request's.
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
    pub timeout: Timeout,
    /// httpx `trust_env`: use the proxy settings (false for a loopback base URL).
    pub trust_env: bool,
}

impl Request {
    /// A header's value, by name in any case.
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.as_str())
    }
}

/// The body of a response as it arrives.
pub type ByteStream = Pin<Box<dyn Stream<Item = Result<Vec<u8>, HttpError>> + Send>>;

/// A response whose headers have arrived; the body streams.
pub struct Response {
    pub status_code: u16,
    pub headers: Vec<(String, String)>,
    pub url: String,
    pub body: ByteStream,
}

impl Response {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.as_str())
    }

    /// `response.is_success` (2xx)
    pub fn is_success(&self) -> bool {
        (200..300).contains(&self.status_code)
    }

    /// `await response.aread()`
    pub async fn aread(&mut self) -> Result<Vec<u8>, HttpError> {
        let mut out = Vec::new();
        while let Some(chunk) = self.body.next().await {
            out.extend(chunk?);
        }
        Ok(out)
    }

    /// `response.aiter_lines()`
    pub fn aiter_lines(self) -> impl Stream<Item = Result<String, HttpError>> + Send {
        let body = self.body;
        futures_util::stream::unfold(
            (
                body,
                Utf8Decoder::default(),
                LineDecoder::default(),
                std::collections::VecDeque::new(),
                false,
            ),
            |(mut body, mut text, mut lines, mut ready, mut ended)| async move {
                loop {
                    if let Some(line) = ready.pop_front() {
                        return Some((Ok(line), (body, text, lines, ready, ended)));
                    }
                    if ended {
                        return None;
                    }
                    match body.next().await {
                        Some(Ok(bytes)) => {
                            let t = text.decode(&bytes);
                            if !t.is_empty() {
                                ready.extend(lines.decode(&t));
                            }
                        }
                        Some(Err(e)) => {
                            ended = true;
                            return Some((Err(e), (body, text, lines, ready, ended)));
                        }
                        None => {
                            ended = true;
                            let t = text.flush();
                            if !t.is_empty() {
                                ready.extend(lines.decode(&t));
                            }
                            ready.extend(lines.flush());
                        }
                    }
                }
            },
        )
    }
}

/// A complete response (`await client.post(...)`).
#[derive(Clone, Debug, PartialEq)]
pub struct FullResponse {
    pub status_code: u16,
    pub headers: Vec<(String, String)>,
    pub url: String,
    pub content: Vec<u8>,
}

impl FullResponse {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.as_str())
    }

    pub fn is_success(&self) -> bool {
        (200..300).contains(&self.status_code)
    }

    /// `response.text` (UTF-8, bad bytes as U+FFFD).
    pub fn text(&self) -> String {
        String::from_utf8_lossy(&self.content).into_owned()
    }

    /// `response.json()` as Python reads it.
    pub fn json_py(&self) -> Result<Py, StreamError> {
        pyjson::loads_bytes(&self.content).map_err(json_error)
    }

    /// `response.json()` as a serde_json value (NaN and infinities become null).
    pub fn json(&self) -> Result<Value, StreamError> {
        self.json_py().map(|v| pyjson::to_value(&v))
    }

    /// `response.raise_for_status()` with httpx's message.
    pub fn raise_for_status(&self) -> Result<(), HttpError> {
        if self.is_success() {
            return Ok(());
        }
        let error_type = match self.status_code / 100 {
            1 => "Informational response",
            3 => "Redirect response",
            4 => "Client error",
            5 => "Server error",
            _ => "Invalid status code",
        };
        let reason = reason_phrase(self.status_code);
        let mut message = format!("{error_type} '{} {reason}' for url '{}'\n", self.status_code, self.url);
        if (300..400).contains(&self.status_code)
            && let Some(location) = self.header("location")
        {
            message.push_str(&format!("Redirect location: '{location}'\n"));
        }
        message.push_str(&format!(
            "For more information check: https://developer.mozilla.org/en-US/docs/Web/HTTP/Status/{}",
            self.status_code
        ));
        Err(HttpError::new(HttpErrorKind::HTTPStatusError, message, &self.url))
    }
}

fn reason_phrase(status: u16) -> &'static str {
    reqwest::StatusCode::from_u16(status)
        .ok()
        .and_then(|s| s.canonical_reason())
        .unwrap_or("")
}

/// A JSONDecodeError (or RecursionError) as the exception it is in Python.
pub fn json_error(e: pyjson::JsonError) -> StreamError {
    StreamError::Python {
        type_name: e.type_name().to_string(),
        message: e.to_string(),
    }
}

/// What sends requests: reqwest by default, a stub in tests, or whatever the app hands in.
pub trait Transport: Send + Sync {
    fn send(&self, request: Request) -> Pin<Box<dyn Future<Output = Result<Response, HttpError>> + Send>>;
}

fn transport_slot() -> &'static RwLock<Option<Arc<dyn Transport>>> {
    static SLOT: RwLock<Option<Arc<dyn Transport>>> = RwLock::new(None);
    &SLOT
}

/// Send every adapter request through `transport` (None: back to reqwest). For tests and for an app that brings its
/// own HTTP stack.
pub fn set_transport(transport: Option<Arc<dyn Transport>>) {
    *transport_slot().write().unwrap_or_else(|e| e.into_inner()) = transport;
}

fn override_transport() -> Option<Arc<dyn Transport>> {
    transport_slot().read().unwrap_or_else(|e| e.into_inner()).clone()
}

// --------------------------------------------------------------------------------------------- reqwest transport

/// reqwest with httpx's behaviour: no redirects, the proxy only when `trust_env`, connect and per-read timeouts.
pub struct ReqwestTransport {
    client: Result<reqwest::Client, String>,
}

impl ReqwestTransport {
    pub fn new(trust_env: bool) -> ReqwestTransport {
        let build = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let mut b = reqwest::Client::builder().redirect(reqwest::redirect::Policy::none());
            if !trust_env {
                b = b.no_proxy();
            }
            b.build()
        }));
        let client = match build {
            Ok(Ok(c)) => Ok(c),
            Ok(Err(e)) => Err(error_chain(&e)),
            Err(_) => Err("no TLS crypto provider is installed (install rustls' ring provider at start)".into()),
        };
        ReqwestTransport { client }
    }

    /// Whether the client could be built (false without a TLS crypto provider).
    pub fn ready(&self) -> bool {
        self.client.is_ok()
    }
}

fn error_chain(e: &dyn std::error::Error) -> String {
    let mut msg = e.to_string();
    let mut src = e.source();
    while let Some(s) = src {
        let t = s.to_string();
        if !msg.contains(&t) {
            msg = format!("{msg}: {t}");
        }
        src = s.source();
    }
    msg
}

fn map_reqwest(e: &reqwest::Error, url: &str) -> HttpError {
    let kind = if e.is_builder() {
        if url.contains("://") && !url.starts_with("http://") && !url.starts_with("https://") {
            HttpErrorKind::UnsupportedProtocol
        } else {
            HttpErrorKind::InvalidURL
        }
    } else if e.is_connect() {
        if e.is_timeout() {
            HttpErrorKind::ConnectTimeout
        } else {
            HttpErrorKind::ConnectError
        }
    } else if e.is_timeout() {
        HttpErrorKind::ReadTimeout
    } else if e.is_decode() {
        HttpErrorKind::DecodingError
    } else if e.is_body() || e.is_request() {
        let chain = error_chain(e);
        if chain.contains("incomplete") || chain.contains("closed before") || chain.contains("unexpected end") {
            HttpErrorKind::RemoteProtocolError
        } else {
            HttpErrorKind::ReadError
        }
    } else {
        HttpErrorKind::RemoteProtocolError
    };
    let message = match std::error::Error::source(e) {
        Some(s) => error_chain(s),
        None => e.to_string(),
    };
    HttpError::new(kind, message, url)
}

fn secs(t: f64) -> Duration {
    Duration::from_secs_f64(if t.is_finite() && t > 0.0 { t } else { 0.0 })
}

impl Transport for ReqwestTransport {
    fn send(&self, request: Request) -> Pin<Box<dyn Future<Output = Result<Response, HttpError>> + Send>> {
        let client = self.client.clone();
        Box::pin(async move {
            let url = request.url.clone();
            let client = client.map_err(|m| HttpError::new(HttpErrorKind::ConnectError, m, &url))?;
            let method = reqwest::Method::from_bytes(request.method.as_bytes())
                .map_err(|_| HttpError::new(HttpErrorKind::LocalProtocolError, "invalid method", &url))?;
            let mut rb = client.request(method, &url);
            for (k, v) in &request.headers {
                rb = rb.header(k.as_str(), v.as_str());
            }
            if !request.body.is_empty() || request.method == "POST" {
                rb = rb.body(request.body.clone());
            }
            let wait = secs(request.timeout.connect) + secs(request.timeout.read);
            let resp = match tokio::time::timeout(wait, rb.send()).await {
                Ok(Ok(r)) => r,
                Ok(Err(e)) => return Err(map_reqwest(&e, &url)),
                Err(_) => return Err(HttpError::new(HttpErrorKind::ReadTimeout, "", &url)),
            };
            let status_code = resp.status().as_u16();
            let headers = resp
                .headers()
                .iter()
                .map(|(k, v)| {
                    (
                        k.as_str().to_string(),
                        String::from_utf8_lossy(v.as_bytes()).into_owned(),
                    )
                })
                .collect();
            let read = secs(request.timeout.read);
            let body_url = url.clone();
            let bytes = resp.bytes_stream();
            let body = futures_util::stream::unfold(
                (Box::pin(bytes), body_url, false),
                move |(mut bytes, url, done)| async move {
                    if done {
                        return None;
                    }
                    match tokio::time::timeout(read, bytes.next()).await {
                        Ok(Some(Ok(b))) => Some((Ok(b.to_vec()), (bytes, url, false))),
                        Ok(Some(Err(e))) => {
                            let err = map_reqwest(&e, &url);
                            Some((Err(err), (bytes, url, true)))
                        }
                        Ok(None) => None,
                        Err(_) => {
                            let err = HttpError::new(HttpErrorKind::ReadTimeout, "", &url);
                            Some((Err(err), (bytes, url, true)))
                        }
                    }
                },
            );
            Ok(Response {
                status_code,
                headers,
                url,
                body: Box::pin(body),
            })
        })
    }
}

// ------------------------------------------------------------------------------------------------------ client

/// An `httpx.AsyncClient`: its default headers, timeout and proxy use, over a transport.
#[derive(Clone)]
pub struct Client {
    transport: Arc<dyn Transport>,
    pub headers: Vec<(String, String)>,
    pub timeout: Timeout,
    pub trust_env: bool,
}

/// base URL -> (runtime, pooled client). reqwest's pooled connections belong to the runtime that opened them, so a
/// client is not handed to another runtime (the Python keys its pool by event loop for the same reason).
type Pool = HashMap<String, (Option<tokio::runtime::Id>, Client)>;

fn pool() -> &'static Mutex<Pool> {
    static POOL: std::sync::OnceLock<Mutex<Pool>> = std::sync::OnceLock::new();
    POOL.get_or_init(|| Mutex::new(HashMap::new()))
}

fn current_runtime() -> Option<tokio::runtime::Id> {
    tokio::runtime::Handle::try_current().ok().map(|h| h.id())
}

/// A URL's scheme, host and port as httpx normalizes them: scheme and host lowercased, a non-ASCII host in IDNA
/// ("xn--..."), an IPv6 host as written (in brackets), the scheme's default port dropped.
fn url_parts(url: &str) -> Option<(String, String, Option<u32>)> {
    let (scheme, rest) = url.split_once("://")?;
    let scheme = scheme.to_ascii_lowercase();
    let authority = &rest[..rest.find(['/', '?', '#']).unwrap_or(rest.len())];
    let hostport = authority.rsplit_once('@').map_or(authority, |(_, h)| h);
    let (host, port) = if hostport.starts_with('[') {
        let close = hostport.find(']')?;
        let port = hostport[close + 1..].strip_prefix(':');
        (hostport[..=close].to_ascii_lowercase(), port)
    } else {
        match hostport.rsplit_once(':') {
            Some((h, p)) => (h.to_string(), Some(p)),
            None => (hostport.to_string(), None),
        }
    };
    let host = if host.is_ascii() {
        host.to_ascii_lowercase()
    } else {
        // IDNA, as httpx encodes a Unicode host.
        reqwest::Url::parse(&format!("{scheme}://{host}/"))
            .ok()?
            .host_str()?
            .to_string()
    };
    let port = match port {
        None | Some("") => None,
        Some(p) => Some(p.parse::<u32>().ok()?),
    };
    let default = match scheme.as_str() {
        "http" | "ws" => Some(80),
        "https" | "wss" => Some(443),
        _ => None,
    };
    let port = if port == default { None } else { port };
    Some((scheme, host, port))
}

/// Keep local and remote pools separate without caching paths or query strings.
pub fn origin(url: &str) -> String {
    match url_parts(url) {
        Some((scheme, host, Some(port))) => format!("{scheme}://{host}:{port}"),
        Some((scheme, host, None)) => format!("{scheme}://{host}"),
        None => url.to_string(),
    }
}

/// `httpx.URL(url).host`: lowercased, IPv6 without brackets, an IDNA host ("xn--...") read back as Unicode.
pub fn host_of(url: &str) -> Option<String> {
    let (_, host, _) = url_parts(url)?;
    let host = host
        .strip_prefix('[')
        .and_then(|h| h.strip_suffix(']'))
        .unwrap_or(&host)
        .to_string();
    if host.starts_with("xn--") {
        return Some(
            host.split('.')
                .map(|label| punycode_label(label).unwrap_or_else(|| label.to_string()))
                .collect::<Vec<_>>()
                .join("."),
        );
    }
    Some(host)
}

/// One IDNA label "xn--..." decoded (RFC 3492); None for a label that is not one or does not decode.
fn punycode_label(label: &str) -> Option<String> {
    let input = label.strip_prefix("xn--")?;
    let (base, rest) = match input.rfind('-') {
        Some(i) => (&input[..i], &input[i + 1..]),
        None => ("", input),
    };
    if !base.is_ascii() {
        return None;
    }
    let mut out: Vec<char> = base.chars().collect();
    let (base_, tmin, tmax, skew, damp) = (36u32, 1u32, 26u32, 38u32, 700u32);
    let (mut n, mut i, mut bias) = (128u32, 0u32, 72u32);
    let digits: Vec<u8> = rest.bytes().collect();
    let mut pos = 0;
    while pos < digits.len() {
        let old_i = i;
        let mut w = 1u32;
        let mut k = base_;
        loop {
            let c = *digits.get(pos)?;
            pos += 1;
            let digit = match c {
                b'a'..=b'z' => c - b'a',
                b'A'..=b'Z' => c - b'A',
                b'0'..=b'9' => c - b'0' + 26,
                _ => return None,
            } as u32;
            i = i.checked_add(digit.checked_mul(w)?)?;
            let t = if k <= bias {
                tmin
            } else if k >= bias + tmax {
                tmax
            } else {
                k - bias
            };
            if digit < t {
                break;
            }
            w = w.checked_mul(base_ - t)?;
            k += base_;
        }
        let len = out.len() as u32 + 1;
        let mut delta = if old_i == 0 {
            (i - old_i) / damp
        } else {
            (i - old_i) / 2
        };
        delta += delta / len;
        let mut kk = 0;
        while delta > ((base_ - tmin) * tmax) / 2 {
            delta /= base_ - tmin;
            kk += base_;
        }
        bias = kk + (base_ - tmin + 1) * delta / (delta + skew);
        n = n.checked_add(i / len)?;
        i %= len;
        out.insert(i as usize, char::from_u32(n)?);
        i += 1;
    }
    Some(out.into_iter().collect())
}

/// One pooled client per base URL and runtime so TLS sessions are reused. A local model should not require NO_PROXY
/// to be reachable: a loopback base URL gets a client without the proxy settings.
pub fn client(base_url: &str) -> Client {
    let rt = current_runtime();
    let mut pool = pool().lock().unwrap_or_else(|e| e.into_inner());
    if let Some(over) = override_transport() {
        let trust_env = !loopback_url(base_url);
        return Client {
            transport: over,
            headers: vec![("user-agent".into(), USER_AGENT.into())],
            timeout: DEFAULT_TIMEOUT,
            trust_env,
        };
    }
    if let Some((owner, c)) = pool.get(base_url)
        && *owner == rt
    {
        return c.clone();
    }
    let trust_env = !loopback_url(base_url);
    let c = Client {
        transport: Arc::new(ReqwestTransport::new(trust_env)),
        headers: vec![("user-agent".into(), USER_AGENT.into())],
        timeout: DEFAULT_TIMEOUT,
        trust_env,
    };
    pool.insert(base_url.to_string(), (rt, c.clone()));
    c
}

/// `httpx.AsyncClient(timeout=t)` as openai_responses makes one: its own, with the environment's proxy settings and
/// no Starling user agent.
pub fn fresh_client(timeout: Timeout) -> Client {
    let transport: Arc<dyn Transport> = match override_transport() {
        Some(t) => t,
        None => Arc::new(ReqwestTransport::new(true)),
    };
    Client {
        transport,
        headers: Vec::new(),
        timeout,
        trust_env: true,
    }
}

/// Close this runtime's pooled clients (the next request opens new connections).
pub async fn aclose_all() {
    let rt = current_runtime();
    pool()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .retain(|_, (owner, _)| *owner != rt);
}

fn loopback_url(url: &str) -> bool {
    crate::config::is_loopback(host_of(url).as_deref())
}

impl Client {
    /// A client over the given transport (tests, an app's own HTTP stack).
    pub fn with_transport(transport: Arc<dyn Transport>, trust_env: bool) -> Client {
        Client {
            transport,
            headers: vec![("user-agent".into(), USER_AGENT.into())],
            timeout: DEFAULT_TIMEOUT,
            trust_env,
        }
    }

    /// Whether this client reads the proxy settings (`client.trust_env`).
    pub fn trust_env(&self) -> bool {
        self.trust_env
    }

    /// The same pooled client (`a is b`).
    pub fn same(&self, other: &Client) -> bool {
        Arc::ptr_eq(&self.transport, &other.transport)
    }

    fn build(
        &self,
        method: &str,
        url: &str,
        headers: &[(String, String)],
        json: Option<&Value>,
        timeout: Option<Timeout>,
    ) -> Request {
        let mut all: Vec<(String, String)> = Vec::new();
        for (k, v) in self.headers.iter().chain(headers.iter()) {
            match all.iter_mut().find(|(n, _)| n.eq_ignore_ascii_case(k)) {
                Some(slot) => slot.1 = v.clone(),
                None => all.push((k.clone(), v.clone())),
            }
        }
        let mut body = Vec::new();
        if let Some(json) = json {
            if !all.iter().any(|(n, _)| n.eq_ignore_ascii_case("content-type")) {
                all.push(("content-type".into(), "application/json".into()));
            }
            body = serde_json::to_vec(json).unwrap_or_default();
        }
        Request {
            method: method.to_string(),
            url: url.to_string(),
            headers: all,
            body,
            timeout: timeout.unwrap_or(self.timeout),
            trust_env: self.trust_env,
        }
    }

    /// `client.stream(method, url, headers=..., json=...)`: the response once its headers are in.
    pub async fn stream(
        &self,
        method: &str,
        url: &str,
        headers: &[(String, String)],
        json: Option<&Value>,
    ) -> Result<Response, HttpError> {
        self.transport.send(self.build(method, url, headers, json, None)).await
    }

    /// `await client.request(...)`: the whole response.
    pub async fn request(
        &self,
        method: &str,
        url: &str,
        headers: &[(String, String)],
        json: Option<&Value>,
        timeout: Option<Timeout>,
    ) -> Result<FullResponse, HttpError> {
        let mut resp = self
            .transport
            .send(self.build(method, url, headers, json, timeout))
            .await?;
        let content = resp.aread().await?;
        Ok(FullResponse {
            status_code: resp.status_code,
            headers: resp.headers,
            url: resp.url,
            content,
        })
    }

    /// `await client.post(url, headers=..., json=..., timeout=...)`
    pub async fn post(
        &self,
        url: &str,
        headers: &[(String, String)],
        json: &Value,
        timeout: Option<Timeout>,
    ) -> Result<FullResponse, HttpError> {
        self.request("POST", url, headers, Some(json), timeout).await
    }

    /// `await client.get(url, headers=...)`
    pub async fn get(&self, url: &str, headers: &[(String, String)]) -> Result<FullResponse, HttpError> {
        self.request("GET", url, headers, None, None).await
    }
}

// ------------------------------------------------------------------------------------------ text and line decoding

/// httpx's incremental UTF-8 decoding (`errors="replace"`): a sequence cut between chunks waits for the rest; each
/// maximal invalid part becomes one U+FFFD, as Python's decoder does.
#[derive(Clone, Debug, Default)]
pub struct Utf8Decoder {
    pending: Vec<u8>,
}

impl Utf8Decoder {
    pub fn decode(&mut self, bytes: &[u8]) -> String {
        self.pending.extend_from_slice(bytes);
        let mut out = String::new();
        let mut buf: &[u8] = &self.pending;
        loop {
            match std::str::from_utf8(buf) {
                Ok(s) => {
                    out.push_str(s);
                    buf = &[];
                    break;
                }
                Err(e) => {
                    let good = e.valid_up_to();
                    out.push_str(std::str::from_utf8(&buf[..good]).unwrap_or(""));
                    match e.error_len() {
                        Some(n) => {
                            out.push('\u{fffd}');
                            buf = &buf[good + n..];
                        }
                        None => {
                            buf = &buf[good..];
                            break;
                        }
                    }
                }
            }
        }
        self.pending = buf.to_vec();
        out
    }

    /// The end of the stream: an incomplete sequence left over is one U+FFFD.
    pub fn flush(&mut self) -> String {
        if self.pending.is_empty() {
            return String::new();
        }
        let out = String::from_utf8_lossy(&self.pending).into_owned();
        self.pending.clear();
        out
    }
}

/// The line ends of Python's `str.splitlines`.
pub fn is_newline(c: char) -> bool {
    matches!(
        c,
        '\n' | '\r' | '\u{0b}' | '\u{0c}' | '\u{1c}' | '\u{1d}' | '\u{1e}' | '\u{85}' | '\u{2028}' | '\u{2029}'
    )
}

/// `str.splitlines()`
pub fn splitlines(text: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut chars = text.chars().peekable();
    let mut any = false;
    while let Some(c) = chars.next() {
        any = true;
        if is_newline(c) {
            if c == '\r' && chars.peek() == Some(&'\n') {
                chars.next();
            }
            out.push(std::mem::take(&mut cur));
        } else {
            cur.push(c);
        }
    }
    if any && !cur.is_empty() {
        out.push(cur);
    }
    out
}

/// httpx's `LineDecoder`: lines out of text that arrives in pieces, with `str.splitlines` line ends; a CR at the end
/// of a piece is held until the next one shows whether an LF follows.
#[derive(Clone, Debug, Default)]
pub struct LineDecoder {
    buffer: Vec<String>,
    trailing_cr: bool,
}

impl LineDecoder {
    pub fn decode(&mut self, text: &str) -> Vec<String> {
        let mut text = text.to_string();
        if self.trailing_cr {
            text.insert(0, '\r');
            self.trailing_cr = false;
        }
        if text.ends_with('\r') {
            self.trailing_cr = true;
            text.pop();
        }
        if text.is_empty() {
            return Vec::new();
        }
        let trailing_newline = text.chars().last().is_some_and(is_newline);
        let mut lines = splitlines(&text);
        if lines.len() == 1 && !trailing_newline {
            self.buffer.push(lines.remove(0));
            return Vec::new();
        }
        if !self.buffer.is_empty() {
            let mut first = self.buffer.concat();
            self.buffer.clear();
            if !lines.is_empty() {
                first.push_str(&lines[0]);
                lines[0] = first;
            } else {
                lines.push(first);
            }
        }
        if !trailing_newline {
            if let Some(last) = lines.pop() {
                self.buffer = vec![last];
            }
        }
        lines
    }

    pub fn flush(&mut self) -> Vec<String> {
        if self.buffer.is_empty() && !self.trailing_cr {
            return Vec::new();
        }
        let line = self.buffer.concat();
        self.buffer.clear();
        self.trailing_cr = false;
        vec![line]
    }
}

// ------------------------------------------------------------------------------------------------------ helpers

/// Error message only, with credentials scrubbed. Drops account ids and other echoed fields; keeps the error code
/// when the body has one. (`_safe_error_text`)
pub fn safe_error_text(body: &[u8], limit: usize) -> String {
    let mut text = String::from_utf8_lossy(body).into_owned();
    if let Ok(data) = loads(&text) {
        text = error_text_of(&data);
    }
    // Scrub before cutting, so a key is never left half-visible at the limit.
    starling_pycompat::text::prefix(&crate::redact::redact_provider_text(&text, &[]), limit).to_string()
}

/// `_safe_error_text` of a body already parsed (`_event_reason` passes `json.dumps({"error": err})`, which reads back
/// as the same value).
pub fn safe_error_text_of(data: &Py, limit: usize) -> String {
    starling_pycompat::text::prefix(&crate::redact::redact_provider_text(&error_text_of(data), &[]), limit).to_string()
}

/// The text `_safe_error_text` makes of a parsed body.
pub(crate) fn error_text_of(data: &Py) -> String {
    let mut err = match data {
        Py::Dict(d) => d.get("error").cloned().unwrap_or_else(|| data.clone()),
        _ => data.clone(),
    };
    if let Py::List(items) = &err
        && let Some(Py::Dict(first)) = items.first()
    {
        err = first.get("error").cloned().unwrap_or_else(|| Py::Dict(first.clone()));
    }
    match &err {
        Py::Dict(e) => {
            let pick = [e.get("message"), e.get("type"), e.get("status")]
                .into_iter()
                .flatten()
                .find(|v| v.truthy())
                .cloned()
                .unwrap_or_else(|| err.clone());
            let mut text = pyjson::py_str(&pick);
            let code = match e.get("code") {
                Some(c) if c.truthy() => Some(c),
                _ => e.get("status"),
            };
            if let Some(code @ (Py::Str(_) | Py::Int(_) | Py::BigInt(_) | Py::Bool(_))) = code {
                let c = pyjson::py_str(code);
                if !text.contains(&c) {
                    // After the message, not before: "invalid_api_key: Incorrect..." reads to redact() as
                    // "api_key: <value>" and loses a word.
                    text = format!("{text} ({c})");
                }
            }
            text
        }
        other => pyjson::py_str(other),
    }
}

/// `_sse_data`: each `data:` value, and None at each event boundary (a blank line, and the end of the stream).
async fn sse_data(co: &Co<Result<Option<String>, HttpError>>, resp: Response) {
    let lines = resp.aiter_lines();
    futures_util::pin_mut!(lines);
    while let Some(line) = lines.next().await {
        let line = match line {
            Ok(l) => l,
            Err(e) => {
                co.yield_(Err(e)).await;
                return;
            }
        };
        if line.is_empty() {
            co.yield_(Ok(None)).await;
        } else if let Some(rest) = line.strip_prefix("data:") {
            let data = starling_pycompat::text::strip(rest);
            if data == "[DONE]" {
                break;
            }
            if !data.is_empty() {
                co.yield_(Ok(Some(data.to_string()))).await;
            }
        }
    }
    co.yield_(Ok(None)).await;
}

/// POST `payload` and yield each SSE `data:` JSON object as it arrives.
pub fn sse_json<'a>(
    url: &'a str,
    headers: Vec<(String, String)>,
    payload: Value,
    timing: Option<&'a TimingCell>,
    base_url: &'a str,
) -> Generator<'a, Result<PyDict, StreamError>> {
    generator(move |co: Co<Result<PyDict, StreamError>>| async move {
        let key = if base_url.is_empty() {
            origin(url)
        } else {
            base_url.to_string()
        };
        let c = client(&key);
        let mut resp = match c.stream("POST", url, &headers, Some(&payload)).await {
            Ok(r) => r,
            Err(e) => return co.yield_(Err(e.into())).await,
        };
        if let Some(t) = timing {
            t.mark_headers();
        }
        if resp.status_code >= 400 {
            let body = match resp.aread().await {
                Ok(b) => b,
                Err(e) => return co.yield_(Err(e.into())).await,
            };
            let host = host_of(url).unwrap_or_default();
            let msg = format!("HTTP {} from {host}: {}", resp.status_code, safe_error_text(&body, 400));
            return co.yield_(Err(ProviderError::new(msg).into())).await;
        }
        let data_stream = generator(move |inner: Co<Result<Option<String>, HttpError>>| async move {
            sse_data(&inner, resp).await;
        });
        futures_util::pin_mut!(data_stream);
        let mut pending: Vec<String> = Vec::new();
        while let Some(item) = data_stream.next().await {
            let data = match item {
                Ok(d) => d,
                Err(e) => return co.yield_(Err(e.into())).await,
            };
            let raw = match &data {
                None => {
                    if pending.is_empty() {
                        continue;
                    }
                    let raw = pending.join("\n");
                    pending.clear();
                    raw
                }
                Some(d) if !pending.is_empty() => {
                    pending.push(d.clone());
                    continue;
                }
                // Some compatible servers omit separators between complete objects.
                Some(d) => d.clone(),
            };
            match loads(&raw) {
                Ok(Py::Dict(event)) => co.yield_(Ok(event)).await,
                Ok(_) => {}
                Err(e) if e.recursion => return co.yield_(Err(json_error(e))).await,
                Err(e) => {
                    // Only an incomplete first line can continue after a newline.
                    if let Some(d) = data
                        && e.pos == raw.chars().count()
                    {
                        pending.push(d);
                    }
                }
            }
        }
    })
}

/// POST `payload` and return the reply's JSON.
pub async fn post_json(
    url: &str,
    headers: &[(String, String)],
    payload: &Value,
    base_url: &str,
    timeout: Option<f64>,
) -> Result<Value, StreamError> {
    let key = if base_url.is_empty() {
        origin(url)
    } else {
        base_url.to_string()
    };
    let c = client(&key);
    let timeout = match timeout {
        Some(t) if t != 0.0 => Timeout::all(t),
        _ => DEFAULT_TIMEOUT,
    };
    let resp = c.post(url, headers, payload, Some(timeout)).await?;
    if resp.status_code >= 400 {
        let host = host_of(url).unwrap_or_default();
        return Err(ProviderError::new(format!(
            "HTTP {} from {host}: {}",
            resp.status_code,
            safe_error_text(&resp.content, 400)
        ))
        .into());
    }
    resp.json()
}

/// A header list from pairs (`{"x-api-key": key, ...}`).
pub fn headers<const N: usize>(pairs: [(&str, &str); N]) -> Vec<(String, String)> {
    pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lines_like_httpx() {
        let mut d = LineDecoder::default();
        let mut out = Vec::new();
        for piece in ["a\r", "\nb\r", "c\n\n", "d"] {
            out.extend(d.decode(piece));
        }
        out.extend(d.flush());
        assert_eq!(out, vec!["a", "b", "c", "", "d"]);
    }

    #[test]
    fn utf8_across_chunks() {
        let mut d = Utf8Decoder::default();
        let s = "é🚀".as_bytes();
        let mut out = String::new();
        for b in s {
            out.push_str(&d.decode(&[*b]));
        }
        out.push_str(&d.flush());
        assert_eq!(out, "é🚀");
        assert_eq!(d.decode(b"a\xffb"), "a\u{fffd}b");
        assert_eq!(d.decode(b"\xe2\x82"), "");
        assert_eq!(d.flush(), "\u{fffd}");
    }

    #[test]
    fn hosts_and_origins() {
        assert_eq!(origin("https://API.OpenAI.com:443/v1"), "https://api.openai.com");
        assert_eq!(host_of("http://[::1]:8080/v1").as_deref(), Some("::1"));
        assert_eq!(
            host_of("https://xn--bcher-kva.example/v1").as_deref(),
            Some("bücher.example")
        );
    }
}
