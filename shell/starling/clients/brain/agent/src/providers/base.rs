//! Port of src/starling/providers/base.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Provider contract shared by every model adapter.
//!
//! A provider streams plain text. The brain parses complete command lines out of that text while the model is still
//! writing, so adapters must yield text deltas as soon as they arrive and never buffer the whole reply.
//!
//! Adapter conventions (all providers, including the OpenAI ones):
//!
//! - Module exposes `create(model, config) -> Provider`. `config` is a [`crate::config::Config`]; use
//!   `config.api_key(vendor)` and `config.base_url(vendor)` instead of reading env vars directly. (Here
//!   [`api_key`] adds the key the embedding app hands over, see below.)
//! - Set `timing` (a [`StreamTiming`]) at the start of every `stream()` call so the brain can split transport time from
//!   inference time. Optional: the brain falls back to first-token time if it is missing.
//! - Use the shared HTTP client (`providers::http`) directly. No vendor SDKs.
//! - Never log or raise with the API key in the message.
//! - An adapter that can see the same text twice (a retried turn, a reconnect that resends, a tool call delivered
//!   again) yields [`Delta`]s: text with its position in the reply and the attempt it belongs to. The brain then runs
//!   each line once (`brain/stream_guard`). Plain text deltas are taken as they come.
//!
//! Rust shape: a provider is an object behind `Arc<dyn Provider>`; `stream()` borrows it and the turn's inputs and
//! returns a stream of `Result<StreamChunk, StreamError>` that does nothing until it is first polled (a Python async
//! generator) and stops the request when dropped (`aclose()`). Adapters keep `timing` behind a lock, as the brain reads
//! it while the reply streams.
//!
//! Murmur: keys live in the Keychain (Mac) and the Windows Credential Manager, not in the environment. [`set_key_lookup`]
//! hands the app's lookup to every adapter; the environment variables the Python reads come first, the app's lookup
//! is the fallback ([`api_key`]). Base URLs are set through `Config.base_urls` (or `STARLING_<VENDOR>_BASE_URL`), as in
//! the Python; Murmur Cloud is `openai-compatible` with its URL and a bearer token.

use std::fmt;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, RwLock};
use std::task::{Context, Poll};

use futures_util::Stream;

pub use crate::types::{Frame, Message, ToolSpec};

/// A text delta that says where it belongs: `offset` is its position in the reply's text for this `attempt`. A
/// provider that starts the reply over (a retried turn, a reconnect that resends) counts `attempt` up and starts
/// again at offset 0.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Delta {
    pub text: String,
    pub offset: usize,
    pub attempt: usize,
}

impl Delta {
    pub fn new(text: impl Into<String>, offset: usize, attempt: usize) -> Delta {
        Delta {
            text: text.into(),
            offset,
            attempt,
        }
    }
}

impl fmt::Display for Delta {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.text)
    }
}

/// One item of a provider's stream: plain text (Python's `str`) or a [`Delta`] (text with its place in the reply).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum StreamChunk {
    Text(String),
    Delta(Delta),
}

impl StreamChunk {
    /// `str(chunk)`
    pub fn text(&self) -> &str {
        match self {
            StreamChunk::Text(t) => t,
            StreamChunk::Delta(d) => &d.text,
        }
    }

    /// `chunk if isinstance(chunk, Delta) else None`
    pub fn as_delta(&self) -> Option<&Delta> {
        match self {
            StreamChunk::Delta(d) => Some(d),
            StreamChunk::Text(_) => None,
        }
    }

    pub fn into_text(self) -> String {
        match self {
            StreamChunk::Text(t) => t,
            StreamChunk::Delta(d) => d.text,
        }
    }
}

impl fmt::Display for StreamChunk {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.text())
    }
}

impl From<String> for StreamChunk {
    fn from(t: String) -> StreamChunk {
        StreamChunk::Text(t)
    }
}

impl From<&str> for StreamChunk {
    fn from(t: &str) -> StreamChunk {
        StreamChunk::Text(t.to_string())
    }
}

impl From<Delta> for StreamChunk {
    fn from(d: Delta) -> StreamChunk {
        StreamChunk::Delta(d)
    }
}

/// Raised for HTTP or protocol errors. The message is scrubbed of configured keys and token shapes
/// (`crate::redact`) as a backstop; adapters should still never put a key in it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProviderError {
    message: String,
}

impl ProviderError {
    pub fn new(message: impl AsRef<str>) -> ProviderError {
        ProviderError {
            message: crate::redact::redact(message.as_ref(), &[]),
        }
    }

    /// `str(exc)`
    pub fn message(&self) -> &str {
        &self.message
    }
}

impl fmt::Display for ProviderError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for ProviderError {}

/// What a provider's stream (or an HTTP helper) can fail with. Python lets any exception out of an adapter; the brain
/// shows it with its class name and `str()` (`redact.error_text`), so each variant keeps both.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum StreamError {
    /// `ProviderError`: an HTTP status, a protocol error, a missing key. Shown as is.
    Provider(ProviderError),
    /// What httpx raises for the transport (`ConnectError`, `ReadTimeout`, `RemoteProtocolError`, ...).
    Http(crate::providers::http::HttpError),
    /// Any other Python exception an adapter lets out (`KeyError: 'delta'` for a malformed event, a
    /// `JSONDecodeError` from `response.json()`), as its class name and message.
    Python { type_name: String, message: String },
}

impl StreamError {
    /// `type(exc).__name__`
    pub fn type_name(&self) -> &str {
        match self {
            StreamError::Provider(_) => "ProviderError",
            StreamError::Http(e) => e.kind.name(),
            StreamError::Python { type_name, .. } => type_name,
        }
    }

    /// `str(exc)`
    pub fn message(&self) -> String {
        match self {
            StreamError::Provider(e) => e.message().to_string(),
            StreamError::Http(e) => e.message.clone(),
            StreamError::Python { message, .. } => message.clone(),
        }
    }

    /// The host of the request an httpx error carries (`exc.request.url.host`), for `redact.error_text`.
    pub fn host(&self) -> Option<&str> {
        match self {
            StreamError::Http(e) => e.host.as_deref(),
            _ => None,
        }
    }

    pub fn is_provider_error(&self) -> bool {
        matches!(self, StreamError::Provider(_))
    }

    pub fn provider(message: impl AsRef<str>) -> StreamError {
        StreamError::Provider(ProviderError::new(message))
    }
}

impl fmt::Display for StreamError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message())
    }
}

impl std::error::Error for StreamError {}

impl From<ProviderError> for StreamError {
    fn from(e: ProviderError) -> StreamError {
        StreamError::Provider(e)
    }
}

impl From<crate::providers::http::HttpError> for StreamError {
    fn from(e: crate::providers::http::HttpError) -> StreamError {
        StreamError::Http(e)
    }
}

impl From<crate::providers::pyjson::PyErr> for StreamError {
    fn from(e: crate::providers::pyjson::PyErr) -> StreamError {
        StreamError::Python {
            type_name: e.type_name,
            message: e.message,
        }
    }
}

/// Wall-clock marks (`time.monotonic` seconds, [`crate::clock::monotonic`]) for one streamed request.
#[derive(Clone, Debug, PartialEq)]
pub struct StreamTiming {
    pub request_start: f64,
    /// Response headers received (transport done).
    pub headers_at: Option<f64>,
    /// First non-empty text delta.
    pub first_token_at: Option<f64>,
    pub done_at: Option<f64>,
    /// What the server reported. Python keeps whatever the reply held; here an int is kept and anything else is None.
    pub input_tokens: Option<i64>,
    pub output_tokens: Option<i64>,
}

impl Default for StreamTiming {
    fn default() -> StreamTiming {
        StreamTiming::new()
    }
}

impl StreamTiming {
    pub fn new() -> StreamTiming {
        StreamTiming {
            request_start: crate::clock::monotonic(),
            headers_at: None,
            first_token_at: None,
            done_at: None,
            input_tokens: None,
            output_tokens: None,
        }
    }

    pub fn mark_headers(&mut self) {
        if self.headers_at.is_none() {
            self.headers_at = Some(crate::clock::monotonic());
        }
    }

    pub fn mark_token(&mut self) {
        if self.first_token_at.is_none() {
            self.first_token_at = Some(crate::clock::monotonic());
        }
    }

    pub fn mark_done(&mut self) {
        self.done_at = Some(crate::clock::monotonic());
    }
}

/// A provider's `timing` attribute: replaced at the start of each `stream()` call and read by the brain while the
/// reply streams.
#[derive(Debug, Default)]
pub struct TimingCell(Mutex<StreamTiming>);

impl TimingCell {
    pub fn new() -> TimingCell {
        TimingCell(Mutex::new(StreamTiming::new()))
    }

    pub fn lock(&self) -> MutexGuard<'_, StreamTiming> {
        self.0.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// `self.timing = StreamTiming()`
    pub fn reset(&self) {
        *self.lock() = StreamTiming::new();
    }

    /// A copy of the marks as they are now.
    pub fn get(&self) -> StreamTiming {
        self.lock().clone()
    }

    pub fn mark_headers(&self) {
        self.lock().mark_headers();
    }

    pub fn mark_token(&self) {
        self.lock().mark_token();
    }

    pub fn mark_done(&self) {
        self.lock().mark_done();
    }
}

/// A provider's reply: text deltas as they arrive, or the error that ended it.
pub type TextStream<'a> = Pin<Box<dyn Stream<Item = Result<StreamChunk, StreamError>> + Send + 'a>>;

/// The provider contract (`typing.Protocol` in the Python).
pub trait Provider: Send + Sync {
    /// "openai:gpt-6.1-terra"
    fn name(&self) -> String;
    fn supports_images(&self) -> bool;
    fn supports_audio_in(&self) -> bool;

    /// `getattr(provider, "coordinate_space", None)`: how this model writes X Y when the adapter says ("norm1000" for
    /// Gemini); None leaves it to the brain (pixels).
    fn coordinate_space(&self) -> Option<String> {
        None
    }

    /// `getattr(provider, "timing", None)`: a copy of the current turn's marks.
    fn timing(&self) -> Option<StreamTiming> {
        None
    }

    /// `await provider.warm()`: get ready before the first request (the ChatGPT plan provider starts its shared Codex
    /// app-server; nothing about the screen is sent). Providers without one have nothing to do.
    fn warm(&self) -> Pin<Box<dyn Future<Output = Result<(), ProviderError>> + Send + '_>> {
        Box::pin(async { Ok(()) })
    }

    /// Yield text deltas. Defaults in the Python: `images=()`, `tools=()`, `max_tokens=800`.
    fn stream<'a>(
        &'a self,
        messages: &'a [Message],
        images: &'a [Frame],
        tools: &'a [ToolSpec],
        max_tokens: i64,
    ) -> TextStream<'a>;
}

// ------------------------------------------------------------------------------------------------- keys from the app

/// The embedding app's key lookup: vendor name ("anthropic", "openai-compatible", ...) to its key.
pub type KeyLookup = dyn Fn(&str) -> Option<String> + Send + Sync;

fn key_lookup_slot() -> &'static RwLock<Option<Arc<KeyLookup>>> {
    static SLOT: RwLock<Option<Arc<KeyLookup>>> = RwLock::new(None);
    &SLOT
}

/// Set (or with None, clear) the app's key lookup. Murmur reads its keys from the Keychain / Credential Manager here.
pub fn set_key_lookup(lookup: Option<Arc<KeyLookup>>) {
    *key_lookup_slot().write().unwrap_or_else(|e| e.into_inner()) = lookup;
}

/// The key the app hands over for `vendor` (None without a lookup, or for an empty key).
pub fn app_key(vendor: &str) -> Option<String> {
    let lookup = key_lookup_slot().read().unwrap_or_else(|e| e.into_inner()).clone()?;
    lookup(vendor).filter(|k| !k.is_empty())
}

/// `config.api_key(vendor)`: the environment variables the config names for the vendor (read now), else the app's
/// key for it.
pub fn api_key(config: &crate::config::Config, vendor: &str) -> Option<String> {
    config.api_key(vendor).or_else(|| app_key(vendor))
}

// ------------------------------------------------------------------------------------- async generators without macros

/// Yields values out of a [`generator`] body (`yield` in a Python async generator).
pub struct Co<T> {
    slot: Arc<Mutex<Option<T>>>,
}

impl<T> Co<T> {
    /// `yield value`: hands it to the consumer and waits until it asks for the next one.
    pub fn yield_(&self, value: T) -> impl Future<Output = ()> + '_ {
        *self.slot.lock().unwrap_or_else(|e| e.into_inner()) = Some(value);
        YieldNow { first: true }
    }
}

struct YieldNow {
    first: bool,
}

impl Future for YieldNow {
    type Output = ();

    fn poll(mut self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<()> {
        if self.first {
            // The generator's stream returns the value now and polls again when the consumer wants more.
            self.first = false;
            Poll::Pending
        } else {
            Poll::Ready(())
        }
    }
}

/// A stream driven by an async body that yields through [`Co`]: lazy (nothing runs until the first poll), one value
/// at a time (the body waits at each yield), and dropping it drops the body, which stops whatever it was awaiting.
pub struct Generator<'a, T> {
    slot: Arc<Mutex<Option<T>>>,
    body: Option<Pin<Box<dyn Future<Output = ()> + Send + 'a>>>,
}

/// Build a [`Generator`] from `body(co)`.
pub fn generator<'a, T, F, Fut>(body: F) -> Generator<'a, T>
where
    T: Send + 'a,
    F: FnOnce(Co<T>) -> Fut,
    Fut: Future<Output = ()> + Send + 'a,
{
    let slot = Arc::new(Mutex::new(None));
    let co = Co { slot: slot.clone() };
    Generator {
        slot,
        body: Some(Box::pin(body(co))),
    }
}

impl<T> Stream for Generator<'_, T> {
    type Item = T;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<T>> {
        let Some(body) = self.body.as_mut() else {
            return Poll::Ready(None);
        };
        let done = body.as_mut().poll(cx).is_ready();
        let value = self.slot.lock().unwrap_or_else(|e| e.into_inner()).take();
        if done {
            self.body = None;
        }
        match value {
            Some(v) => Poll::Ready(Some(v)),
            None if done => Poll::Ready(None),
            None => Poll::Pending,
        }
    }
}

/// A [`TextStream`] from a generator body: the body yields `Ok(chunk)` and ends with `Err` on failure.
pub fn text_stream<'a, F, Fut>(body: F) -> TextStream<'a>
where
    F: FnOnce(Co<Result<StreamChunk, StreamError>>) -> Fut,
    Fut: Future<Output = Result<(), StreamError>> + Send + 'a,
{
    Box::pin(generator(move |co: Co<Result<StreamChunk, StreamError>>| {
        let slot = co.slot.clone();
        let fut = body(co);
        async move {
            if let Err(e) = fut.await {
                *slot.lock().unwrap_or_else(|p| p.into_inner()) = Some(Err(e));
            }
        }
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use futures_util::StreamExt;

    #[tokio::test]
    async fn generator_is_lazy_and_yields_in_order() {
        let started = Arc::new(Mutex::new(false));
        let s2 = started.clone();
        let mut g = generator(move |co: Co<i32>| async move {
            *s2.lock().unwrap() = true;
            for i in 0..3 {
                co.yield_(i).await;
            }
        });
        assert!(!*started.lock().unwrap());
        let mut got = Vec::new();
        while let Some(v) = g.next().await {
            got.push(v);
        }
        assert_eq!(got, vec![0, 1, 2]);
        assert!(g.next().await.is_none());
    }

    #[tokio::test]
    async fn text_stream_ends_with_its_error() {
        let mut s = text_stream(|co| async move {
            co.yield_(Ok("a".into())).await;
            Err(StreamError::provider("boom"))
        });
        assert_eq!(s.next().await.unwrap().unwrap().text(), "a");
        assert_eq!(s.next().await.unwrap().unwrap_err().to_string(), "boom");
        assert!(s.next().await.is_none());
    }
}
