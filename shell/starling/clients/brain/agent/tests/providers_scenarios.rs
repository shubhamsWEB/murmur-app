//! Starling's (MIT) model adapters held to the Python: tests/fixtures/providers_scenarios.json is recorded from the
//! Python by docs/starling-port/recorders/providers_scenarios.py. Each scenario builds a provider from a spec, an
//! environment and a config, runs its turns against a stub transport that hands back the recorded replies, and must
//! send the same requests (method, URL, headers, JSON body), yield the same chunks, fail with the same error and set
//! the same timing marks as the Python did.
//!
//! One test function: the scenarios set and clear environment variables, so they run one after another.

use std::collections::BTreeMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};

use base64::Engine;
use starling_brain::config::{Config, DEFAULT_BASE_URLS, DEFAULT_KEY_ENVS};
use starling_brain::providers::base::{Frame, Message, StreamTiming, ToolSpec, set_key_lookup};
use starling_brain::providers::http::{HttpError, HttpErrorKind, Request, Response, Transport, set_transport};
use starling_brain::providers::openai_compatible::OpenAICompatibleProvider;
use starling_brain::providers::{Built, build};
use futures_util::StreamExt;
use serde_json::{Map, Value, json};

fn fixture() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/providers_scenarios.json");
    serde_json::from_str(&std::fs::read_to_string(path).expect("providers_scenarios.json")).unwrap()
}

/// Replies in order, the last one repeating; every request kept.
struct Stub {
    replies: Vec<Value>,
    seen: Mutex<Vec<Request>>,
}

fn chunk_bytes(c: &Value) -> Vec<u8> {
    match c {
        Value::String(s) => s.as_bytes().to_vec(),
        other => base64::engine::general_purpose::STANDARD
            .decode(other["b64"].as_str().unwrap())
            .unwrap(),
    }
}

impl Transport for Stub {
    fn send(&self, request: Request) -> Pin<Box<dyn Future<Output = Result<Response, HttpError>> + Send>> {
        let url = request.url.clone();
        let n = {
            let mut seen = self.seen.lock().unwrap();
            seen.push(request);
            seen.len()
        };
        let spec = self.replies[(n - 1).min(self.replies.len() - 1)].clone();
        Box::pin(async move {
            if let Some(kind) = spec.get("raise") {
                let kind = HttpErrorKind::from_name(kind.as_str().unwrap()).unwrap();
                return Err(HttpError::new(kind, spec["message"].as_str().unwrap_or(""), &url));
            }
            let chunks: Vec<Result<Vec<u8>, HttpError>> = spec["chunks"]
                .as_array()
                .unwrap()
                .iter()
                .map(|c| Ok(chunk_bytes(c)))
                .collect();
            let headers = spec["headers"]
                .as_object()
                .map(|h| {
                    h.iter()
                        .map(|(k, v)| (k.clone(), v.as_str().unwrap().to_string()))
                        .collect()
                })
                .unwrap_or_default();
            Ok(Response {
                status_code: spec["status"].as_u64().unwrap() as u16,
                headers,
                url,
                body: Box::pin(futures_util::stream::iter(chunks)),
            })
        })
    }
}

/// The Python's vendor names, as its "known: ..." list.
fn python_known() -> String {
    let mut names: Vec<&str> = starling_brain::providers::VENDORS.iter().map(|(v, _)| *v).collect();
    names.sort_unstable();
    names.join(", ")
}

/// The same with Murmur's vendors.
fn murmur_known() -> String {
    starling_brain::providers::known_vendors().join(", ")
}

/// Every environment variable a scenario may set (the recorder clears the same).
fn env_names(keys: &Map<String, Value>) -> Vec<String> {
    let mut names: Vec<String> = keys.keys().cloned().collect();
    for (_, envs) in DEFAULT_KEY_ENVS {
        names.extend(envs.iter().map(|s| s.to_string()));
    }
    for (vendor, _) in DEFAULT_BASE_URLS
        .iter()
        .copied()
        .chain([("murmur-cloud", ""), ("x", "")])
    {
        names.push(format!("STARLING_{}_BASE_URL", vendor.to_uppercase().replace('-', "_")));
    }
    for n in [
        "STARLING_ALLOW_CLEARTEXT_BASE_URL",
        "STARLING_FAKE_SCRIPT_FILE",
        "STARLING_FAKE_UNRELIABLE",
        "STARLING_FAKE_CHUNK_MS",
        "STARLING_FAKE_TTFT_MS",
        "HTTP_PROXY",
        "HTTPS_PROXY",
        "ALL_PROXY",
        "http_proxy",
        "https_proxy",
        "all_proxy",
        "NO_PROXY",
        "no_proxy",
    ] {
        names.push(n.to_string());
    }
    names
}

struct Keys(Vec<(String, String)>);

impl Keys {
    /// "<KEY:ENV>" -> the key's value.
    fn fill(&self, s: &str) -> String {
        let mut s = s.to_string();
        for (name, value) in &self.0 {
            s = s.replace(&format!("<KEY:{name}>"), value);
        }
        s
    }

    /// A key's value -> "<KEY:ENV>", longest first (as the recorder scrubs).
    fn scrub(&self, s: &str) -> String {
        let mut pairs = self.0.clone();
        pairs.sort_by_key(|(_, v)| std::cmp::Reverse(v.len()));
        let mut s = s.to_string();
        for (name, value) in pairs {
            if std::env::var(&name).ok().as_deref() == Some(value.as_str()) {
                s = s.replace(&value, &format!("<KEY:{name}>"));
            }
        }
        s
    }
}

fn frame(f: &Value) -> Frame {
    let jpeg = base64::engine::general_purpose::STANDARD
        .decode(f["jpeg_b64"].as_str().unwrap())
        .unwrap();
    Frame::new(
        jpeg,
        f["width"].as_i64().unwrap(),
        f["height"].as_i64().unwrap(),
        f["t"].as_f64().unwrap(),
    )
    .with_seq(f["seq"].as_i64().unwrap())
}

fn timing_json(t: Option<StreamTiming>) -> Value {
    match t {
        None => Value::Null,
        Some(t) => json!({
            "headers": t.headers_at.is_some(),
            "first_token": t.first_token_at.is_some(),
            "done": t.done_at.is_some(),
            "input_tokens": t.input_tokens,
            "output_tokens": t.output_tokens,
        }),
    }
}

/// The Python's token count as this port keeps it: an int, else None.
fn want_timing(t: &Value) -> Value {
    if t.is_null() {
        return Value::Null;
    }
    let mut t = t.clone();
    for k in ["input_tokens", "output_tokens"] {
        if !t[k].is_i64() {
            t[k] = Value::Null;
        }
    }
    t
}

fn info(b: &Built) -> Value {
    let p = b.as_provider();
    let mut o = json!({
        "class": b.class_name(),
        "name": p.name(),
        "supports_images": p.supports_images(),
        "supports_audio_in": p.supports_audio_in(),
        "coordinate_space": p.coordinate_space(),
    });
    let (model, base_url, key) = match b {
        Built::Anthropic(a) => (a.model.clone(), Some(a.base_url.clone()), a.has_key()),
        Built::Gemini(g) => {
            o["thinking"] = g.thinking().unwrap_or(Value::Null);
            (g.model.clone(), Some(g.base_url.clone()), g.has_key())
        }
        Built::OpenAIResponses(r) => (r.model.clone(), Some(r.base_url.clone()), r.api_key.is_some()),
        Built::OpenAICompatible(c) => {
            o["vendor"] = json!(c.vendor);
            o["think_off"] = json!(c.think_off);
            o["reasoning_effort"] = json!(c.reasoning_effort);
            (c.model.clone(), Some(c.base_url.clone()), c.has_key())
        }
        Built::OpenRouter(p) => compat(&mut o, p),
        Built::DeepSeek(p) => compat(&mut o, p),
        Built::Vercel(p) => compat(&mut o, p),
        Built::Fake(f) => (f.model.clone(), None, false),
        Built::ChatGPT(c) => (c.model.clone(), None, false),
        Built::Sarvam(p) => compat(&mut o, p),
        Built::OpenAIRealtime(r) => (r.model.clone(), Some(r.base_url.clone()), r.api_key.is_some()),
        Built::GeminiComputerUse(g) => (g.model.clone(), Some(g.base_url.clone()), g.has_key()),
        Built::GeminiLive(g) => (g.model.clone(), Some(g.base_url.clone()), g.has_key()),
    };
    o["model"] = json!(model);
    if let Some(u) = base_url {
        o["base_url"] = json!(u);
    }
    o["key"] = json!(key);
    o
}

fn compat(o: &mut Value, c: &OpenAICompatibleProvider) -> (String, Option<String>, bool) {
    o["vendor"] = json!(c.vendor);
    o["think_off"] = json!(c.think_off);
    o["reasoning_effort"] = json!(c.reasoning_effort);
    (c.model.clone(), Some(c.base_url.clone()), c.has_key())
}

fn want_info(p: &Value) -> Value {
    let mut o = json!({
        "class": p["class"],
        "name": p["name"],
        "supports_images": p["supports_images"],
        "supports_audio_in": p["supports_audio_in"],
        "coordinate_space": p["coordinate_space"],
        "model": p["model"],
        "key": !p["key"].is_null(),
    });
    for k in ["base_url", "vendor", "think_off", "reasoning_effort", "thinking"] {
        if let Some(v) = p.get(k) {
            o[k] = v.clone();
        }
    }
    o
}

fn want_headers(h: &Value, transport: &[String], keys: &Keys) -> BTreeMap<String, String> {
    h.as_object()
        .unwrap()
        .iter()
        .filter(|(k, v)| {
            !transport.contains(k) && !(k.as_str() == "user-agent" && v.as_str().unwrap().starts_with("python-httpx"))
        })
        .map(|(k, v)| (k.clone(), keys.fill(v.as_str().unwrap())))
        .collect()
}

fn got_headers(r: &Request) -> BTreeMap<String, String> {
    r.headers.iter().map(|(k, v)| (k.to_lowercase(), v.clone())).collect()
}

#[test]
fn every_scenario_matches_the_python() {
    let fx = fixture();
    let keys_map = fx["keys"].as_object().unwrap();
    let keys = Keys(
        keys_map
            .iter()
            .map(|(k, v)| (k.clone(), v.as_str().unwrap().to_string()))
            .collect(),
    );
    let names = env_names(keys_map);
    // The process environment as it was, put back at the end.
    let saved: Vec<(String, Option<String>)> = names.iter().map(|n| (n.clone(), std::env::var(n).ok())).collect();
    let frames: BTreeMap<String, Frame> = fx["frames"]
        .as_object()
        .unwrap()
        .iter()
        .map(|(k, v)| (k.clone(), frame(v)))
        .collect();
    let messages: BTreeMap<String, Vec<Message>> = fx["messages"]
        .as_object()
        .unwrap()
        .iter()
        .map(|(k, v)| {
            let ms = v
                .as_array()
                .unwrap()
                .iter()
                .map(|m| Message::new(m[0].as_str().unwrap(), m[1].as_str().unwrap()))
                .collect();
            (k.clone(), ms)
        })
        .collect();
    let tools: BTreeMap<String, Vec<ToolSpec>> = fx["tools"]
        .as_object()
        .unwrap()
        .iter()
        .map(|(k, v)| {
            let ts = v
                .as_array()
                .unwrap()
                .iter()
                .map(|t| {
                    ToolSpec::new(t["name"].as_str().unwrap(), t["description"].as_str().unwrap())
                        .with_parameters(t["parameters"].clone())
                })
                .collect();
            (k.clone(), ts)
        })
        .collect();
    let transport_headers: Vec<String> = fx["transport_headers"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| v.as_str().unwrap().to_string())
        .collect();
    set_key_lookup(None);
    let mut failures: Vec<String> = Vec::new();
    let mut count = 0;
    for sc in fx["scenarios"].as_array().unwrap() {
        count += 1;
        let id = sc["id"].as_str().unwrap();
        for n in &names {
            unsafe { std::env::remove_var(n) };
        }
        for (k, v) in sc["env"].as_object().unwrap() {
            unsafe { std::env::set_var(k, keys.fill(v.as_str().unwrap())) };
        }
        let mut cfg = Config::default();
        if let Some(c) = sc.get("config").and_then(Value::as_object) {
            if let Some(r) = c.get("reasoning_effort") {
                cfg.reasoning_effort = r.as_str().unwrap().to_string();
            }
            if let Some(o) = c.get("ollama") {
                cfg.ollama = o.as_object().unwrap().clone();
            }
            if let Some(b) = c.get("base_urls") {
                for (k, v) in b.as_object().unwrap() {
                    cfg.base_urls.insert(k.clone(), v.as_str().unwrap().to_string());
                }
            }
            if let Some(k) = c.get("keys") {
                for (vendor, env) in k.as_object().unwrap() {
                    cfg.set_key_env(vendor, env.as_str().unwrap());
                }
            }
        }
        let stub = Arc::new(Stub {
            replies: sc["responses"].as_array().unwrap().clone(),
            seen: Mutex::new(Vec::new()),
        });
        set_transport(Some(stub.clone()));
        let expect = &sc["expect"];
        let built = build(sc["spec"].as_str().unwrap(), Some(&cfg));
        let mut fail = |what: &str, got: String, want: String| {
            failures.push(format!("{id}: {what}\n   got: {got}\n  want: {want}"));
        };
        let built = match (built, expect.get("create_error")) {
            (Err(e), Some(want)) => {
                // The registry also knows Murmur's vendors (sarvam, murmur-cloud).
                let got = json!({"type": "ValueError", "message": e.replace(&murmur_known(), &python_known())});
                if &got != want {
                    fail("create error", got.to_string(), want.to_string());
                }
                continue;
            }
            (Err(e), None) => {
                fail("create", e, "a provider".into());
                continue;
            }
            (Ok(_), Some(want)) => {
                fail("create", "a provider".into(), want.to_string());
                continue;
            }
            (Ok(b), None) => b,
        };
        if info(&built) != want_info(&expect["provider"]) {
            fail(
                "provider",
                info(&built).to_string(),
                want_info(&expect["provider"]).to_string(),
            );
        }
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        for (i, turn) in sc["turns"].as_array().unwrap().iter().enumerate() {
            let msgs = &messages[turn.get("messages").and_then(Value::as_str).unwrap_or("su")];
            let imgs: Vec<Frame> = turn
                .get("images")
                .and_then(Value::as_array)
                .map(|a| a.iter().map(|f| frames[f.as_str().unwrap()].clone()).collect())
                .unwrap_or_default();
            let tls = &tools[turn.get("tools").and_then(Value::as_str).unwrap_or("none")];
            let max_tokens = turn.get("max_tokens").and_then(Value::as_i64).unwrap_or(800);
            let p = built.as_provider();
            let (chunks, error) = rt.block_on(async {
                let mut chunks: Vec<String> = Vec::new();
                let mut error = Value::Null;
                let mut s = p.stream(msgs, &imgs, tls, max_tokens);
                while let Some(item) = s.next().await {
                    match item {
                        Ok(c) => chunks.push(c.text().to_string()),
                        Err(e) => {
                            error = json!({"type": e.type_name(), "message": keys.scrub(&e.message())});
                            break;
                        }
                    }
                }
                (chunks, error)
            });
            let want = &expect["turns"][i];
            let want_chunks: Vec<String> = want["chunks"]
                .as_array()
                .unwrap()
                .iter()
                .map(|c| c.as_str().unwrap().to_string())
                .collect();
            if chunks != want_chunks {
                fail(
                    &format!("turn {i} chunks"),
                    format!("{chunks:?}"),
                    format!("{want_chunks:?}"),
                );
            }
            if error != want["error"] {
                fail(&format!("turn {i} error"), error.to_string(), want["error"].to_string());
            }
            let t = timing_json(p.timing());
            if t != want_timing(&want["timing"]) {
                fail(
                    &format!("turn {i} timing"),
                    t.to_string(),
                    want_timing(&want["timing"]).to_string(),
                );
            }
        }
        let seen = stub.seen.lock().unwrap().clone();
        let want_reqs = expect["requests"].as_array().unwrap();
        if seen.len() != want_reqs.len() {
            fail("request count", seen.len().to_string(), want_reqs.len().to_string());
        }
        for (r, w) in seen.iter().zip(want_reqs) {
            if r.method != w["method"] {
                fail("method", r.method.clone(), w["method"].to_string());
            }
            let want_url = keys.fill(w["url"].as_str().unwrap());
            let got_url = reqwest::Url::parse(&r.url)
                .map(|u| u.to_string())
                .unwrap_or(r.url.clone());
            if got_url != want_url {
                fail("url", got_url, want_url);
            }
            let (gh, wh) = (got_headers(r), want_headers(&w["headers"], &transport_headers, &keys));
            if gh != wh {
                fail("headers", format!("{gh:?}"), format!("{wh:?}"));
            }
            let body: Value = if r.body.is_empty() {
                Value::Null
            } else {
                serde_json::from_slice(&r.body).unwrap()
            };
            let want_body: Value = serde_json::from_str(&keys.fill(&w["body"].to_string())).unwrap();
            if body != want_body {
                fail("body", body.to_string(), want_body.to_string());
            }
        }
        if let (Built::Gemini(g), Some(after)) = (&built, expect.get("after")) {
            let got = g.thinking().unwrap_or(Value::Null);
            if got != after["thinking"] {
                fail("thinking after", got.to_string(), after["thinking"].to_string());
            }
        }
    }
    set_transport(None);
    for (n, v) in &saved {
        match v {
            Some(v) => unsafe { std::env::set_var(n, v) },
            None => unsafe { std::env::remove_var(n) },
        }
    }
    assert!(count > 900, "{count} scenarios");
    assert!(
        failures.is_empty(),
        "{} of {count} scenarios differ:\n{}",
        failures.len(),
        failures[..failures.len().min(40)].join("\n")
    );
}
