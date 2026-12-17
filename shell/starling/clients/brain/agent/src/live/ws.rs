//! The WebSocket client the Python gets from the `websockets` package (Starling @ e369e3e, MIT, Copyright (c) 2026
//! Starling contributors): `websockets.asyncio.client.connect`, as live/openai.py, providers/gemini_live.py and
//! point/dexter.py open their sockets. Murmur's addition: tokio-tungstenite with rustls (ring, the platform's
//! certificate verifier, as reqwest is configured), so the Windows brain has the realtime backends, Gemini Live and
//! the Dexter pointer lane without the embedding app supplying a socket.
//!
//! - [`connect`] opens a socket (`ws://` plain, `wss://` with TLS), with extra headers, a message size limit and an
//!   open timeout; [`Ws`] sends and receives concurrently (a reader and a writer half).
//! - [`connector`] is the [`crate::live::openai::WsConnector`] for `set_ws_connector` (OpenAI Realtime, Qwen) and
//!   Gemini Live; [`DexterWs`] is the [`crate::point::DexterConnect`] for the pointer lane.
//! - Errors carry the Python exception class `websockets` raises: `ConnectionClosedOK` / `ConnectionClosedError` with
//!   the close code and reason, `InvalidStatus`, `InvalidURI`, `TimeoutError`, `ConnectionRefusedError` and the other
//!   `OSError`s.
//! - The proxy is `websockets`' (`proxy=True`: the system proxy, SOCKS or HTTP CONNECT; see [`super::proxy`]); a
//!   loopback host and the Dexter lane connect directly, as the Python's `proxy=None`.

use std::sync::{Arc, OnceLock};
use std::time::Duration;

use futures_util::stream::{SplitSink, SplitStream};
use futures_util::{SinkExt, StreamExt};
use tokio::sync::Mutex;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::http::{HeaderName, HeaderValue};
use tokio_tungstenite::tungstenite::protocol::WebSocketConfig;
use tokio_tungstenite::tungstenite::{Error as TError, Message};
use tokio_tungstenite::{Connector, MaybeTlsStream, WebSocketStream};

use super::base::{BoxFut, PyErr};
use super::openai::{WsConnection, WsConnector, WsError, WsRequest};
use super::proxy::Io;

type Stream = WebSocketStream<MaybeTlsStream<Box<dyn Io>>>;

/// `websockets.connect`'s `proxy=`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub enum WsProxy {
    /// `proxy=None`
    #[default]
    Direct,
    /// `proxy=True`: the system's ([`super::proxy::system_proxy`]).
    System,
    /// `proxy="socks5h://..."` and the like.
    Url(String),
}

/// What [`connect`] is called with (`websockets.connect`'s keyword arguments the brain uses).
#[derive(Debug, Clone, Default, PartialEq)]
pub struct WsOptions {
    pub headers: Vec<(String, String)>,
    /// `max_size`: the largest message accepted (None: tungstenite's default, 64 MiB).
    pub max_size: Option<usize>,
    /// `open_timeout` in seconds (None: websockets' default, 10 s).
    pub open_timeout: Option<f64>,
    pub proxy: WsProxy,
}

/// A received message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Incoming {
    Text(String),
    Binary(Vec<u8>),
}

/// An exception from the socket, as `websockets` raises it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WsFailure {
    /// The Python class name.
    pub kind: String,
    pub message: String,
    /// An OSError (or one of its subclasses).
    pub os: bool,
    /// For a closed connection: the close code (1006 when no close frame went either way) and reason.
    pub close: Option<(u16, String)>,
}

impl WsFailure {
    pub(crate) fn new(kind: &str, message: impl Into<String>, os: bool) -> WsFailure {
        WsFailure {
            kind: kind.into(),
            message: message.into(),
            os,
            close: None,
        }
    }

    fn closed(code: u16, reason: &str) -> WsFailure {
        let kind = if code == 1000 || code == 1001 {
            "ConnectionClosedOK"
        } else {
            "ConnectionClosedError"
        };
        let message = if code == 1006 {
            "no close frame received or sent".to_string()
        } else {
            let frame = close_text(code, reason);
            format!("received {frame}; then sent {frame}")
        };
        WsFailure {
            close: Some((code, reason.to_string())),
            ..WsFailure::new(kind, message, false)
        }
    }

    pub fn to_py(&self) -> PyErr {
        PyErr::new(&self.kind, self.message.clone())
    }
}

/// `str(websockets.frames.Close(code, reason))`
fn close_text(code: u16, reason: &str) -> String {
    let explanation = match code {
        1000 => "OK",
        1001 => "going away",
        1002 => "protocol error",
        1003 => "unsupported data",
        1005 => "no status received [internal]",
        1006 => "connection closed abnormally [internal]",
        1007 => "invalid frame payload data",
        1008 => "policy violation",
        1009 => "message too big",
        1010 => "extension is required",
        1011 => "unexpected error",
        1012 => "service restart",
        1013 => "try again later",
        1014 => "bad gateway",
        1015 => "TLS handshake failure [internal]",
        3000..=3999 => "registered",
        4000..=4999 => "private use",
        _ => "unknown",
    };
    if reason.is_empty() {
        format!("{code} ({explanation})")
    } else {
        format!("{code} ({explanation}) {reason}")
    }
}

pub(crate) fn io_failure(e: &std::io::Error) -> WsFailure {
    use std::io::ErrorKind::*;
    let kind = match e.kind() {
        ConnectionRefused => "ConnectionRefusedError",
        ConnectionReset => "ConnectionResetError",
        ConnectionAborted => "ConnectionAbortedError",
        TimedOut => "TimeoutError",
        _ => "OSError",
    };
    WsFailure::new(kind, e.to_string(), true)
}

fn open_failure(e: TError) -> WsFailure {
    match e {
        TError::Io(e) => io_failure(&e),
        TError::Tls(e) => WsFailure::new("SSLError", e.to_string(), true),
        TError::Url(e) => WsFailure::new("InvalidURI", e.to_string(), false),
        TError::Http(resp) => WsFailure::new(
            "InvalidStatus",
            format!("server rejected WebSocket connection: HTTP {}", resp.status().as_u16()),
            false,
        ),
        TError::HttpFormat(e) => WsFailure::new("InvalidURI", e.to_string(), false),
        other => WsFailure::new("InvalidHandshake", other.to_string(), false),
    }
}

/// rustls with ring and the platform's certificate verifier, built once.
fn tls() -> Result<Arc<rustls::ClientConfig>, WsFailure> {
    static CONFIG: OnceLock<Result<Arc<rustls::ClientConfig>, String>> = OnceLock::new();
    CONFIG
        .get_or_init(|| {
            use rustls_platform_verifier::BuilderVerifierExt;
            // The process's provider when the app installed one (murmur-shell installs ring's), else ring's, as
            // murmur-shell builds it.
            #[allow(deprecated)]
            let provider = rustls::crypto::CryptoProvider::get_default()
                .cloned()
                .unwrap_or_else(|| Arc::new(rustls::crypto::ring::default_provider()));
            rustls::ClientConfig::builder_with_provider(provider)
                .with_safe_default_protocol_versions()
                .map_err(|e| e.to_string())?
                .with_platform_verifier()
                .map_err(|e| e.to_string())
                .map(|b| Arc::new(b.with_no_client_auth()))
        })
        .clone()
        .map_err(|e| WsFailure::new("SSLError", e, true))
}

/// One open socket: send and receive may run at the same time.
pub struct Ws {
    writer: Mutex<SplitSink<Stream, Message>>,
    reader: Mutex<SplitStream<Stream>>,
    /// The close frame already seen (code, reason), so later calls raise the same ConnectionClosed.
    closed: std::sync::Mutex<Option<(u16, String)>>,
}

/// `await websockets.connect(url, additional_headers=..., max_size=..., open_timeout=...)`
pub async fn connect(url: &str, opts: &WsOptions) -> Result<Ws, WsFailure> {
    // websockets.uri.parse_uri
    if !(url.starts_with("ws://") || url.starts_with("wss://")) {
        return Err(WsFailure::new(
            "InvalidURI",
            format!("{url} isn't a valid URI: scheme isn't ws or wss"),
            false,
        ));
    }
    let mut request = url
        .into_client_request()
        .map_err(|e| WsFailure::new("InvalidURI", format!("{url} isn't a valid URI: {e}"), false))?;
    for (k, v) in &opts.headers {
        let name =
            HeaderName::from_bytes(k.as_bytes()).map_err(|e| WsFailure::new("ValueError", e.to_string(), false))?;
        let value = HeaderValue::from_str(v).map_err(|e| WsFailure::new("ValueError", e.to_string(), false))?;
        request.headers_mut().insert(name, value);
    }
    let mut config = WebSocketConfig::default();
    if let Some(m) = opts.max_size {
        config = config.max_message_size(Some(m)).max_frame_size(Some(m));
    }
    let secure = url.starts_with("wss://");
    let uri = request.uri().clone();
    let host = uri
        .host()
        .unwrap_or("")
        .trim_start_matches('[')
        .trim_end_matches(']')
        .to_string();
    let port = uri.port_u16().unwrap_or(if secure { 443 } else { 80 });
    let proxy = match &opts.proxy {
        WsProxy::Direct => None,
        WsProxy::System => super::proxy::system_proxy(&host, port, secure)?,
        WsProxy::Url(u) => Some(super::proxy::parse_proxy(u)?),
    };
    let connector = if secure {
        Some(Connector::Rustls(tls()?))
    } else {
        Some(Connector::Plain)
    };
    let open = async {
        let io = super::proxy::open(&host, port, proxy.as_ref(), tls).await?;
        tokio_tungstenite::client_async_tls_with_config(request, io, Some(config), connector)
            .await
            .map_err(open_failure)
    };
    let timeout = Duration::from_secs_f64(opts.open_timeout.unwrap_or(10.0).max(0.0));
    let (stream, _) = match tokio::time::timeout(timeout, open).await {
        Err(_) => {
            return Err(WsFailure::new(
                "TimeoutError",
                "timed out during opening handshake",
                true,
            ));
        }
        Ok(r) => r?,
    };
    let (writer, reader) = stream.split();
    Ok(Ws {
        writer: Mutex::new(writer),
        reader: Mutex::new(reader),
        closed: std::sync::Mutex::new(None),
    })
}

impl Ws {
    fn seen_close(&self) -> Option<(u16, String)> {
        self.closed.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    fn mark_closed(&self, code: u16, reason: &str) -> WsFailure {
        let mut c = self.closed.lock().unwrap_or_else(|e| e.into_inner());
        let (code, reason) = c.get_or_insert_with(|| (code, reason.to_string())).clone();
        WsFailure::closed(code, &reason)
    }

    fn failure(&self, e: TError) -> WsFailure {
        match e {
            TError::ConnectionClosed | TError::AlreadyClosed => match self.seen_close() {
                Some((code, reason)) => WsFailure::closed(code, &reason),
                None => self.mark_closed(1006, ""),
            },
            TError::Io(_) | TError::Protocol(_) => self.mark_closed(1006, ""),
            TError::Capacity(e) => {
                // websockets closes with 1009 (message too big).
                self.mark_closed(1009, &e.to_string())
            }
            other => WsFailure::new("WebSocketException", other.to_string(), false),
        }
    }

    pub async fn send(&self, msg: Incoming) -> Result<(), WsFailure> {
        if let Some((code, reason)) = self.seen_close() {
            return Err(WsFailure::closed(code, &reason));
        }
        let m = match msg {
            Incoming::Text(t) => Message::text(t),
            Incoming::Binary(b) => Message::binary(b),
        };
        self.writer.lock().await.send(m).await.map_err(|e| self.failure(e))
    }

    /// The next text or binary message (pings and pongs are answered and skipped).
    pub async fn recv(&self) -> Result<Incoming, WsFailure> {
        if let Some((code, reason)) = self.seen_close() {
            return Err(WsFailure::closed(code, &reason));
        }
        let mut reader = self.reader.lock().await;
        loop {
            match reader.next().await {
                None => return Err(self.failure(TError::ConnectionClosed)),
                Some(Err(e)) => return Err(self.failure(e)),
                Some(Ok(Message::Text(t))) => return Ok(Incoming::Text(t.as_str().to_string())),
                Some(Ok(Message::Binary(b))) => return Ok(Incoming::Binary(b.to_vec())),
                Some(Ok(Message::Close(frame))) => {
                    let (code, reason) =
                        frame.map_or((1005, String::new()), |f| (u16::from(f.code), f.reason.to_string()));
                    // tungstenite queued the answering close frame; send it now, as websockets does.
                    drop(reader);
                    let _ = self.writer.lock().await.flush().await;
                    return Err(self.mark_closed(code, &reason));
                }
                Some(Ok(_)) => continue,
            }
        }
    }

    /// `await ws.close()`: a normal close (1000), then the socket is dropped.
    pub async fn close(&self) {
        let mut w = self.writer.lock().await;
        let _ = w.send(Message::Close(None)).await;
        let _ = w.close().await;
        self.closed
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get_or_insert((1000, String::new()));
    }
}

// --------------------------------------------------------------------------------- the realtime backends' socket

impl WsConnection for Ws {
    fn send(&self, text: String) -> BoxFut<'_, Result<(), PyErr>> {
        Box::pin(async move { Ws::send(self, Incoming::Text(text)).await.map_err(|e| e.to_py()) })
    }

    fn recv(&self) -> BoxFut<'_, Result<String, WsError>> {
        Box::pin(async move {
            match Ws::recv(self).await {
                Ok(Incoming::Text(t)) => Ok(t),
                // websockets hands binary frames over as bytes, which the backends decode as UTF-8.
                Ok(Incoming::Binary(b)) => utf8_decode(&b).map_err(WsError::Other),
                Err(e) => match e.close {
                    Some((code, reason)) => Err(WsError::Closed(code, reason)),
                    None => Err(WsError::Other(e.to_py())),
                },
            }
        })
    }

    fn close(&self) -> BoxFut<'_, Result<(), PyErr>> {
        Box::pin(async move {
            Ws::close(self).await;
            Ok(())
        })
    }
}

/// `bytes.decode("utf-8")`, with Python's UnicodeDecodeError text.
pub fn utf8_decode(bytes: &[u8]) -> Result<String, PyErr> {
    match std::str::from_utf8(bytes) {
        Ok(t) => Ok(t.to_string()),
        Err(e) => {
            let at = e.valid_up_to();
            let (n, reason) = match e.error_len() {
                None => (bytes.len() - at, "unexpected end of data"),
                Some(1) if matches!(bytes[at], 0x80..=0xc1 | 0xf5..=0xff) => (1, "invalid start byte"),
                Some(n) => (n, "invalid continuation byte"),
            };
            let message = if n > 1 {
                format!(
                    "'utf-8' codec can't decode bytes in position {at}-{}: {reason}",
                    at + n - 1
                )
            } else {
                format!(
                    "'utf-8' codec can't decode byte 0x{:02x} in position {at}: {reason}",
                    bytes[at]
                )
            };
            Err(PyErr::new("UnicodeDecodeError", message))
        }
    }
}

/// The default [`WsConnector`]: `websockets.connect(url, additional_headers=headers, max_size=max_size)`.
pub fn connector() -> WsConnector {
    Arc::new(|req: WsRequest| {
        Box::pin(async move {
            let opts = WsOptions {
                headers: req.headers,
                max_size: Some(req.max_size),
                open_timeout: None,
                // config.ws_proxy(url): None (direct) for a loopback host, the system proxy otherwise.
                proxy: if req.proxy == Some(true) {
                    WsProxy::System
                } else {
                    WsProxy::Direct
                },
            };
            let ws = connect(&req.url, &opts).await.map_err(|e| e.to_py())?;
            Ok(Arc::new(ws) as Arc<dyn WsConnection>)
        })
    })
}

/// Use [`connector`] for the realtime backends unless the app has set its own.
pub fn install_default() {
    if super::openai::ws_connector().is_none() {
        super::openai::set_ws_connector(Some(connector()));
    }
}

// ------------------------------------------------------------------------------------------- the Dexter pointer lane

/// point/dexter.py's `connect`: `Authorization: Bearer <key>` when a key is set, no compression, 1 MiB messages, no
/// proxy, a 10 s open timeout.
#[derive(Debug, Clone, Copy, Default)]
pub struct DexterWs;

struct DexterSocketWs(Ws);

fn socket_error(e: WsFailure) -> crate::point::dexter::SocketError {
    crate::point::dexter::SocketError::new(&e.kind, &e.message, e.os)
}

impl crate::point::DexterSocket for DexterSocketWs {
    fn send(&self, data: Vec<u8>) -> crate::point::BoxFut<'_, Result<(), crate::point::dexter::SocketError>> {
        Box::pin(async move { self.0.send(Incoming::Binary(data)).await.map_err(socket_error) })
    }

    fn recv(
        &self,
    ) -> crate::point::BoxFut<'_, Result<crate::point::wire::WsMessage, crate::point::dexter::SocketError>> {
        Box::pin(async move {
            match self.0.recv().await.map_err(socket_error)? {
                Incoming::Binary(b) => Ok(crate::point::wire::WsMessage::Binary(b)),
                Incoming::Text(t) => Ok(crate::point::wire::WsMessage::Text(t)),
            }
        })
    }

    fn close(&self) -> crate::point::BoxFut<'_, Result<(), crate::point::dexter::SocketError>> {
        Box::pin(async move {
            self.0.close().await;
            Ok(())
        })
    }
}

impl crate::point::DexterConnect for DexterWs {
    fn connect<'a>(
        &'a self,
        url: &'a str,
        key: Option<&'a str>,
    ) -> crate::point::BoxFut<'a, Result<Arc<dyn crate::point::DexterSocket>, crate::point::dexter::SocketError>> {
        Box::pin(async move {
            let headers = key
                .map(|k| vec![("Authorization".to_string(), format!("Bearer {k}"))])
                .unwrap_or_default();
            let opts = WsOptions {
                headers,
                max_size: Some(1 << 20),
                open_timeout: Some(crate::point::dexter::OPEN_TIMEOUT_S),
                proxy: WsProxy::Direct,
            };
            let ws = connect(url, &opts).await.map_err(socket_error)?;
            Ok(Arc::new(DexterSocketWs(ws)) as Arc<dyn crate::point::DexterSocket>)
        })
    }
}
