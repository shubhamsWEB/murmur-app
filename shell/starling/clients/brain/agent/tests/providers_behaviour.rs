//! Starling's (MIT) provider tests that are about behaviour rather than one request or reply, ported: a stream sends
//! nothing until it is read and stops when dropped (an async generator and its `aclose()`), Gemini keeps its thinking
//! setting when the fallback request is cancelled (test_providers.py), the pooled client is per base URL and runtime
//! and skips the proxy for this computer (test_http_client_loops.py), the fake's timing and delays, post_json and
//! list_models. Then Murmur's additions: the app's key lookup as the fallback after the environment, and a vendor name
//! of the app's own for the OpenAI-compatible adapter, with a bearer token (Murmur Cloud itself is built in:
//! tests/sarvam.rs).
//!
//! The tests share the process's environment and the HTTP transport, so they hold one lock (a std lock across the
//! awaits on purpose: each test runs on its own runtime, and the lock only keeps them apart).
#![allow(clippy::await_holding_lock)]

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use starling_brain::config::Config;
use starling_brain::providers::base::{Frame, Message, set_key_lookup};
use starling_brain::providers::fake::FakeProvider;
use starling_brain::providers::http::{
    self, HttpError, HttpErrorKind, Request, Response, Transport, client, post_json, set_transport,
};
use starling_brain::providers::{Built, Provider, build, get_provider, openrouter, register_vendor, unregister_vendor};
use futures_util::StreamExt;
use serde_json::{Value, json};

fn lock() -> MutexGuard<'static, ()> {
    static LOCK: Mutex<()> = Mutex::new(());
    LOCK.lock().unwrap_or_else(|e| e.into_inner())
}

type Reply = Box<dyn Fn(&Request, usize) -> Result<(u16, String, Vec<u8>), HttpError> + Send + Sync>;

/// A transport answering with `reply(request, n)`; every request kept.
struct Stub {
    reply: Reply,
    seen: Mutex<Vec<Request>>,
}

impl Stub {
    fn new(
        reply: impl Fn(&Request, usize) -> Result<(u16, String, Vec<u8>), HttpError> + Send + Sync + 'static,
    ) -> Arc<Stub> {
        let stub = Arc::new(Stub {
            reply: Box::new(reply),
            seen: Mutex::new(Vec::new()),
        });
        set_transport(Some(stub.clone()));
        stub
    }

    fn seen(&self) -> Vec<Request> {
        self.seen.lock().unwrap().clone()
    }
}

impl Transport for Stub {
    fn send(&self, request: Request) -> Pin<Box<dyn Future<Output = Result<Response, HttpError>> + Send>> {
        let n = {
            let mut seen = self.seen.lock().unwrap();
            seen.push(request.clone());
            seen.len()
        };
        let reply = (self.reply)(&request, n);
        Box::pin(async move {
            let (status, ctype, body) = reply?;
            Ok(Response {
                status_code: status,
                headers: vec![("content-type".into(), ctype)],
                url: request.url,
                body: Box::pin(futures_util::stream::iter([Ok(body)])),
            })
        })
    }
}

fn sse(events: &[Value]) -> (u16, String, Vec<u8>) {
    let mut body = String::new();
    for e in events {
        body.push_str(&format!("data: {e}\n\n"));
    }
    body.push_str("data: [DONE]\n\n");
    (200, "text/event-stream".into(), body.into_bytes())
}

fn set_env(name: &str, value: Option<&str>) {
    match value {
        Some(v) => unsafe { std::env::set_var(name, v) },
        None => unsafe { std::env::remove_var(name) },
    }
}

const FRAME: fn() -> Frame = || Frame::new(b"jpg".to_vec(), 4, 2, 0.0);

#[tokio::test]
async fn a_stream_sends_nothing_until_read_and_stops_when_dropped() {
    let _g = lock();
    set_env("OPENROUTER_API_KEY", Some("test-openrouter-key-0006"));
    let stub = Stub::new(|_, _| Ok(sse(&[json!({"choices": [{"delta": {"content": "wait 5\n"}}]})])));
    let p = get_provider("openrouter:a/b", Some(&Config::default())).unwrap();
    let msgs = [Message::user("go")];
    let s = p.stream(&msgs, &[], &[], 50);
    assert!(stub.seen().is_empty(), "a request before the stream was read");
    drop(s);
    assert!(stub.seen().is_empty());
    let mut s = p.stream(&msgs, &[], &[], 50);
    assert_eq!(s.next().await.unwrap().unwrap().text(), "wait 5\n");
    assert_eq!(stub.seen().len(), 1);
    set_env("OPENROUTER_API_KEY", None);
    set_transport(None);
}

/// A transport whose reply never comes (the request hangs until the stream is dropped).
struct Hang {
    first: Arc<Stub>,
}

impl Transport for Hang {
    fn send(&self, request: Request) -> Pin<Box<dyn Future<Output = Result<Response, HttpError>> + Send>> {
        let n = self.first.seen().len();
        if n == 1 {
            self.first.seen.lock().unwrap().push(request);
            return Box::pin(std::future::pending());
        }
        self.first.send(request)
    }
}

#[tokio::test]
async fn gemini_failed_fallback_keeps_thinking_for_the_next_turn() {
    // The fallback request (thinking dropped) is cancelled: the next turn still sends thinking.
    let _g = lock();
    set_env("GEMINI_API_KEY", Some("test-gemini-key-0003"));
    let stub = Arc::new(Stub {
        reply: Box::new(|_, n| {
            if n == 1 {
                Ok((
                    400,
                    "application/json".into(),
                    br#"{"error": {"message": "Invalid request"}}"#.to_vec(),
                ))
            } else {
                Ok(sse(&[
                    json!({"candidates": [{"content": {"parts": [{"text": "ready"}]}}]}),
                ]))
            }
        }),
        seen: Mutex::new(Vec::new()),
    });
    set_transport(Some(Arc::new(Hang { first: stub.clone() })));
    let Built::Gemini(p) = build("gemini:gemini-4-neon", Some(&Config::default())).unwrap() else {
        panic!()
    };
    let msgs = [Message::system("sys"), Message::user("do it")];
    let frames = [FRAME()];
    {
        let mut s = p.stream(&msgs, &frames, &[], 50);
        let next = tokio::time::timeout(Duration::from_millis(200), s.next()).await;
        assert!(next.is_err(), "the fallback request was meant to hang");
    }
    assert_eq!(stub.seen().len(), 2);
    assert_eq!(p.thinking(), Some(json!({"thinkingLevel": "low"})));
    let chunks: Vec<String> = p
        .stream(&msgs, &frames, &[], 50)
        .map(|c| c.unwrap().into_text())
        .collect()
        .await;
    assert_eq!(chunks, vec!["ready"]);
    let seen = stub.seen();
    assert_eq!(seen.len(), 3);
    assert_eq!(seen[2].body, seen[0].body);
    let retry: Value = serde_json::from_slice(&seen[1].body).unwrap();
    assert!(retry["generationConfig"].get("thinkingConfig").is_none());
    set_env("GEMINI_API_KEY", None);
    set_transport(None);
}

#[test]
fn only_loopback_clients_ignore_the_environment() {
    let _g = lock();
    set_transport(None);
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    rt.block_on(async {
        for host in ["localhost", "127.0.0.2", "[::1]", "[::ffff:127.0.0.1]", "localhost."] {
            let origin = http::origin(&format!("http://{host}:8080/v1/chat?model=test"));
            assert_eq!(origin, format!("http://{host}:8080"));
            assert!(!client(&origin).trust_env(), "{host}");
        }
        assert!(client("https://localhost.example.com/v1").trust_env());
        http::aclose_all().await;
    });
}

#[test]
fn the_pooled_client_is_not_reused_across_runtimes() {
    let _g = lock();
    set_transport(None);
    let one = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    let a = one.block_on(async { (client("http://127.0.0.1:1"), client("http://127.0.0.1:1")) });
    assert!(a.0.same(&a.1), "one runtime, one client per base URL");
    let two = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    let b = two.block_on(async { client("http://127.0.0.1:1") });
    assert!(!a.0.same(&b), "a new runtime gets its own client");
    one.block_on(http::aclose_all());
    two.block_on(http::aclose_all());
}

#[tokio::test(start_paused = true)]
async fn the_fake_marks_its_timing_and_waits_its_delays() {
    let p = FakeProvider::scripted("bench", "click 1 2\n")
        .with_chunk(4)
        .with_delays(0.05, 0.3);
    let t0 = tokio::time::Instant::now();
    let msgs = [Message::user("go")];
    let mut s = p.stream(&msgs, &[], &[], 800);
    let first = s.next().await.unwrap().unwrap();
    assert_eq!(first.text(), "clic");
    assert!(t0.elapsed() >= Duration::from_millis(350));
    let rest: Vec<String> = s.map(|c| c.unwrap().into_text()).collect().await;
    assert_eq!(rest, vec!["k 1 ", "2\n"]);
    assert!(t0.elapsed() >= Duration::from_millis(450));
    let t = p.timing().unwrap();
    let (h, f, d) = (t.headers_at.unwrap(), t.first_token_at.unwrap(), t.done_at.unwrap());
    // (clock::monotonic is process-wide; under a paused runtime its readings only keep their order.)
    assert!(h >= t.request_start && f >= h && d >= f);
    assert_eq!(p.calls().len(), 1);
}

#[tokio::test]
async fn post_json_returns_the_reply_or_a_scrubbed_error() {
    let _g = lock();
    let stub = Stub::new(|r, _| {
        Ok(match r.url.as_str() {
            "https://api.example.com/ok" => (
                200,
                "application/json".into(),
                br#"{"answers": [1, 2.5, NaN]}"#.to_vec(),
            ),
            "https://api.example.com/bad" => (
                500,
                "application/json".into(),
                br#"{"error": {"message": "boom", "code": "e"}, "user": "x"}"#.to_vec(),
            ),
            _ => (200, "text/html".into(), b"<html>".to_vec()),
        })
    });
    let ok = post_json("https://api.example.com/ok", &[], &json!({"q": 1}), "", Some(10.0))
        .await
        .unwrap();
    assert_eq!(ok, json!({"answers": [1, 2.5, null]}));
    let r = &stub.seen()[0];
    assert_eq!((r.timeout.connect, r.timeout.read), (10.0, 10.0));
    assert_eq!(r.header("content-type"), Some("application/json"));
    assert_eq!(r.header("user-agent"), Some("starling/0.1"));
    let err = post_json("https://api.example.com/bad", &[], &json!({}), "", None)
        .await
        .unwrap_err();
    assert_eq!(
        (err.type_name(), err.message().as_str()),
        ("ProviderError", "HTTP 500 from api.example.com: boom (e)")
    );
    let err = post_json("https://api.example.com/html", &[], &json!({}), "", None)
        .await
        .unwrap_err();
    assert_eq!(err.type_name(), "JSONDecodeError");
    assert_eq!(err.message(), "Expecting value: line 1 column 1 (char 0)");
    set_transport(None);
}

#[tokio::test]
async fn openrouter_list_models_reads_the_public_list() {
    let _g = lock();
    let stub = Stub::new(|r, _| {
        Ok(if r.url.ends_with("/api/v1/models") {
            (200, "application/json".into(), br#"{"data": [{"id": "a/b"}]}"#.to_vec())
        } else {
            (503, "application/json".into(), b"{}".to_vec())
        })
    });
    let models = openrouter::list_models("https://openrouter.ai/api/v1").await.unwrap();
    assert_eq!(models, json!([{"id": "a/b"}]));
    assert!(stub.seen()[0].header("authorization").is_none());
    let err = openrouter::list_models("https://down.example/v1").await.unwrap_err();
    assert_eq!(err.type_name(), "HTTPStatusError");
    assert_eq!(
        err.message(),
        "Server error '503 Service Unavailable' for url 'https://down.example/v1/models'\n\
         For more information check: https://developer.mozilla.org/en-US/docs/Web/HTTP/Status/503"
    );
    set_transport(None);
}

#[tokio::test]
async fn transport_errors_keep_their_class_and_host() {
    let _g = lock();
    Stub::new(|r, _| {
        Err(HttpError::new(
            HttpErrorKind::ConnectError,
            "All connection attempts failed",
            &r.url,
        ))
    });
    set_env("ANTHROPIC_API_KEY", Some("test-anthropic-key-0001"));
    let p = get_provider("anthropic:m", Some(&Config::default())).unwrap();
    let msgs = [Message::user("go")];
    let err = p.stream(&msgs, &[], &[], 10).next().await.unwrap().unwrap_err();
    assert_eq!(
        (err.type_name(), err.host()),
        ("ConnectError", Some("api.anthropic.com"))
    );
    assert_eq!(
        starling_brain::redact::error_text(err.type_name(), &err.message(), err.host(), 300),
        "ConnectError: All connection attempts failed (api.anthropic.com)"
    );
    set_env("ANTHROPIC_API_KEY", None);
    set_transport(None);
}

#[tokio::test]
async fn the_apps_key_is_the_fallback_after_the_environment() {
    let _g = lock();
    let stub = Stub::new(|_, _| Ok(sse(&[json!({"type": "message_stop"})])));
    set_env("ANTHROPIC_API_KEY", None);
    set_env("CLAUDE_API_KEY", None);
    set_key_lookup(Some(Arc::new(|vendor: &str| {
        (vendor == "anthropic").then(|| "keychain-anthropic-key".to_string())
    })));
    let msgs = [Message::user("go")];
    let p = get_provider("anthropic:m", Some(&Config::default())).unwrap();
    let _: Vec<_> = p.stream(&msgs, &[], &[], 10).collect().await;
    assert_eq!(stub.seen()[0].header("x-api-key"), Some("keychain-anthropic-key"));
    // The environment, as the Python reads it, comes first.
    set_env("ANTHROPIC_API_KEY", Some("env-anthropic-key-0001"));
    let p = get_provider("anthropic:m", Some(&Config::default())).unwrap();
    let _: Vec<_> = p.stream(&msgs, &[], &[], 10).collect().await;
    assert_eq!(stub.seen()[1].header("x-api-key"), Some("env-anthropic-key-0001"));
    set_env("ANTHROPIC_API_KEY", None);
    // OpenAI Responses reads its key at call time: the app's, when no OPENAI_API_KEY is set.
    set_env("OPENAI_API_KEY", None);
    set_key_lookup(Some(Arc::new(|vendor: &str| {
        (vendor == "openai").then(|| "keychain-openai-key".to_string())
    })));
    let stub = Stub::new(|_, _| Ok(sse(&[json!({"type": "response.completed", "response": {}})])));
    let p = get_provider("openai:gpt-6-luna", Some(&Config::default())).unwrap();
    let _: Vec<_> = p.stream(&msgs, &[], &[], 10).collect().await;
    assert_eq!(
        stub.seen()[0].header("authorization"),
        Some("Bearer keychain-openai-key")
    );
    set_key_lookup(None);
    set_transport(None);
}

#[tokio::test]
async fn an_app_vendor_is_an_openai_compatible_vendor_with_a_bearer_token() {
    let _g = lock();
    let stub = Stub::new(|_, _| Ok(sse(&[json!({"choices": [{"delta": {"content": "click 1 2\n"}}]})])));
    register_vendor("acme-cloud", "openai_compatible");
    set_key_lookup(Some(Arc::new(|vendor: &str| {
        (vendor == "acme-cloud").then(|| "acme-token-0001".to_string())
    })));
    let mut cfg = Config::default();
    cfg.base_urls
        .insert("acme-cloud".into(), "https://cloud.acme.example/api/v1/".into());
    cfg.key_envs.insert("acme-cloud".into(), Vec::new());
    let p = get_provider("acme-cloud:acme-1", Some(&cfg)).unwrap();
    assert_eq!(p.name(), "acme-cloud:acme-1");
    let msgs = [Message::user("go")];
    let frames = [FRAME()];
    let out: Vec<String> = p
        .stream(&msgs, &frames, &[], 50)
        .map(|c| c.unwrap().into_text())
        .collect()
        .await;
    assert_eq!(out, vec!["click 1 2\n"]);
    let r = &stub.seen()[0];
    assert_eq!(r.url, "https://cloud.acme.example/api/v1/chat/completions");
    assert_eq!(r.header("authorization"), Some("Bearer acme-token-0001"));
    let body: Value = serde_json::from_slice(&r.body).unwrap();
    assert_eq!(body["model"], "acme-1");
    assert!(
        body["messages"][0]["content"][0]["image_url"]["url"]
            .as_str()
            .unwrap()
            .starts_with("data:image/jpeg;base64,")
    );
    // Python's table is unchanged; a known name cannot be taken over.
    register_vendor("openai", "fake");
    assert!(matches!(
        build("openai:gpt-6-luna", Some(&cfg)),
        Ok(Built::OpenAIResponses(_))
    ));
    unregister_vendor("acme-cloud");
    assert!(build("acme-cloud:acme-1", Some(&cfg)).is_err());
    set_key_lookup(None);
    set_transport(None);
}
