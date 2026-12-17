//! The helpers under Starling's (MIT) model adapters held to the Python: tests/fixtures/providers_helpers.json is
//! recorded from the Python by docs/starling-port/recorders/providers_helpers.py. Python's json.loads (values, str()
//! and the error's message and position), httpx's line reading, _http.sse_json's events, _safe_error_text,
//! _event_reason, the URL host and origin, gemini.default_thinking, vercel.tool_call_line, is_ollama, and the fake
//! provider (unreliable() with Python's random, the demo script, its chunks and create()).

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};

use base64::Engine;
use starling_brain::providers::base::{Frame, Message, ToolSpec};
use starling_brain::providers::fake::{self, FakeProvider, unreliable};
use starling_brain::providers::http::{
    self, DEFAULT_TIMEOUT, HttpError, LineDecoder, Request, Response, Transport, USER_AGENT, Utf8Decoder,
    safe_error_text, set_transport, sse_json,
};
use starling_brain::providers::openai_compatible::is_ollama;
use starling_brain::providers::openai_responses::_event_reason;
use starling_brain::providers::pyjson::{self, from_value, loads, py_repr, py_str};
use starling_brain::providers::vercel::tool_call_line;
use starling_brain::providers::{Provider, VENDORS, gemini};
use futures_util::StreamExt;
use serde_json::{Value, json};

fn fixture() -> &'static Value {
    static FX: std::sync::OnceLock<Value> = std::sync::OnceLock::new();
    FX.get_or_init(|| {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/providers_helpers.json");
        serde_json::from_str(&std::fs::read_to_string(path).expect("providers_helpers.json")).unwrap()
    })
}

fn bytes(c: &Value) -> Vec<u8> {
    match c {
        Value::String(s) => s.as_bytes().to_vec(),
        other => base64::engine::general_purpose::STANDARD
            .decode(other["b64"].as_str().unwrap())
            .unwrap(),
    }
}

fn s(v: &Value) -> &str {
    v.as_str().unwrap()
}

#[test]
fn constants_match() {
    let fx = fixture();
    let vendors: serde_json::Map<String, Value> = VENDORS.iter().map(|(k, v)| (k.to_string(), json!(v))).collect();
    assert_eq!(Value::Object(vendors), fx["vendors"]);
    assert_eq!(USER_AGENT, fx["user_agent"]);
    let t = &fx["default_timeout"];
    assert_eq!(
        (
            DEFAULT_TIMEOUT.connect,
            DEFAULT_TIMEOUT.read,
            DEFAULT_TIMEOUT.write,
            DEFAULT_TIMEOUT.pool
        ),
        (
            t["connect"].as_f64().unwrap(),
            t["read"].as_f64().unwrap(),
            t["write"].as_f64().unwrap(),
            t["pool"].as_f64().unwrap()
        )
    );
    assert_eq!(fake::DEFAULT_SCRIPT, fx["default_script"]);
    assert_eq!(fake::demo_script(), fx["demo_script"]);
}

/// Python's repr of a lone surrogate ("\\ud800") as the U+FFFD this port reads it as.
fn lone_surrogates(text: &str) -> String {
    let re = regex::Regex::new(r"\\u[dD][89a-fA-F][0-9a-fA-F]{2}").unwrap();
    re.replace_all(text, "\u{fffd}").into_owned()
}

#[test]
fn json_loads_like_python() {
    let mut bad = Vec::new();
    let cases = fixture()["json"].as_array().unwrap();
    for c in cases {
        let text = s(&c["text"]);
        match (loads(text), c.get("error")) {
            (Ok(v), None) => {
                // A lone surrogate reads as U+FFFD here (Python's repr shows it as an escape).
                let (want_str, want_repr) = (lone_surrogates(s(&c["str"])), lone_surrogates(s(&c["repr"])));
                if py_str(&v) != want_str || py_repr(&v) != want_repr || v.type_name() != s(&c["type"]) {
                    bad.push(format!(
                        "{text:?}: str {:?} repr {:?} ({}), want {} {} ({})",
                        py_str(&v),
                        py_repr(&v),
                        v.type_name(),
                        c["str"],
                        c["repr"],
                        c["type"]
                    ));
                }
            }
            (Err(e), Some(msg)) => {
                if e.msg != s(msg) || e.pos as u64 != c["pos"].as_u64().unwrap() || e.to_string() != s(&c["str"]) {
                    bad.push(format!(
                        "{text:?}: {} at {} ({e}), want {msg} at {}",
                        e.msg, e.pos, c["pos"]
                    ));
                }
            }
            (Ok(v), Some(msg)) => bad.push(format!("{text:?}: read {}, want error {msg}", py_repr(&v))),
            (Err(e), None) => bad.push(format!("{text:?}: error {e}, want {}", c["repr"])),
        }
    }
    assert!(cases.len() > 500);
    assert!(bad.is_empty(), "{} of {}:\n{}", bad.len(), cases.len(), bad.join("\n"));
}

#[test]
fn lines_like_httpx() {
    let cases = fixture()["lines"].as_array().unwrap();
    for c in cases {
        let mut text = Utf8Decoder::default();
        let mut dec = LineDecoder::default();
        let mut out: Vec<String> = Vec::new();
        for chunk in c["chunks"].as_array().unwrap() {
            let t = text.decode(&bytes(chunk));
            if !t.is_empty() {
                out.extend(dec.decode(&t));
            }
        }
        let t = text.flush();
        if !t.is_empty() {
            out.extend(dec.decode(&t));
        }
        out.extend(dec.flush());
        let want: Vec<String> = c["lines"]
            .as_array()
            .unwrap()
            .iter()
            .map(|l| s(l).to_string())
            .collect();
        assert_eq!(out, want, "{}", c["chunks"]);
    }
}

struct Body(Mutex<Vec<Vec<u8>>>);

impl Transport for Body {
    fn send(&self, request: Request) -> Pin<Box<dyn Future<Output = Result<Response, HttpError>> + Send>> {
        let chunks = self.0.lock().unwrap().clone();
        Box::pin(async move {
            Ok(Response {
                status_code: 200,
                headers: Vec::new(),
                url: request.url,
                body: Box::pin(futures_util::stream::iter(chunks.into_iter().map(Ok))),
            })
        })
    }
}

#[tokio::test]
async fn sse_events_like_python() {
    let stub = Arc::new(Body(Mutex::new(Vec::new())));
    set_transport(Some(stub.clone()));
    for c in fixture()["sse"].as_array().unwrap() {
        *stub.0.lock().unwrap() = c["chunks"].as_array().unwrap().iter().map(bytes).collect();
        let events = sse_json("http://127.0.0.1:1/x", Vec::new(), json!({}), None, "");
        let got: Vec<String> = events.map(|e| py_str(&pyjson::Py::Dict(e.unwrap()))).collect().await;
        let want: Vec<String> = c["events"]
            .as_array()
            .unwrap()
            .iter()
            .map(|e| s(e).to_string())
            .collect();
        assert_eq!(got, want, "{}", c["chunks"]);
    }
    set_transport(None);
}

#[test]
fn safe_error_text_like_python() {
    for c in fixture()["safe_error_text"].as_array().unwrap() {
        let got = safe_error_text(&bytes(&c["body"]), c["limit"].as_u64().unwrap() as usize);
        assert_eq!(got, s(&c["text"]), "{} limit {}", c["body"], c["limit"]);
    }
}

#[test]
fn event_reason_like_python() {
    for c in fixture()["event_reason"].as_array().unwrap() {
        assert_eq!(
            _event_reason(&from_value(&c["event"])),
            s(&c["reason"]),
            "{}",
            c["event"]
        );
    }
}

#[test]
fn hosts_and_origins_like_httpx() {
    for c in fixture()["urls"].as_array().unwrap() {
        let url = s(&c["url"]);
        assert_eq!(http::origin(url), s(&c["origin"]), "{url}");
        assert_eq!(http::host_of(url).as_deref(), Some(s(&c["host"])), "{url}");
    }
}

#[test]
fn default_thinking_like_python() {
    for c in fixture()["default_thinking"].as_array().unwrap() {
        let got = gemini::default_thinking(s(&c["model"])).unwrap_or(Value::Null);
        assert_eq!(got, c["thinking"], "{}", c["model"]);
    }
}

fn toolset(name: &str) -> Vec<ToolSpec> {
    fixture()["toolsets"][name]
        .as_array()
        .unwrap()
        .iter()
        .map(|t| ToolSpec::new(s(&t["name"]), s(&t["description"])).with_parameters(t["parameters"].clone()))
        .collect()
}

#[test]
fn tool_call_lines_like_python() {
    for c in fixture()["tool_call_line"].as_array().unwrap() {
        let got = tool_call_line(s(&c["name"]), s(&c["arguments"]), &toolset(s(&c["tools"])));
        assert_eq!(got, s(&c["line"]), "{} {}", c["name"], c["arguments"]);
    }
}

#[test]
fn ollama_detection_like_python() {
    for c in fixture()["is_ollama"].as_array().unwrap() {
        assert_eq!(
            is_ollama(s(&c["vendor"]), s(&c["base_url"])),
            c["is_ollama"].as_bool().unwrap(),
            "{c}"
        );
    }
}

#[test]
fn unreliable_like_python() {
    let cases = fixture()["unreliable"].as_array().unwrap();
    for c in cases {
        let got: Vec<Value> = unreliable(
            s(&c["text"]),
            c["chunk"].as_u64().unwrap() as usize,
            c["seed"].as_i64().unwrap() as i128,
            c["restart_after"].as_i64(),
        )
        .into_iter()
        .map(|d| json!([d.text, d.offset, d.attempt]))
        .collect();
        assert_eq!(Value::Array(got), c["deltas"], "{c}");
    }
    assert_eq!(cases.len(), 1200);
}

#[test]
fn demo_script_fits_the_frame() {
    for c in fixture()["demo"].as_array().unwrap() {
        let frame = c["frame"]
            .as_array()
            .map(|wh| Frame::new(Vec::new(), wh[0].as_i64().unwrap(), wh[1].as_i64().unwrap(), 0.0));
        assert_eq!(fake::_demo_script(frame.as_ref()), s(&c["script"]), "{}", c["frame"]);
    }
}

fn frames(name: &str) -> Vec<Frame> {
    let f = |w, h, t| Frame::new(Vec::new(), w, h, t);
    match name {
        "none" => vec![],
        "normal" => vec![f(1280, 720, 0.0)],
        "two" => vec![f(1280, 720, 0.0), f(640, 180, 1.0)],
        "small" => vec![f(100, 50, 0.0)],
        _ => panic!("{name}"),
    }
}

#[tokio::test]
async fn fake_streams_like_python() {
    for c in fixture()["fake"].as_array().unwrap() {
        let script = match &c["script"] {
            Value::Null => None,
            Value::String(t) => Some(vec![t.clone()]),
            Value::Array(a) => Some(a.iter().map(|t| s(t).to_string()).collect()),
            _ => panic!(),
        };
        let p = FakeProvider::new(s(&c["model"]), script)
            .with_chunk(c["chunk"].as_u64().unwrap() as usize)
            .with_unreliable(
                c["unreliable_seed"].as_i64().map(i128::from),
                c["restart_after"].as_i64(),
            );
        assert_eq!(p.name(), s(&c["name"]));
        let imgs = frames(s(&c["frames"]));
        let msgs = [Message::user("go")];
        for want in c["turns"].as_array().unwrap() {
            let got: Vec<Value> = p
                .stream(&msgs, &imgs, &[], 800)
                .map(|ch| {
                    let ch = ch.unwrap();
                    match ch.as_delta() {
                        Some(d) => json!([d.text, d.offset, d.attempt]),
                        None => json!([ch.text(), null, null]),
                    }
                })
                .collect()
                .await;
            assert_eq!(&Value::Array(got), want, "{c}");
        }
        let calls: Vec<usize> = p.calls().iter().map(|k| k.images).collect();
        assert_eq!(json!(calls), c["calls"]);
    }
}

#[test]
fn fake_create_reads_its_settings_like_python() {
    let names = [
        "STARLING_FAKE_SCRIPT_FILE",
        "STARLING_FAKE_CHUNK_MS",
        "STARLING_FAKE_TTFT_MS",
        "STARLING_FAKE_UNRELIABLE",
    ];
    let dir = std::env::temp_dir().join(format!("ff-fake-create-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("script.txt");
    let ms = |v: &Value| match v {
        Value::Object(o) => match s(&o["float"]) {
            "inf" => f64::INFINITY,
            "-inf" => f64::NEG_INFINITY,
            _ => f64::NAN,
        },
        other => other.as_f64().unwrap(),
    };
    for c in fixture()["fake_create"].as_array().unwrap() {
        for n in names {
            unsafe { std::env::remove_var(n) };
        }
        let _ = std::fs::remove_file(&path);
        match &c["file"] {
            Value::Null => {}
            f => {
                if f.as_str() != Some("missing") {
                    std::fs::write(&path, bytes(f)).unwrap();
                }
                unsafe { std::env::set_var("STARLING_FAKE_SCRIPT_FILE", &path) };
            }
        }
        for (k, v) in c["env"].as_object().unwrap() {
            unsafe { std::env::set_var(k, s(v)) };
        }
        match (fake::create(s(&c["model"]), None), c.get("error")) {
            (Ok(p), None) => {
                assert_eq!(json!(p.scripts), c["scripts"], "{c}");
                let (d, f) = (ms(&c["delay_s"]), ms(&c["first_token_s"]));
                assert!(p.delay_s == d || (p.delay_s.is_nan() && d.is_nan()), "{c}");
                assert!(p.first_token_s == f || (p.first_token_s.is_nan() && f.is_nan()), "{c}");
                assert_eq!(
                    p.unreliable_seed.map(|x| x as i64),
                    c["unreliable_seed"].as_i64(),
                    "{c}"
                );
                assert_eq!(p.chunk as u64, c["chunk"].as_u64().unwrap());
            }
            (Err(e), Some(want)) => {
                assert_eq!(s(&want["type"]), "ValueError");
                assert_eq!(
                    e.replace(&path.to_string_lossy().to_string(), "<PATH>"),
                    s(&want["message"]),
                    "{c}"
                );
            }
            (got, want) => panic!("{c}: got {:?}, want {want:?}", got.err()),
        }
    }
    for n in names {
        unsafe { std::env::remove_var(n) };
    }
    let _ = std::fs::remove_dir_all(&dir);
}
