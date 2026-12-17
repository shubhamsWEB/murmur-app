//! `sarvam:<model>` and `murmur-cloud:<model>`: the registry, the request Murmur's router sends today (Chat
//! Completions, a bearer key or token, reasoning off, asked again without it when refused), text only (frames are
//! left out and the model is told), the decider over them, and a dry-run session planning through it. Every request
//! goes to a stub transport; the keys are made-up test strings handed over by a test key lookup.

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;

use starling_brain::config::{Config, Env};
use starling_brain::decide::{Question, get_decider};
use starling_brain::providers::base::{Frame, Message, set_key_lookup};
use starling_brain::providers::http::{HttpError, Request, Response, Transport, set_transport};
use starling_brain::providers::sarvam::{self, TEXT_ONLY_NOTE};
use starling_brain::providers::{Built, Provider, build, get_provider, known_vendors, register_vendor};
use futures_util::StreamExt;
use serde_json::{Value, json};
use tokio::sync::mpsc;

/// The tests share the transport and the key lookup.
static SERIAL: LazyLock<tokio::sync::Mutex<()>> = LazyLock::new(|| tokio::sync::Mutex::new(()));

const SARVAM_TEST_KEY: &str = "test-sarvam-key-0001";
const CLOUD_TEST_TOKEN: &str = "test-cloud-token-0001";

type Reply = Box<dyn Fn(&Request, usize) -> (u16, String, Vec<u8>) + Send + Sync>;

struct Stub {
    reply: Reply,
    seen: Mutex<Vec<Request>>,
}

impl Stub {
    fn install(reply: impl Fn(&Request, usize) -> (u16, String, Vec<u8>) + Send + Sync + 'static) -> Installed {
        let stub = Arc::new(Stub {
            reply: Box::new(reply),
            seen: Mutex::new(Vec::new()),
        });
        set_transport(Some(stub.clone()));
        set_key_lookup(Some(Arc::new(|vendor: &str| match vendor {
            "sarvam" => Some(SARVAM_TEST_KEY.to_string()),
            "murmur-cloud" => Some(CLOUD_TEST_TOKEN.to_string()),
            _ => None,
        })));
        sarvam::reset_settled();
        Installed(stub)
    }

    fn seen(&self) -> Vec<Request> {
        self.seen.lock().unwrap().clone()
    }

    fn bodies(&self) -> Vec<Value> {
        self.seen()
            .iter()
            .map(|r| serde_json::from_slice(&r.body).unwrap())
            .collect()
    }
}

/// The installed stub; dropping it puts the transport and the key lookup back. (Not a `Drop` on `Stub` itself: the
/// transport slot holds the last `Arc`, which is released while the slot is locked.)
struct Installed(Arc<Stub>);

impl std::ops::Deref for Installed {
    type Target = Stub;

    fn deref(&self) -> &Stub {
        &self.0
    }
}

impl Drop for Installed {
    fn drop(&mut self) {
        set_transport(None);
        set_key_lookup(None);
    }
}

impl Transport for Stub {
    fn send(&self, request: Request) -> Pin<Box<dyn Future<Output = Result<Response, HttpError>> + Send>> {
        let n = {
            let mut seen = self.seen.lock().unwrap();
            seen.push(request.clone());
            seen.len()
        };
        let (status, ctype, body) = (self.reply)(&request, n);
        Box::pin(async move {
            Ok(Response {
                status_code: status,
                headers: vec![("content-type".into(), ctype)],
                url: request.url,
                body: Box::pin(futures_util::stream::iter([Ok(body)])),
            })
        })
    }
}

fn sse(texts: &[&str]) -> (u16, String, Vec<u8>) {
    let mut body = String::new();
    for t in texts {
        body.push_str(&format!(
            "data: {}\n\n",
            json!({"choices": [{"delta": {"content": t}}]})
        ));
    }
    body.push_str(&format!(
        "data: {}\n\n",
        json!({"choices": [], "usage": {"prompt_tokens": 120, "completion_tokens": 9}})
    ));
    body.push_str("data: [DONE]\n\n");
    (200, "text/event-stream".into(), body.into_bytes())
}

fn error(status: u16, message: &str) -> (u16, String, Vec<u8>) {
    (
        status,
        "application/json".into(),
        json!({"error": {"code": "bad_request", "message": message}})
            .to_string()
            .into_bytes(),
    )
}

fn frame() -> Frame {
    Frame::new(b"jpg".to_vec(), 4, 2, 0.0)
}

async fn run(p: &dyn Provider, messages: &[Message], frames: &[Frame]) -> Result<Vec<String>, String> {
    let mut out = vec![];
    let mut s = p.stream(messages, frames, &[], 256);
    while let Some(c) = s.next().await {
        out.push(c.map_err(|e| e.message())?.into_text());
    }
    Ok(out)
}

#[tokio::test]
async fn the_specs_build_sarvam_and_murmur_cloud() {
    let _serial = SERIAL.lock().await;
    let _stub = Stub::install(|_, _| sse(&[]));
    let cfg = Config::default();
    let Ok(Built::Sarvam(p)) = build("sarvam:sarvam-105b", Some(&cfg)) else {
        panic!("sarvam: is a SarvamProvider")
    };
    assert_eq!(p.name(), "sarvam:sarvam-105b");
    assert_eq!(p.base_url, "https://api.sarvam.ai/v2");
    assert!(p.has_key());
    assert!(!p.supports_images());
    assert_eq!(p.effort, "none");
    // No model: Murmur's default.
    let p = get_provider("sarvam:", Some(&cfg)).unwrap();
    assert_eq!(p.name(), "sarvam:sarvam-105b");
    let Ok(Built::Sarvam(c)) = build("murmur-cloud:", Some(&cfg)) else {
        panic!("murmur-cloud: is a SarvamProvider")
    };
    assert_eq!(c.name(), "murmur-cloud:sarvam-105b");
    assert_eq!(c.base_url, "https://cloud.usemurmur.live/sarvam/v2");
    assert!(known_vendors().contains(&"sarvam".to_string()));
    assert!(known_vendors().contains(&"murmur-cloud".to_string()));
    // Built in: an app name cannot take them over.
    register_vendor("sarvam", "fake");
    assert!(matches!(build("sarvam:x", Some(&cfg)), Ok(Built::Sarvam(_))));
    // Another Murmur Cloud server, by environment or config; the base URL is checked as every vendor's is.
    let env = Env::from_pairs([(
        "STARLING_MURMUR_CLOUD_BASE_URL".to_string(),
        "https://cloud.test.example/sarvam/v2/".to_string(),
    )]);
    let c = sarvam::create_in("sarvam-105b", &cfg, "murmur-cloud", &env).unwrap();
    assert_eq!(c.base_url, "https://cloud.test.example/sarvam/v2");
    let mut plain = Config::default();
    plain
        .base_urls
        .insert("sarvam".into(), "http://sarvam.test.example/v2".into());
    let err = sarvam::create_in("sarvam-105b", &plain, "sarvam", &Env::default())
        .err()
        .unwrap();
    assert!(err.contains("cleartext"), "{err}");
    // The key: the environment first, then the app's.
    let env = Env::from_pairs([("SARVAM_API_KEY".to_string(), "test-env-key-0002".to_string())]);
    let p = sarvam::create_in("sarvam-105b", &cfg, "sarvam", &env).unwrap();
    assert_eq!(p.headers().unwrap()[1].1, "Bearer test-env-key-0002");
    let p = sarvam::create_in("sarvam-105b", &cfg, "sarvam", &Env::default()).unwrap();
    assert_eq!(p.headers().unwrap()[1].1, format!("Bearer {SARVAM_TEST_KEY}"));
    // Reasoning effort from config.
    let low = Config {
        reasoning_effort: "low".into(),
        ..Config::default()
    };
    let Ok(Built::Sarvam(p)) = build("sarvam:sarvam-105b", Some(&low)) else {
        panic!()
    };
    assert_eq!(p.effort, "low");
}

#[tokio::test]
async fn sarvam_gets_murmurs_request_with_text_only() {
    let _serial = SERIAL.lock().await;
    let stub = Stub::install(|_, _| sse(&["press cmd+t\n", "done \"ok\"\n"]));
    let p = get_provider("sarvam:sarvam-105b", Some(&Config::default())).unwrap();
    let msgs = [Message::system("plan"), Message::user("Task: open a tab")];
    let out = run(p.as_ref(), &msgs, &[frame(), frame()]).await.unwrap();
    assert_eq!(out, ["press cmd+t\n", "done \"ok\"\n"]);
    let r = &stub.seen()[0];
    assert_eq!(r.method, "POST");
    assert_eq!(r.url, "https://api.sarvam.ai/v2/chat/completions");
    assert_eq!(
        r.header("authorization"),
        Some(format!("Bearer {SARVAM_TEST_KEY}").as_str())
    );
    let body = &stub.bodies()[0];
    assert_eq!(
        *body,
        json!({
            "model": "sarvam-105b",
            "messages": [
                {"role": "system", "content": "plan"},
                {"role": "user", "content": format!("Task: open a tab\n\n{TEXT_ONLY_NOTE}")},
            ],
            "stream": true,
            "max_tokens": 256,
            "temperature": 0.2,
            "stream_options": {"include_usage": true},
            "reasoning_effort": "none",
        })
    );
    assert!(!String::from_utf8_lossy(&r.body).contains("image_url"));
    let t = p.timing().unwrap();
    assert_eq!((t.input_tokens, t.output_tokens), (Some(120), Some(9)));
    // Without frames, the messages go as they are.
    run(p.as_ref(), &msgs, &[]).await.unwrap();
    assert_eq!(stub.bodies()[1]["messages"][1]["content"], "Task: open a tab");
}

#[tokio::test]
async fn murmur_cloud_sends_the_token_and_shows_its_errors() {
    let _serial = SERIAL.lock().await;
    let stub = Stub::install(|_, n| {
        if n == 1 {
            sse(&["wait 100\n"])
        } else {
            error(429, "This month's free allowance is used up.")
        }
    });
    let p = get_provider("murmur-cloud:sarvam-105b", Some(&Config::default())).unwrap();
    let msgs = [Message::user("go")];
    assert_eq!(run(p.as_ref(), &msgs, &[frame()]).await.unwrap(), ["wait 100\n"]);
    let r = &stub.seen()[0];
    assert_eq!(r.url, "https://cloud.usemurmur.live/sarvam/v2/chat/completions");
    assert_eq!(
        r.header("authorization"),
        Some(format!("Bearer {CLOUD_TEST_TOKEN}").as_str())
    );
    assert_eq!(stub.bodies()[0]["reasoning_effort"], "none");
    let err = run(p.as_ref(), &msgs, &[]).await.unwrap_err();
    assert!(err.starts_with("HTTP 429 from cloud.usemurmur.live"), "{err}");
    assert!(err.contains("free allowance is used up"), "{err}");
    assert!(!err.contains(CLOUD_TEST_TOKEN));
    // Not signed in: a plain error, nothing sent.
    set_key_lookup(None);
    let p = get_provider("murmur-cloud:sarvam-105b", Some(&Config::default())).unwrap();
    let before = stub.seen().len();
    let err = run(p.as_ref(), &msgs, &[]).await.unwrap_err();
    assert_eq!(err, "not signed in to Murmur Cloud (sign in in Murmur's settings)");
    let p = get_provider("sarvam:sarvam-105b", Some(&Config::default())).unwrap();
    let err = run(p.as_ref(), &msgs, &[]).await.unwrap_err();
    assert_eq!(
        err,
        "no Sarvam API key (add it in Murmur's settings or set SARVAM_API_KEY)"
    );
    assert_eq!(stub.seen().len(), before);
}

#[tokio::test]
async fn a_model_that_refuses_reasoning_off_is_asked_again_without_it() {
    let _serial = SERIAL.lock().await;
    let stub = Stub::install(|r, _| {
        let body: Value = serde_json::from_slice(&r.body).unwrap();
        if body.get("reasoning_effort").is_some() {
            error(400, "reasoning_effort is not supported for this model")
        } else {
            sse(&["click 1 2\n"])
        }
    });
    let p = get_provider("sarvam:glm-5.3-flash", Some(&Config::default())).unwrap();
    let msgs = [Message::user("go")];
    assert_eq!(run(p.as_ref(), &msgs, &[]).await.unwrap(), ["click 1 2\n"]);
    let bodies = stub.bodies();
    assert_eq!(bodies.len(), 2);
    assert_eq!(bodies[0]["reasoning_effort"], "none");
    assert!(bodies[1].get("reasoning_effort").is_none());
    // Remembered for the model: the next request goes without it at once.
    assert_eq!(run(p.as_ref(), &msgs, &[]).await.unwrap(), ["click 1 2\n"]);
    assert_eq!(stub.bodies().len(), 3);
    assert!(stub.bodies()[2].get("reasoning_effort").is_none());
    // Another model still asks with it first.
    let q = get_provider("sarvam:sarvam-105b", Some(&Config::default())).unwrap();
    run(q.as_ref(), &msgs, &[]).await.unwrap();
    assert_eq!(stub.bodies()[3]["reasoning_effort"], "none");
}

#[tokio::test]
async fn other_errors_are_not_asked_again() {
    let _serial = SERIAL.lock().await;
    let stub = Stub::install(|_, _| error(400, "messages must not be empty"));
    let p = get_provider("sarvam:sarvam-105b", Some(&Config::default())).unwrap();
    let err = run(p.as_ref(), &[Message::user("go")], &[]).await.unwrap_err();
    assert!(err.contains("messages must not be empty"), "{err}");
    assert_eq!(stub.seen().len(), 1);
    // A refusal once there is no step left is the error itself.
    let stub = Stub::install(|_, _| error(400, "reasoning is always on for this model"));
    let p = get_provider("sarvam:kimi", Some(&Config::default())).unwrap();
    let err = run(p.as_ref(), &[Message::user("go")], &[]).await.unwrap_err();
    assert!(err.contains("reasoning is always on"), "{err}");
    assert_eq!(stub.seen().len(), 2);
}

#[tokio::test]
async fn the_decider_answers_from_text_only() {
    let _serial = SERIAL.lock().await;
    let stub = Stub::install(|_, _| {
        sse(&[
            "{\"answers\":[{\"name\":\"risky\",\"type\":\"predicate\",",
            "\"probability\":0.25}]}",
        ])
    });
    let cfg = Config::default();
    let d = get_decider("sarvam", Some(&cfg)).unwrap();
    assert_eq!(d.name(), "structured:sarvam:sarvam-105b");
    assert!(d.text_only());
    let c = get_decider("murmur-cloud:sarvam-105b", Some(&cfg)).unwrap();
    assert_eq!(c.name(), "structured:murmur-cloud:sarvam-105b");
    assert!(c.text_only());
    // The Python's deciders still read images.
    assert!(
        !get_decider("structured:openrouter:a/b", Some(&cfg))
            .unwrap()
            .text_only()
    );
    let q = [Question::new("risky", "predicate", "Does this send anything?")];
    let answers = d.decide(&q, "press #3 (Send)", &[frame()], None).await.unwrap();
    assert_eq!(answers[0].probability, Some(0.25));
    let body = &stub.bodies()[0];
    assert_eq!(stub.seen()[0].url, "https://api.sarvam.ai/v2/chat/completions");
    assert_eq!(body["reasoning_effort"], "none");
    assert!(
        body["messages"][1]["content"]
            .as_str()
            .unwrap()
            .ends_with(TEXT_ONLY_NOTE)
    );
    assert!(!String::from_utf8_lossy(&stub.seen()[0].body).contains("image_url"));
    let err = get_decider("sarvm", Some(&cfg)).err().unwrap();
    assert!(err.message().contains("murmur-cloud, nemotron"), "{}", err.message());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_session_plans_through_sarvam_to_a_dry_run_action() {
    let _serial = SERIAL.lock().await;
    use starling_brain::server::dispatch::loop_factory;
    use starling_brain::server::session::{Incoming, Outgoing, Session, SessionEnv};
    let stub = Stub::install(|_, _| sse(&["press cmd+t\n", "done \"opened a new Safari tab\"\n"]));
    let cfg = Config {
        provider: "sarvam:sarvam-105b".into(),
        decider: "local".into(),
        ..Config::default()
    };
    let (tx, mut rx) = mpsc::unbounded_channel();
    let s = Session::new(
        cfg,
        Some(tx),
        SessionEnv {
            brain: Some(loop_factory(None)),
            ..SessionEnv::default()
        },
    );
    s.create(
        json!({"mode": "dry-run", "modes": ["dry-run", "background", "drive"], "target_app": "FixtureApp"})
            .as_object()
            .unwrap(),
    )
    .await
    .unwrap();
    let img = starling_brain::capture::gate::Image::new(
        starling_brain::capture::gate::Mode::Rgb,
        1280,
        800,
        &[255, 255, 255],
    );
    let mut msg = vec![1u8];
    msg.extend_from_slice(&0.5f64.to_be_bytes());
    msg.extend_from_slice(&1u32.to_be_bytes());
    msg.extend_from_slice(&starling_brain::capture::gate::encode_jpeg(&img, 75).unwrap());
    s.receive(Incoming::Binary(msg)).await.unwrap();
    s.receive(Incoming::Text(
        json!({"type": "input.text.append", "data": {"text": "open a new Safari tab"}}).to_string(),
    ))
    .await
    .unwrap();
    let mut lines = vec![];
    let mut last = Value::Null;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
    while tokio::time::Instant::now() < deadline {
        let Ok(Some(Outgoing::Text(t))) = tokio::time::timeout_at(deadline, rx.recv()).await else {
            break;
        };
        let e: Value = serde_json::from_str(&t).unwrap();
        let d = e["data"].clone();
        match e["type"].as_str().unwrap() {
            "computer.commands" => {
                for c in d["cmds"].as_array().unwrap() {
                    lines.push(c["line"].clone());
                    let r = json!({"type": "computer.command.results", "data": {"results": [{"cmd_id": c["cmd_id"], "at": 1, "ok": true}]}});
                    s.receive(Incoming::Text(r.to_string())).await.unwrap();
                }
            }
            "error" => panic!("{d}"),
            "task.updated" if ["done", "stopped"].contains(&d["state"].as_str().unwrap_or("")) => {
                last = d;
                break;
            }
            _ => {}
        }
    }
    s.close().await;
    assert_eq!(last["state"], "done", "{last}");
    assert_eq!(lines, [json!("press cmd+t"), json!("done \"opened a new Safari tab\"")]);
    // The planner's request: Sarvam's, with no screenshot.
    let planner: Vec<Request> = stub
        .seen()
        .into_iter()
        .filter(|r| r.url == "https://api.sarvam.ai/v2/chat/completions")
        .collect();
    assert!(!planner.is_empty());
    for r in &planner {
        let body = String::from_utf8_lossy(&r.body).to_string();
        assert!(!body.contains("image_url"));
        assert!(body.contains("open a new Safari tab"));
        assert!(body.contains("\"reasoning_effort\":\"none\""));
    }
}
