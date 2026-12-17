//! providers/gemini_computer_use.rs held to tests/fixtures/gemini_computer_use.json (docs/starling-port/recorders/
//! gemini_computer_use.py): the helpers, `action_to_lines` over every action on macOS and Windows, the request
//! bodies, and whole streams against a stub HTTP transport (requests, lines, errors, token counts, the thinking level
//! after a retry). The key is a made-up test string.

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, LazyLock, Mutex};

use starling_brain::platforms::as_brain_host;
use starling_brain::providers::base::{Frame, Message, Provider, ToolSpec};
use starling_brain::providers::gemini_computer_use::{
    self as cu, GeminiComputerUseProvider, PayloadOptions, Thinking, action_to_lines, build_payload,
};
use starling_brain::providers::http::{HttpError, Request, Response, Transport, set_transport};
use starling_brain::providers::pyjson::{self, Py};
use futures_util::StreamExt;
use serde_json::{Value, json};

static FIXTURE: LazyLock<Py> = LazyLock::new(|| {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/gemini_computer_use.json");
    untag(pyjson::loads(&std::fs::read_to_string(path).unwrap()).unwrap())
});

/// The fixture's `{"$float": "nan"}` tags back to floats.
fn untag(v: Py) -> Py {
    match v {
        Py::Dict(d) if d.len() == 1 && d.get("$float").is_some() => {
            Py::Float(match d.get("$float").unwrap().as_str().unwrap() {
                "nan" => f64::NAN,
                "inf" => f64::INFINITY,
                _ => f64::NEG_INFINITY,
            })
        }
        Py::Dict(d) => Py::Dict(pyjson::PyDict(d.0.into_iter().map(|(k, v)| (k, untag(v))).collect())),
        Py::List(l) => Py::List(l.into_iter().map(untag).collect()),
        other => other,
    }
}

fn get<'a>(v: &'a Py, k: &str) -> &'a Py {
    v.get(k).unwrap().unwrap_or_else(|| panic!("no {k}"))
}

fn list(v: &Py) -> &[Py] {
    v.as_list().unwrap()
}

fn strs(v: &Py) -> Vec<String> {
    list(v).iter().map(|x| x.as_str().unwrap().to_string()).collect()
}

fn int(v: &Py) -> i64 {
    v.as_int().unwrap()
}

fn frames() -> Vec<Frame> {
    vec![
        Frame::new(b"\xff\xd8jpeg-one".to_vec(), 640, 400, 0.0),
        Frame::new((0u8..30).collect::<Vec<u8>>(), 1512, 982, 0.0),
    ]
}

fn tools() -> Vec<ToolSpec> {
    vec![
        ToolSpec::new("lookup", "Look up")
            .with_parameters(json!({"properties": {"q": {"type": "string"}}, "required": ["q"], "type": "object"})),
        ToolSpec::new("noop", "Nothing"),
    ]
}

fn messages(kind: &str) -> Vec<Message> {
    let rows: &[(&str, &str)] = match kind {
        "su" => &[("system", "SYSTEM"), ("user", "Task: open a tab")],
        "full" => &[
            ("system", "A"),
            ("system", ""),
            ("system", "B"),
            ("user", "u1"),
            ("assistant", "a1"),
            ("user", "u2"),
        ],
        "ends_model" => &[("system", "S"), ("user", "u"), ("assistant", "a")],
        "system_only" => &[("system", "S")],
        _ => &[],
    };
    rows.iter().map(|(r, c)| Message::new(r, *c)).collect()
}

fn result(r: Result<i64, String>) -> Py {
    let mut d = pyjson::PyDict::new();
    match r {
        Ok(v) => d.insert("ok", Py::Int(v)),
        Err(m) => {
            let mut e = pyjson::PyDict::new();
            e.insert("type", Py::Str("ValueError".into()));
            e.insert("message", Py::Str(m));
            d.insert("error", Py::Dict(e));
        }
    }
    Py::Dict(d)
}

/// Py equality that treats NaN as equal to itself (for echoed inputs).
fn same(a: &Py, b: &Py) -> bool {
    pyjson::to_value(a) == pyjson::to_value(b)
}

#[test]
fn helpers_match_the_python() {
    let h = get(&FIXTURE, "helpers");
    for row in list(get(h, "quote_arg")) {
        let r = list(row);
        assert_eq!(cu::quote_arg(r[0].as_str().unwrap()), r[1].as_str().unwrap());
    }
    for row in list(get(h, "format_say")) {
        let r = list(row);
        assert_eq!(cu::format_say(r[0].as_str().unwrap()), r[1].as_str().unwrap());
    }
    for row in list(get(h, "denormalize_coord")) {
        let r = list(row);
        let got = result(cu::denormalize_coord(&r[0], int(&r[1])));
        assert!(
            same(&got, &r[2]),
            "denormalize_coord({:?}, {:?}): {got:?} vs {:?}",
            r[0],
            r[1],
            r[2]
        );
    }
    for row in list(get(h, "denormalize_magnitude")) {
        let r = list(row);
        let got = result(cu::denormalize_magnitude(&r[0], int(&r[1])));
        assert!(
            same(&got, &r[2]),
            "denormalize_magnitude({:?}, {:?}): {got:?} vs {:?}",
            r[0],
            r[1],
            r[2]
        );
    }
    let keys = get(h, "normalize_gemini_key");
    for platform in ["macos", "windows"] {
        let _host = as_brain_host(platform);
        for row in list(get(keys, platform)) {
            let r = list(row);
            let want = r[1].as_str().map(str::to_string);
            assert_eq!(
                cu::normalize_gemini_key(r[0].as_str().unwrap()),
                want,
                "{platform} {:?}",
                r[0]
            );
        }
    }
    let c = get(&FIXTURE, "constants");
    assert_eq!(get(c, "DEFAULT_MODEL").as_str(), Some(cu::DEFAULT_MODEL));
    assert_eq!(get(c, "DEFAULT_BASE_URL").as_str(), Some(cu::DEFAULT_BASE_URL));
    let aliases: Vec<(String, String)> = get(c, "aliases")
        .as_dict()
        .unwrap()
        .0
        .iter()
        .map(|(k, v)| (k.clone(), v.as_str().unwrap().to_string()))
        .collect();
    let ours: Vec<(String, String)> = cu::GEMINI_KEY_ALIASES
        .iter()
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect();
    assert_eq!(ours, aliases);
}

#[test]
fn every_action_matches_the_python() {
    let mut failures = vec![];
    let rows = list(get(&FIXTURE, "actions"));
    assert_eq!(rows.len(), 945);
    for row in rows {
        let name = get(row, "name").as_str().unwrap();
        let args = get(row, "args");
        let (w, h) = (int(get(row, "width")), int(get(row, "height")));
        for platform in ["macos", "windows"] {
            let _host = as_brain_host(platform);
            let got = action_to_lines(name, Some(args), w, h, true);
            let want = strs(get(row, platform));
            if got != want {
                failures.push(format!("{platform} {name} {args:?} {w}x{h}: {got:?} vs {want:?}"));
            }
        }
        if let Some(want) = row.get("no_confirmation_block").unwrap() {
            let _host = as_brain_host("macos");
            let got = action_to_lines(name, Some(args), w, h, false);
            if got != strs(want) {
                failures.push(format!("unblocked {name} {args:?}: {got:?} vs {want:?}"));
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
fn payloads_match_the_python() {
    let (frames, tools) = (frames(), tools());
    for row in list(get(&FIXTURE, "payloads")) {
        let o = get(row, "options");
        let mut opts = PayloadOptions::default();
        if let Some(v) = o.get("max_tokens").unwrap() {
            opts.max_tokens = int(v);
        }
        if let Some(v) = o.get("environment").unwrap() {
            opts.environment = v.as_str().unwrap().into();
        }
        if let Some(v) = o.get("excluded_predefined_functions").unwrap() {
            opts.excluded_predefined_functions = strs(v);
        }
        if let Some(Py::Bool(b)) = o.get("enable_prompt_injection_detection").unwrap() {
            opts.enable_prompt_injection_detection = Some(*b);
        }
        if let Some(v) = o.get("thinking_level").unwrap() {
            opts.thinking_level = v.as_str().map(str::to_string);
        }
        let body = build_payload(
            &messages(get(row, "messages").as_str().unwrap()),
            &frames[..int(get(row, "images")) as usize],
            &tools[..int(get(row, "tools")) as usize],
            &opts,
        );
        assert_eq!(body, *get(row, "body"), "{row:?}");
        // The bytes httpx sends: compact JSON in the same key order.
        assert_eq!(
            starling_brain::decide::structured::dumps_with(&body, false, ",", ":"),
            get(row, "body_text").as_str().unwrap()
        );
    }
}

// ----------------------------------------------------------------------------------------- streams

static SERIAL: LazyLock<tokio::sync::Mutex<()>> = LazyLock::new(|| tokio::sync::Mutex::new(()));

struct Stub {
    responses: Vec<(u16, String, Vec<u8>)>,
    seen: Mutex<Vec<Request>>,
}

impl Transport for Stub {
    fn send(&self, request: Request) -> Pin<Box<dyn Future<Output = Result<Response, HttpError>> + Send>> {
        let n = {
            let mut seen = self.seen.lock().unwrap();
            seen.push(request.clone());
            seen.len()
        };
        let (status, ctype, body) = self.responses[(n - 1).min(self.responses.len() - 1)].clone();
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

#[tokio::test]
async fn streams_match_the_python() {
    let _serial = SERIAL.lock().await;
    let (frames, tools) = (frames(), tools());
    let mut failures = vec![];
    for (i, row) in list(get(&FIXTURE, "streams")).iter().enumerate() {
        let case = get(row, "case");
        let opt = |k: &str| case.get(k).unwrap();
        let responses = list(get(row, "responses"))
            .iter()
            .map(|r| {
                let ctype = r
                    .get("ctype")
                    .unwrap()
                    .and_then(Py::as_str)
                    .unwrap_or("text/event-stream");
                (
                    int(get(r, "status")) as u16,
                    ctype.to_string(),
                    get(r, "body").as_str().unwrap().as_bytes().to_vec(),
                )
            })
            .collect();
        let stub = Arc::new(Stub {
            responses,
            seen: Mutex::new(vec![]),
        });
        set_transport(Some(stub.clone()));
        let key = match opt("key") {
            Some(Py::None) => None,
            Some(Py::Str(s)) => Some(s.clone()),
            _ => Some("test-gemini-key-0001".to_string()),
        };
        let model = opt("model").and_then(Py::as_str).unwrap_or(cu::DEFAULT_MODEL);
        let base = opt("base_url").and_then(Py::as_str).unwrap_or(cu::DEFAULT_BASE_URL);
        let thinking = match opt("thinking") {
            Some(Py::None) => Thinking::Level(None),
            Some(Py::Str(s)) => Thinking::Level(Some(s.clone())),
            _ => Thinking::Auto,
        };
        let mut p = GeminiComputerUseProvider::with_options(model, key, base, thinking);
        if opt("no_block").is_some_and(Py::truthy) {
            p.require_confirmation_blocks = false;
        }
        let info = get(row, "provider");
        let lvl = |v: Option<String>| v.map_or(Py::None, Py::Str);
        let got_info = [
            ("name", Py::Str(p.name())),
            ("model", Py::Str(p.model.clone())),
            ("base_url", Py::Str(p.base_url.clone())),
            ("thinking_level", lvl(p.thinking_level())),
        ];
        for (k, v) in got_info {
            if *get(info, k) != v {
                failures.push(format!("stream {i} {k}: {v:?} vs {:?}", get(info, k)));
            }
        }
        let msgs = messages(opt("messages").and_then(Py::as_str).unwrap_or("su"));
        let images = &frames[..opt("images").map_or(0, int) as usize];
        let tl = &tools[..opt("tools").map_or(0, int) as usize];
        for (t, want) in list(get(row, "turns")).iter().enumerate() {
            let mut yielded = vec![];
            let mut error = Py::None;
            {
                let mut s = p.stream(&msgs, images, tl, 800);
                while let Some(c) = s.next().await {
                    match c {
                        Ok(c) => yielded.push(c.into_text()),
                        Err(e) => {
                            let mut d = pyjson::PyDict::new();
                            d.insert("type", Py::Str(e.type_name().into()));
                            d.insert("message", Py::Str(e.message()));
                            error = Py::Dict(d);
                            break;
                        }
                    }
                }
            }
            let timing = p.timing().unwrap();
            let tok = |v: Option<i64>| v.map_or(Py::None, Py::Int);
            let got = [
                ("yielded", Py::List(yielded.into_iter().map(Py::Str).collect())),
                ("error", error),
                ("input_tokens", tok(timing.input_tokens)),
                ("output_tokens", tok(timing.output_tokens)),
                ("done", Py::Bool(timing.done_at.is_some())),
                ("thinking_level_after", lvl(p.thinking_level())),
            ];
            for (k, v) in got {
                if *get(want, k) != v {
                    failures.push(format!(
                        "stream {i} turn {t} {k}:\n   got {v:?}\n  want {:?}",
                        get(want, k)
                    ));
                }
            }
        }
        let seen = stub.seen.lock().unwrap().clone();
        let want = list(get(row, "requests"));
        if seen.len() != want.len() {
            failures.push(format!("stream {i}: {} requests vs {}", seen.len(), want.len()));
        }
        for (r, w) in seen.iter().zip(want) {
            if r.url != get(w, "url").as_str().unwrap() {
                failures.push(format!("stream {i} url {} vs {:?}", r.url, get(w, "url")));
            }
            for h in ["x-goog-api-key", "content-type"] {
                if r.header(h) != get(get(w, "headers"), h).as_str() {
                    failures.push(format!("stream {i} header {h}: {:?}", r.header(h)));
                }
            }
            let body: Value = serde_json::from_slice(&r.body).unwrap();
            if body != pyjson::to_value(get(w, "body")) {
                failures.push(format!("stream {i} body:\n   got {body}\n  want {:?}", get(w, "body")));
            }
        }
    }
    set_transport(None);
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
    let p = starling_brain::providers::get_provider("gemini-computer-use:gemini-4-neon", Some(&cfg)).unwrap();
    assert_eq!(p.name(), "gemini-computer-use:gemini-4-neon");
    assert_eq!(p.coordinate_space().as_deref(), Some("pixels"));
    assert!(p.supports_images() && !p.supports_audio_in());
}
