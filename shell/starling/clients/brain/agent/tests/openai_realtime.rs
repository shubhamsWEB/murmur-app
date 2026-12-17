//! providers/openai_realtime.rs held to tests/fixtures/openai_realtime.json (docs/starling-port/recorders/
//! openai_realtime.py): for every case the socket request (url, headers, proxy), every text frame sent, byte for
//! byte, what was yielded, the error that ended the stream and the timing marks. The socket is a scripted stand-in;
//! the keys are made-up test strings.

use std::sync::{Arc, Mutex};

use starling_brain::config::Env;
use starling_brain::live::base::BoxFut;
use starling_brain::live::openai::{WsConnection, WsConnector, WsError, WsRequest};
use starling_brain::providers::base::{Frame, Message, Provider, ToolSpec};
use starling_brain::providers::openai_realtime::{OpenAIRealtime, create};
use starling_brain::providers::pyjson::PyErr;
use futures_util::StreamExt;
use serde_json::{Value, json};

fn fixture() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/openai_realtime.json");
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

struct FakeWs {
    replies: Mutex<Vec<String>>,
    sent: Arc<Mutex<Vec<String>>>,
}

impl WsConnection for FakeWs {
    fn send(&self, text: String) -> BoxFut<'_, Result<(), PyErr>> {
        self.sent.lock().unwrap().push(text);
        Box::pin(async { Ok(()) })
    }

    fn recv(&self) -> BoxFut<'_, Result<String, WsError>> {
        let next = {
            let mut r = self.replies.lock().unwrap();
            if r.is_empty() { None } else { Some(r.remove(0)) }
        };
        Box::pin(async move { next.ok_or_else(|| WsError::Other(PyErr::new("RuntimeError", "script ran out"))) })
    }

    fn close(&self) -> BoxFut<'_, Result<(), PyErr>> {
        Box::pin(async { Ok(()) })
    }
}

type Seen = (WsConnector, Arc<Mutex<Option<WsRequest>>>, Arc<Mutex<Vec<String>>>);

/// A connector answering with `replies`; the request and the frames sent are kept.
fn connector(replies: Vec<String>) -> Seen {
    let request = Arc::new(Mutex::new(None));
    let sent = Arc::new(Mutex::new(Vec::new()));
    let (r2, s2) = (request.clone(), sent.clone());
    let c: WsConnector = Arc::new(move |req: WsRequest| {
        *r2.lock().unwrap() = Some(req);
        let ws = FakeWs {
            replies: Mutex::new(replies.clone()),
            sent: s2.clone(),
        };
        Box::pin(async move { Ok(Arc::new(ws) as Arc<dyn WsConnection>) })
    });
    (c, request, sent)
}

fn frames() -> Vec<Frame> {
    vec![
        Frame::new(b"\xff\xd8jpeg-one".to_vec(), 64, 40, 0.0),
        Frame::new((0u8..40).collect::<Vec<u8>>(), 32, 20, 0.0),
    ]
}

fn tools() -> Vec<ToolSpec> {
    vec![
        ToolSpec::new("lookup", "Look a word up \u{e9}").with_parameters(
            json!({"properties": {"word": {"type": "string"}}, "required": ["word"], "type": "object"}),
        ),
        ToolSpec::new("noop", "Nothing"),
    ]
}

#[tokio::test]
async fn every_case_matches_the_python() {
    let fx = fixture();
    let cases = fx["cases"].as_array().unwrap();
    assert_eq!(cases.len(), 70);
    let (frames, tools) = (frames(), tools());
    let mut failures = vec![];
    for (i, row) in cases.iter().enumerate() {
        let case = &row["case"];
        let replies: Vec<String> = case["replies"]
            .as_array()
            .unwrap()
            .iter()
            .map(|r| match r {
                Value::String(s) => s.clone(),
                // json.dumps of the scripted dict (ASCII, ", " and ": ").
                other => {
                    starling_brain::decide::structured::dumps(&starling_brain::providers::pyjson::from_value(other))
                }
            })
            .collect();
        let (conn, request, sent) = connector(replies);
        let model = case["model"].as_str().unwrap_or("gpt-realtime-2.1");
        let base = case["base_url"].as_str().unwrap_or("https://api.openai.com/v1");
        let mut p = OpenAIRealtime::new(model, case["key"].as_str().map(str::to_string), base);
        p.connector = Some(conn);
        p.env = Some(Env::from_pairs(
            case["env_key"]
                .as_str()
                .map(|k| ("OPENAI_API_KEY".to_string(), k.to_string())),
        ));
        let msgs: Vec<Message> = case["messages"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| Message::new(m[0].as_str().unwrap(), m[1].as_str().unwrap()))
            .collect();
        let images = &frames[..case["images"].as_u64().unwrap_or(0) as usize];
        let tl = &tools[..case["tools"].as_u64().unwrap_or(0) as usize];
        let audio = case["audio"].as_array().map(|chunks| {
            let chunks: Vec<Vec<u8>> = chunks
                .iter()
                .map(|c| {
                    c.as_array()
                        .unwrap()
                        .iter()
                        .map(|b| b.as_u64().unwrap() as u8)
                        .collect()
                })
                .collect();
            Box::pin(futures_util::stream::iter(chunks)) as starling_brain::providers::openai_realtime::AudioChunks
        });
        let max_tokens = case["max_tokens"].as_i64().unwrap_or(800);
        let mut yielded = vec![];
        let mut error = Value::Null;
        {
            let mut s = p.stream_audio(&msgs, images, tl, max_tokens, audio);
            while let Some(c) = s.next().await {
                match c {
                    Ok(c) => yielded.push(json!(c.into_text())),
                    Err(e) => {
                        error = json!({"type": e.type_name(), "message": e.message()});
                        break;
                    }
                }
            }
        }
        let req = request.lock().unwrap().clone();
        let got = json!({
            "name": p.name(),
            "base_url": p.base_url,
            "url": req.as_ref().map(|r| r.url.clone()),
            "headers": req.as_ref().map(|r| r.headers.iter().map(|(k, v)| json!([k, v])).collect::<Vec<_>>()),
            "proxy": req.as_ref().and_then(|r| r.proxy),
            "sent": *sent.lock().unwrap(),
            "yielded": yielded,
            "error": error,
            "done_marked": p.timing().unwrap().done_at.is_some(),
            "token_marked": p.timing().unwrap().first_token_at.is_some(),
            "headers_marked": p.timing().unwrap().headers_at.is_some(),
        });
        for k in [
            "name",
            "base_url",
            "url",
            "headers",
            "proxy",
            "sent",
            "yielded",
            "error",
            "done_marked",
            "token_marked",
            "headers_marked",
        ] {
            if got[k] != row[k] {
                failures.push(format!("case {i} {k}:\n   got {}\n  want {}", got[k], row[k]));
            }
        }
    }
    assert!(
        failures.is_empty(),
        "{} failures:\n{}",
        failures.len(),
        failures.join("\n")
    );
}

#[test]
fn the_registry_builds_it() {
    let cfg = starling_brain::config::Config::default();
    let p = starling_brain::providers::get_provider("openai-realtime:gpt-realtime-2.1", Some(&cfg)).unwrap();
    assert_eq!(p.name(), "openai-realtime:gpt-realtime-2.1");
    assert!(p.supports_images() && p.supports_audio_in());
    let r = create("x", &cfg).unwrap();
    assert_eq!(r.base_url, "https://api.openai.com/v1");
    assert_eq!(r.url(), "wss://api.openai.com/v1/realtime?model=x");
    assert!(starling_brain::providers::get_provider("realtime:gpt-realtime-2.1", Some(&cfg)).is_ok());
}
