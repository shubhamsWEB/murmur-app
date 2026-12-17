//! Port of Starling's (MIT) decide/structured.py, jev.py, nemotron.py, openai_decisions.py, fake.py and the registry,
//! held to the Python: tests/fixtures/decide_network.json is recorded from the Python by
//! docs/starling-port/recorders/decide_network.py. Every request a decider sends goes to a stub transport (nothing
//! leaves the process) and is compared with the one the Python sent; every reply is read as the Python read it, to the
//! same answers or the same exception. Then the Python tests about the deciders (test_decide_malformed.py,
//! test_openai_adapters.py and test_nemotron_decider.py: their decider parts), ported.
//!
//! The tests share the HTTP transport and the environment, so the ones that use them hold one lock.
#![allow(clippy::await_holding_lock)]

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, LazyLock, Mutex, MutexGuard};
use std::time::Instant;

use base64::Engine;
use starling_brain::config::{Config, Env};
use starling_brain::decide::base::{Answer, DecideError, Decider, Frame, Question};
use starling_brain::decide::fake::{self, FakeDecider};
use starling_brain::decide::jev::{self, JevDecider};
use starling_brain::decide::nemotron::{self, MODEL, NemotronDecider};
use starling_brain::decide::openai_decisions::{self, OpenAIDecisions};
use starling_brain::decide::structured::{self, StructuredDecider};
use starling_brain::decide::{get_decider, local};
use starling_brain::providers::base::{Provider, StreamChunk, StreamError, TextStream, ToolSpec};
use starling_brain::providers::http::{HttpError, HttpErrorKind, Request, Response, Transport, set_transport};
use starling_brain::providers::pyjson::{self, Py, PyDict};
use starling_brain::types::Message;
use serde_json::Value;

static FIXTURE: LazyLock<Py> = LazyLock::new(|| {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/decide_network.json");
    pyjson::loads(&std::fs::read_to_string(path).expect("decide_network.json")).unwrap()
});

static NONE: Py = Py::None;

fn lock() -> MutexGuard<'static, ()> {
    static LOCK: Mutex<()> = Mutex::new(());
    LOCK.lock().unwrap_or_else(|e| e.into_inner())
}

fn get<'a>(v: &'a Py, key: &str) -> &'a Py {
    v.as_dict().and_then(|d| d.get(key)).unwrap_or(&NONE)
}

fn list(v: &Py) -> &[Py] {
    v.as_list().unwrap_or(&[])
}

fn s(v: &Py) -> &str {
    v.as_str().unwrap_or_else(|| panic!("not a str: {v:?}"))
}

fn f(v: &Py) -> Option<f64> {
    match v {
        Py::Int(i) => Some(*i as f64),
        Py::Float(x) => Some(*x),
        Py::None => None,
        other => panic!("not a number: {other:?}"),
    }
}

fn question(v: &Py) -> Question {
    Question {
        name: s(get(v, "name")).into(),
        kind: s(get(v, "kind")).into(),
        instructions: s(get(v, "instructions")).into(),
        options: get(v, "options")
            .as_list()
            .map(|o| o.iter().map(|x| s(x).to_string()).collect()),
        levels: get(v, "levels").as_int(),
    }
}

fn questions(v: &Py) -> Vec<Question> {
    match v {
        Py::Str(name) => list(get(get(&FIXTURE, "question_sets"), name))
            .iter()
            .map(question)
            .collect(),
        other => list(other).iter().map(question).collect(),
    }
}

fn answer(v: &Py) -> Answer {
    Answer {
        name: s(get(v, "name")).into(),
        kind: s(get(v, "kind")).into(),
        probability: f(get(v, "probability")),
        choice: get(v, "choice").as_str().map(Into::into),
        probabilities: get(v, "probabilities").as_list().map(|p| {
            p.iter()
                .map(|kv| (s(&list(kv)[0]).to_string(), f(&list(kv)[1]).unwrap()))
                .collect()
        }),
        score: f(get(v, "score")),
        latency_ms: 0.0,
        backend: s(get(v, "backend")).into(),
        confidence: f(get(v, "confidence")),
    }
}

fn frames() -> Vec<Frame> {
    list(get(&FIXTURE, "frames"))
        .iter()
        .map(|fr| {
            let jpeg = base64::engine::general_purpose::STANDARD
                .decode(s(get(fr, "jpeg_b64")))
                .unwrap();
            Frame::new(
                jpeg,
                get(fr, "width").as_int().unwrap(),
                get(fr, "height").as_int().unwrap(),
                f(get(fr, "t")).unwrap(),
            )
        })
        .collect()
}

/// The recorded outcome against ours: the same answers (latency aside) or the same exception.
fn check_outcome(case: &Py, got: &Result<Vec<Answer>, DecideError>, label: &str) {
    match (get(case, "answers"), got) {
        (Py::List(want), Ok(got)) => {
            let got: Vec<Answer> = got.iter().cloned().map(|a| Answer { latency_ms: 0.0, ..a }).collect();
            let want: Vec<Answer> = want.iter().map(answer).collect();
            assert_eq!(got, want, "{label}");
        }
        (Py::None, Err(e)) => {
            let want = get(case, "error");
            assert_eq!(e.type_name(), s(get(want, "type")), "{label}: {e:?}");
            assert_eq!(e.message(), s(get(want, "message")), "{label}");
            assert_eq!(Py::Bool(e.is_malformed()), *get(want, "malformed"), "{label}");
            assert_eq!(Py::Bool(e.is_value_error()), *get(want, "value_error"), "{label}");
        }
        (want, got) => panic!("{label}: Python {want:?}, port {got:?}"),
    }
}

fn label(case: &Py) -> String {
    let t = structured::dumps(case);
    t.chars().take(300).collect()
}

// ---------------------------------------------------------------- validate, levels, number, answers, rows

#[test]
fn validate_as_in_python() {
    for case in list(get(&FIXTURE, "validate")) {
        let qs = questions(get(case, "questions"));
        let got = structured::validate(&qs).err().map(|e| e.message().to_string());
        assert_eq!(got.as_deref(), get(case, "error").as_str(), "{}", label(case));
    }
}

#[test]
fn levels_as_in_python() {
    for case in list(get(&FIXTURE, "levels")) {
        let q = Question {
            levels: get(case, "levels").as_int(),
            ..Question::new("x", "score", "?")
        };
        let want: Vec<&str> = list(get(case, "labels")).iter().map(s).collect();
        assert_eq!(structured::levels(&q), want);
    }
}

/// A fixture value: JSON, with non-finite floats and big ints spelled out.
fn value(v: &Py) -> Py {
    match v {
        Py::Dict(d) if d.contains_key("$float") => Py::Float(match s(d.get("$float").unwrap()) {
            "nan" => f64::NAN,
            "inf" => f64::INFINITY,
            _ => f64::NEG_INFINITY,
        }),
        Py::Dict(d) if d.contains_key("$int") => Py::BigInt(s(d.get("$int").unwrap()).to_string()),
        other => other.clone(),
    }
}

#[test]
fn number_as_in_python() {
    for case in list(get(&FIXTURE, "number")) {
        let got = structured::number(&value(get(case, "value")), get(case, "max").as_int().unwrap());
        match got {
            Ok(x) => {
                let want = f(get(case, "result")).unwrap_or_else(|| panic!("{}", label(case)));
                assert!(
                    x == want && x.is_sign_negative() == want.is_sign_negative(),
                    "{}",
                    label(case)
                );
            }
            Err(e) => assert_eq!(e.message(), s(get(case, "error")), "{}", label(case)),
        }
    }
}

#[test]
fn answers_as_in_python() {
    for case in list(get(&FIXTURE, "answers")) {
        let qs = questions(get(case, "questions"));
        let got = structured::answers(&qs, get(case, "rows"), "fixture", Instant::now());
        check_outcome(case, &got, &label(case));
    }
}

#[test]
fn rows_as_in_python() {
    for case in list(get(&FIXTURE, "rows")) {
        match structured::rows(s(get(case, "raw"))) {
            // repr, so NaN equals NaN
            Ok(rows) => assert_eq!(
                pyjson::py_repr(&rows),
                pyjson::py_repr(get(case, "rows")),
                "{}",
                label(case)
            ),
            Err(e) => assert_eq!(e.message(), s(get(case, "error")), "{}", label(case)),
        }
    }
}

#[test]
fn system_one_as_in_python() {
    let so = get(&FIXTURE, "systemone");
    for case in list(get(so, "questions")) {
        let qs = questions(get(case, "questions"));
        assert_eq!(
            Py::Dict(jev::systemone_questions(&qs)),
            *get(case, "table"),
            "{}",
            label(case)
        );
    }
    for case in list(get(so, "answers")) {
        let qs = questions(get(case, "questions"));
        let got = jev::systemone_answers(&qs, get(case, "reply"), "fixture", Instant::now());
        check_outcome(case, &got, &label(case));
    }
}

#[test]
fn decisions_questions_as_in_python() {
    for case in list(get(&FIXTURE, "decisions_questions")) {
        let qs = questions(get(case, "questions"));
        let got: Vec<Py> = qs.iter().map(|q| Py::Dict(openai_decisions::question(q))).collect();
        assert_eq!(Py::List(got), *get(case, "items"), "{}", label(case));
    }
}

// ---------------------------------------------------------------- StructuredDecider

/// A provider that replies with scripted chunks (and can fail after them), keeping what it was asked.
struct Script {
    chunks: Vec<String>,
    fail: Option<String>,
    seen: Mutex<Option<(Vec<Message>, usize, i64)>>,
}

impl Script {
    fn new(chunks: Vec<String>, fail: Option<String>) -> Arc<Script> {
        Arc::new(Script {
            chunks,
            fail,
            seen: Mutex::new(None),
        })
    }
}

impl Provider for Script {
    fn name(&self) -> String {
        "script:model".into()
    }

    fn supports_images(&self) -> bool {
        true
    }

    fn supports_audio_in(&self) -> bool {
        false
    }

    fn stream<'a>(
        &'a self,
        messages: &'a [Message],
        images: &'a [Frame],
        _tools: &'a [ToolSpec],
        max_tokens: i64,
    ) -> TextStream<'a> {
        *self.seen.lock().unwrap() = Some((messages.to_vec(), images.len(), max_tokens));
        let mut items: Vec<Result<StreamChunk, StreamError>> =
            self.chunks.iter().map(|c| Ok(StreamChunk::Text(c.clone()))).collect();
        if let Some(fail) = &self.fail {
            items.push(Err(StreamError::provider(fail)));
        }
        Box::pin(futures_util::stream::iter(items))
    }
}

fn state(v: &Py) -> Option<Value> {
    match v {
        Py::None => None,
        other => Some(pyjson::to_value(other)),
    }
}

#[tokio::test]
async fn structured_decider_as_in_python() {
    let images = frames();
    for case in list(get(&FIXTURE, "structured")) {
        let chunks: Vec<String> = list(get(case, "chunks")).iter().map(|c| s(c).to_string()).collect();
        let script = Script::new(chunks, get(case, "fail").as_str().map(Into::into));
        let decider = StructuredDecider::new(script.clone());
        assert_eq!(decider.name, "structured:script:model");
        let qs = questions(get(case, "questions"));
        let st = state(get(case, "state"));
        let n = get(case, "images").as_int().unwrap() as usize;
        let got = decider
            .decide(&qs, s(get(case, "text")), &images[..n], st.as_ref())
            .await;
        check_outcome(case, &got, &label(case));
        let seen = get(case, "seen");
        match script.seen.lock().unwrap().clone() {
            None => assert!(seen.as_dict().is_none_or(|d| d.is_empty()), "{}", label(case)),
            Some((messages, n_images, max_tokens)) => {
                let want: Vec<(String, String)> = list(get(seen, "messages"))
                    .iter()
                    .map(|m| (s(&list(m)[0]).to_string(), s(&list(m)[1]).to_string()))
                    .collect();
                let got: Vec<(String, String)> = messages.into_iter().map(|m| (m.role, m.content)).collect();
                assert_eq!(got, want, "{}", label(case));
                assert_eq!(n_images as i64, get(seen, "images").as_int().unwrap());
                assert_eq!(max_tokens, get(seen, "max_tokens").as_int().unwrap());
            }
        }
    }
}

#[test]
fn the_prompt_is_the_pythons() {
    assert_eq!(structured::PROMPT, s(get(&FIXTURE, "prompt")));
}

// ---------------------------------------------------------------- the HTTP deciders against a stub transport

/// A transport that answers every request with one scripted reply and keeps the requests.
struct Stub {
    reply: Py,
    seen: Mutex<Vec<Request>>,
}

impl Transport for Stub {
    fn send(&self, request: Request) -> Pin<Box<dyn Future<Output = Result<Response, HttpError>> + Send>> {
        self.seen.lock().unwrap().push(request.clone());
        let reply = self.reply.clone();
        Box::pin(async move {
            if let Some(name) = get(&reply, "raise").as_str() {
                let kind = HttpErrorKind::from_name(name).unwrap();
                return Err(HttpError::new(kind, "transport failed", &request.url));
            }
            let body = base64::engine::general_purpose::STANDARD
                .decode(s(get(&reply, "body_b64")))
                .unwrap();
            let headers = get(&reply, "headers")
                .as_dict()
                .map(|d| d.0.iter().map(|(k, v)| (k.clone(), s(v).to_string())).collect())
                .unwrap_or_default();
            Ok(Response {
                status_code: get(&reply, "status").as_int().unwrap() as u16,
                headers,
                url: request.url,
                body: Box::pin(futures_util::stream::iter([Ok(body)])),
            })
        })
    }
}

fn http_decider(name: &str) -> Box<dyn Decider> {
    match name {
        "jev" => Box::new(JevDecider::new(
            "jev-latest",
            Some("test".into()),
            "https://api.typesafe.ai/v1",
            false,
        )),
        "jev-openrouter" => Box::new(JevDecider::new(
            "typesafe/jev-1.14",
            Some("or-test".into()),
            "https://openrouter.ai/api/v1/",
            true,
        )),
        "nemotron" => Box::new(NemotronDecider::default()),
        "nemotron-custom" => Box::new(NemotronDecider::new("my/model", "http://127.0.0.1:18004/v1//")),
        "openai" => Box::new(OpenAIDecisions::new(Some("test".into()), "https://api.openai.com/v1")),
        "jev-nokey" => Box::new(JevDecider {
            env: Some(Env::empty()),
            ..JevDecider::new("jev-latest", None, "https://api.typesafe.ai/v1", false)
        }),
        "jev-openrouter-nokey" => Box::new(JevDecider {
            env: Some(Env::empty()),
            ..JevDecider::new("jev-latest", None, "https://api.typesafe.ai/v1", true)
        }),
        "openai-nokey" => Box::new(OpenAIDecisions {
            env: Some(Env::empty()),
            ..OpenAIDecisions::new(None, "https://api.openai.com/v1")
        }),
        other => panic!("{other}"),
    }
}

/// The request as the fixture holds it: the random asset names by position, the headers the code sets.
fn request_py(r: &Request, ua: bool) -> (Py, Value) {
    let mut body = pyjson::loads(std::str::from_utf8(&r.body).unwrap()).unwrap();
    if let Py::Dict(b) = &mut body {
        if let Some(Py::Dict(assets)) = b.get("assets").cloned() {
            // Named in the order of state.frames, which is the Python's order of the assets (the body here went
            // through serde_json, whose maps sort their keys).
            let order: Vec<String> = list(get(get(&Py::Dict(b.clone()), "state"), "frames"))
                .iter()
                .map(|k| s(k).to_string())
                .collect();
            let names: Vec<(String, String)> = order
                .iter()
                .enumerate()
                .map(|(i, k)| (k.clone(), format!("uuid-{i}")))
                .collect();
            let assets = PyDict(
                names
                    .iter()
                    .map(|(k, _)| (k.clone(), assets.get(k).cloned().unwrap()))
                    .collect(),
            );
            let renamed = PyDict(
                assets
                    .0
                    .iter()
                    .zip(&names)
                    .map(|((_, v), (_, n))| (n.clone(), v.clone()))
                    .collect(),
            );
            b.insert("assets", Py::Dict(renamed));
            if let Some(Py::Dict(mut st)) = b.get("state").cloned() {
                if let Some(Py::List(fr)) = st.get("frames").cloned() {
                    let fr = fr
                        .iter()
                        .map(|k| Py::Str(names.iter().find(|(a, _)| a == s(k)).unwrap().1.clone()))
                        .collect();
                    st.insert("frames", Py::List(fr));
                    b.insert("state", Py::Dict(st));
                }
            }
        }
    }
    let mut headers = PyDict::new();
    for name in [
        "user-agent",
        "authorization",
        "typesafe-danger-zone-images",
        "content-type",
    ] {
        if name == "user-agent" && !ua {
            continue;
        }
        if let Some(v) = r.header(name) {
            headers.insert(name, Py::Str(v.to_string()));
        }
    }
    let mut timeout = PyDict::new();
    timeout.insert("connect", Py::Float(r.timeout.connect));
    timeout.insert("read", Py::Float(r.timeout.read));
    timeout.insert("write", Py::Float(r.timeout.write));
    timeout.insert("pool", Py::Float(r.timeout.pool));
    let mut d = PyDict::new();
    d.insert("method", Py::Str(r.method.clone()));
    d.insert("url", Py::Str(r.url.clone()));
    d.insert("headers", Py::Dict(headers));
    d.insert("timeout", Py::Dict(timeout));
    (Py::Dict(d), pyjson::to_value(&body))
}

#[tokio::test]
async fn http_deciders_as_in_python() {
    let _g = lock();
    let images = frames();
    let replies = get(&FIXTURE, "http");
    let mut n = 0;
    for case in list(replies) {
        let lbl = label(case);
        let reply_name = s(get(case, "reply"));
        let reply = reply_by_name(reply_name);
        let stub = Arc::new(Stub {
            reply,
            seen: Mutex::new(Vec::new()),
        });
        set_transport(Some(stub.clone()));
        let decider = http_decider(s(get(case, "decider")));
        let qs = questions(get(case, "questions"));
        let ev = get(case, "evidence");
        let st = state(get(ev, "state"));
        let k = get(ev, "images").as_int().unwrap() as usize;
        let got = decider.decide(&qs, s(get(ev, "text")), &images[..k], st.as_ref()).await;
        set_transport(None);
        check_outcome(case, &got, &lbl);
        let seen = stub.seen.lock().unwrap().clone();
        match get(case, "request") {
            Py::None => assert!(seen.is_empty(), "{lbl}: a request was sent"),
            want => {
                assert_eq!(seen.len(), 1, "{lbl}");
                // The Python's fresh httpx client (Jev) sends httpx's own user-agent; the pooled one sends Starling's.
                let ua = get(get(want, "headers"), "user-agent").as_str() == Some("starling/0.1");
                let (got_req, got_body) = request_py(&seen[0], ua);
                let mut want_req = want.as_dict().unwrap().clone();
                let want_body = pyjson::to_value(want_req.get("body").unwrap());
                want_req.0.retain(|(k, _)| k != "body");
                if !ua {
                    if let Some(Py::Dict(h)) = want_req.get("headers").cloned() {
                        want_req.insert(
                            "headers",
                            Py::Dict(PyDict(h.0.into_iter().filter(|(k, _)| k != "user-agent").collect())),
                        );
                    }
                }
                // Timeouts compare as numbers (the Python's may be ints).
                if let Some(Py::Dict(t)) = want_req.get("timeout").cloned() {
                    let t = t.0.into_iter().map(|(k, v)| (k, Py::Float(f(&v).unwrap()))).collect();
                    want_req.insert("timeout", Py::Dict(PyDict(t)));
                }
                let norm = |p: &Py| pyjson::to_value(p);
                assert_eq!(norm(&got_req), norm(&Py::Dict(want_req)), "{lbl}");
                assert_eq!(got_body, want_body, "{lbl}");
            }
        }
        n += 1;
    }
    assert!(n > 500);
}

/// One of the recorder's scripted replies (HTTP_REPLIES), by name.
fn reply_by_name(name: &str) -> Py {
    get(get(&FIXTURE, "http_replies"), name).clone()
}

// ---------------------------------------------------------------- fake and the registry

#[tokio::test]
async fn fake_decider_as_in_python() {
    let images = frames();
    let qs = questions(&Py::Str("three".into()));
    for case in list(get(&FIXTURE, "fake")) {
        let answers = pyjson::to_value(get(case, "answers"));
        let d = FakeDecider::from_json(answers, 0.0);
        let got = d.decide(&qs, "hello", &images, None).await;
        check_outcome(get(case, "result"), &got, &label(case));
        let empty = [Question::new("c", "choice", "?").with_options(Vec::<String>::new())];
        let got = d.decide(&empty, "", &[], None).await;
        check_outcome(get(case, "result_empty_choice"), &got, &label(case));
        let calls: Vec<Py> = d
            .calls()
            .into_iter()
            .map(|c| {
                let mut m = PyDict::new();
                m.insert("questions", Py::List(c.questions.into_iter().map(Py::Str).collect()));
                m.insert("text", Py::Str(c.text));
                m.insert("images", Py::Int(c.images as i64));
                Py::Dict(m)
            })
            .collect();
        assert_eq!(Py::List(calls), *get(case, "calls"), "{}", label(case));
    }
}

/// The Python's "known: ..." lists with Murmur's decider kinds and provider vendors (`sarvam`, `murmur-cloud`) in them.
fn with_murmur_kinds(message: &str) -> String {
    use starling_brain::decide::{DECIDERS, MURMUR_DECIDERS};
    let joined = |kinds: Vec<&str>| {
        let mut kinds = kinds;
        kinds.sort_unstable();
        kinds.join(", ")
    };
    let python = joined(DECIDERS.iter().map(|(k, _)| *k).collect());
    let ours = joined(DECIDERS.iter().chain(MURMUR_DECIDERS).map(|(k, _)| *k).collect());
    let python_vendors = joined(starling_brain::providers::VENDORS.iter().map(|(v, _)| *v).collect());
    let our_vendors = starling_brain::providers::known_vendors().join(", ");
    message.replace(&python, &ours).replace(&python_vendors, &our_vendors)
}

#[test]
fn registry_as_in_python() {
    let _g = lock();
    let config = Config::default();
    for case in list(get(&FIXTURE, "get_decider")) {
        let spec = s(get(case, "spec"));
        let env = get(case, "env").as_dict().cloned();
        let lbl = label(case);
        if let Some(env) = &env {
            for (k, v) in &env.0 {
                unsafe { std::env::set_var(k, s(v)) };
            }
        }
        let got = get_decider(spec, Some(&config));
        match (got, get(case, "error")) {
            (Ok(d), Py::None) => {
                assert_eq!(d.name(), s(get(case, "name")), "{lbl}");
                assert_eq!(Py::Bool(d.text_only()), *get(case, "text_only"), "{lbl}");
                let fields = get(case, "fields");
                let rest = spec.split_once(':').map_or("", |(_, r)| r.trim());
                match s(get(case, "class")) {
                    "JevDecider" => {
                        let j = jev::create(rest, &config).unwrap();
                        assert_eq!(j.model, s(get(fields, "model")), "{lbl}");
                        assert_eq!(j.base_url, s(get(fields, "base_url")), "{lbl}");
                        assert_eq!(Py::Bool(j.openrouter), *get(fields, "openrouter"), "{lbl}");
                        assert_eq!(j.api_key.as_deref(), get(fields, "api_key").as_str(), "{lbl}");
                    }
                    "NemotronDecider" => {
                        let n = nemotron::create(rest, &config).unwrap();
                        assert_eq!(n.model, s(get(fields, "model")), "{lbl}");
                        assert_eq!(n.base_url, s(get(fields, "base_url")), "{lbl}");
                    }
                    "OpenAIDecisions" => {
                        let o = openai_decisions::create(rest, &config).unwrap();
                        assert_eq!(o.base_url, s(get(fields, "base_url")), "{lbl}");
                        assert_eq!(o.api_key.as_deref(), get(fields, "api_key").as_str(), "{lbl}");
                    }
                    "StructuredDecider" => {
                        let st = structured::create(rest, &config).unwrap();
                        assert_eq!(st.provider.name(), s(get(fields, "provider")), "{lbl}");
                    }
                    "FakeDecider" => {
                        if let Some(env) = &env {
                            let e = Env::from_pairs(env.0.iter().map(|(k, v)| (k.clone(), s(v).to_string())));
                            let fd = fake::create_in(&e).unwrap();
                            assert_eq!(
                                Value::Object(fd.answers.clone()),
                                pyjson::to_value(get(fields, "answers"))
                            );
                            assert_eq!(fd.delay_s, f(get(fields, "delay_s")).unwrap());
                        }
                    }
                    "LocalDecider" => assert_eq!(d.name(), local::LocalDecider::NAME),
                    other => panic!("{other}"),
                }
            }
            (Err(e), want @ Py::Dict(_)) => {
                assert_eq!(e.type_name(), s(get(want, "type")), "{lbl}");
                assert_eq!(e.message(), with_murmur_kinds(s(get(want, "message"))), "{lbl}");
            }
            (got, want) => panic!("{lbl}: Python {want:?}, port {:?}", got.map(|d| d.name().to_string())),
        }
        if let Some(env) = &env {
            for (k, _) in &env.0 {
                unsafe { std::env::remove_var(k) };
            }
        }
    }
}

// ---------------------------------------------------------------- tests/test_decide_malformed.py

fn q_done() -> Question {
    Question::new("done", "predicate", "Is it done?")
}

async fn decide_reply(reply: &str) -> Result<Vec<Answer>, DecideError> {
    let d = StructuredDecider::new(Script::new(vec![reply.to_string()], None));
    d.decide(&[q_done()], "", &[], None).await
}

#[tokio::test]
async fn malformed_decider_reply_is_a_value_error() {
    for reply in [
        r#"{"answers": [{"name": "done"}]}"#,
        r#"{"answers": [{"name": "done", "type": "predicate"}]}"#,
        r#"{"answers": [{"name": "done", "type": "predicate", "probabilities": "x"}]}"#,
        r#"{"answers": [{"name": "done", "type": "predicate", "probabilities": [{"value": "a"}]}]}"#,
        r#"{"answers": [42]}"#,
        r#"{"answers": {"done": {"type": "predicate", "probability": 0.5}}}"#,
        r#"{"no_answers": []}"#,
    ] {
        let e = decide_reply(reply).await.unwrap_err();
        assert!(e.is_value_error(), "{reply}: {e:?}");
    }
}

#[test]
fn answers_rejects_malformed_rows_with_value_error() {
    for rows in [
        r#"[{}]"#,
        r#"[{"name": "done"}]"#,
        r#"[{"name": "done", "type": "predicate"}]"#,
        r#"[{"name": "done", "type": "predicate", "probabilities": "x"}]"#,
        r#"[{"name": "done", "type": "predicate", "probabilities": [{"value": "a"}]}]"#,
        r#"["not a row"]"#,
    ] {
        let rows = pyjson::loads(rows).unwrap();
        let e = structured::answers(&[q_done()], &rows, "fixture", Instant::now()).unwrap_err();
        assert!(e.is_value_error(), "{rows:?}");
    }
}

#[test]
fn answers_keeps_a_valid_answer() {
    let rows = pyjson::loads(r#"[{"name": "done", "type": "predicate", "probability": 0.25}]"#).unwrap();
    let a = structured::answers(&[q_done()], &rows, "fixture", Instant::now()).unwrap();
    assert_eq!(a[0].probability, Some(0.25));
}

// ---------------------------------------------------------------- tests/test_openai_adapters.py (the deciders)

fn three() -> Vec<Question> {
    vec![
        Question::new("done", "predicate", "Open?"),
        Question::new("target", "choice", "Which?").with_options(["a", "b"]),
        Question::new("risk", "score", "Risk?").with_levels(3),
    ]
}

fn frame() -> Frame {
    Frame::new(b"abc".to_vec(), 2, 1, 0.0)
}

fn stub(status: u16, body: &str) -> Arc<Stub> {
    let mut r = PyDict::new();
    r.insert("status", Py::Int(status as i64));
    r.insert("headers", Py::Dict(PyDict::new()));
    r.insert(
        "body_b64",
        Py::Str(base64::engine::general_purpose::STANDARD.encode(body)),
    );
    let stub = Arc::new(Stub {
        reply: Py::Dict(r),
        seen: Mutex::new(Vec::new()),
    });
    set_transport(Some(stub.clone()));
    stub
}

fn body_of(r: &Request) -> Value {
    serde_json::from_slice(&r.body).unwrap()
}

#[tokio::test]
async fn decisions_batch() {
    let _g = lock();
    let st = stub(
        200,
        r#"{"answers": [{"name": "risk", "type": "score", "score": 1.25},
            {"name": "target", "type": "choice", "choice": "a",
             "probabilities": [{"value": "a", "probability": 0.8}, {"value": "b", "probability": 0.2}]},
            {"name": "done", "type": "predicate", "probability": 0.3}]}"#,
    );
    let state = serde_json::json!({"a": 1});
    let result = OpenAIDecisions::new(Some("test".into()), "https://api.openai.com/v1")
        .decide(&three(), "test", &[frame()], Some(&state))
        .await
        .unwrap();
    set_transport(None);
    let seen = st.seen.lock().unwrap().clone();
    assert_eq!(seen.len(), 1);
    assert!(seen[0].url.ends_with("/v1/decisions"));
    let body = body_of(&seen[0]);
    assert_eq!(
        body["input"][0]["content"][1],
        serde_json::json!({"type": "input_json", "data": {"a": 1}})
    );
    assert_eq!(body["questions"][1]["choices"][0]["value"], "a");
    assert_eq!(body["questions"][2]["levels"].as_array().unwrap().len(), 3);
    assert_eq!(result[0].probability, Some(0.3));
    assert_eq!(
        result[1].probabilities,
        Some(vec![("a".into(), 0.8), ("b".into(), 0.2)])
    );
    assert_eq!(result[2].score, Some(1.25));
    assert!(result[0].latency_ms >= 0.0);
}

#[tokio::test]
async fn jev_with_a_frame() {
    let _g = lock();
    let st = stub(200, r#"{"answers": {"done": {"type": "noul", "noul": 0.9}}}"#);
    let result = JevDecider::new("jev-latest", Some("test".into()), "https://api.typesafe.ai/v1", false)
        .decide(&three()[..1], "", &[frame()], None)
        .await
        .unwrap();
    set_transport(None);
    let req = st.seen.lock().unwrap()[0].clone();
    assert_eq!(req.header("typesafe-danger-zone-images"), Some("true"));
    let body = body_of(&req);
    assert_eq!(body["questions"]["done"]["type"], "noul");
    let frame_id = body["state"]["frames"][0].as_str().unwrap();
    assert_eq!(body["assets"][frame_id]["data_base64"], "YWJj");
    assert_eq!(result[0].probability, Some(0.9));
}

#[tokio::test]
async fn nemotron_sends_text_only_and_no_key() {
    let _g = lock();
    let st = stub(
        200,
        r#"{"answers": {
            "done": {"type": "noul", "noul": 0.9, "probabilities": {"yes": 0.9, "no": 0.1}},
            "target": {"type": "choice", "choice": "b", "probabilities": {"a": 0.2, "b": 0.8}},
            "risk": {"type": "score", "score": 0.4, "legend": {"0": "x"}, "confidence": 0.7}}}"#,
    );
    let result = NemotronDecider::default()
        .decide(&three(), "hi", &[frame()], None)
        .await
        .unwrap();
    set_transport(None);
    let req = st.seen.lock().unwrap()[0].clone();
    assert_eq!(req.url, "http://127.0.0.1:8000/v1/systemone");
    assert!(req.header("authorization").is_none());
    let body = body_of(&req);
    assert_eq!(body["model"], MODEL);
    assert!(body.get("assets").is_none());
    assert_eq!(body["state"], serde_json::json!({"text": "hi", "context": {}}));
    assert_eq!(
        body["questions"]["target"]["criteria"],
        serde_json::json!({"a": "a", "b": "b"})
    );
    assert_eq!(body["questions"]["risk"]["criteria"].as_array().unwrap().len(), 3);
    assert_eq!(
        (result[0].probability, result[1].choice.as_deref(), result[2].score),
        (Some(0.9), Some("b"), Some(0.4))
    );
    assert_eq!(result[0].backend, format!("nemotron:{MODEL}"));
}

#[tokio::test]
async fn nemotron_refuses_a_screenshot_alone() {
    let e = NemotronDecider::default()
        .decide(&three()[..1], "", &[frame()], None)
        .await
        .unwrap_err();
    assert!(e.is_value_error() && !e.is_malformed());
}

#[test]
fn nemotron_spec_needs_no_key() {
    let _g = lock();
    unsafe { std::env::set_var("STARLING_NEMOTRON_BASE_URL", "http://127.0.0.1:18004/v1") };
    let d = nemotron::create("", &Config::default()).unwrap();
    unsafe { std::env::remove_var("STARLING_NEMOTRON_BASE_URL") };
    assert_eq!(
        (d.model.as_str(), d.base_url.as_str()),
        (MODEL, "http://127.0.0.1:18004/v1")
    );
}

#[tokio::test]
async fn jev_text_only_omits_image_header() {
    let _g = lock();
    let st = stub(200, r#"{"answers": {"done": {"type": "noul", "noul": 0.4}}}"#);
    let result = JevDecider::new("jev-latest", Some("test".into()), "https://api.typesafe.ai/v1", false)
        .decide(&three()[..1], "hi", &[], None)
        .await
        .unwrap();
    set_transport(None);
    let req = st.seen.lock().unwrap()[0].clone();
    assert!(req.header("typesafe-danger-zone-images").is_none());
    assert!(body_of(&req).get("assets").is_none());
    assert_eq!(result[0].probability, Some(0.4));
}

#[tokio::test]
async fn jev_openrouter() {
    let _g = lock();
    let st = stub(200, r#"{"answers": {"done": {"type": "noul", "noul": 0.7}}}"#);
    let result = JevDecider::new(
        "typesafe/jev-1.14",
        Some("or-test".into()),
        "https://openrouter.ai/api/v1",
        true,
    )
    .decide(&three()[..1], "hi", &[frame()], None)
    .await
    .unwrap();
    set_transport(None);
    let req = st.seen.lock().unwrap()[0].clone();
    assert_eq!(req.url, "https://openrouter.ai/api/v1/decisions");
    assert_eq!(req.header("authorization"), Some("Bearer or-test"));
    assert!(req.header("typesafe-danger-zone-images").is_none());
    let body = body_of(&req);
    assert_eq!(body["model"], "typesafe/jev-1.14");
    assert!(body.get("assets").is_none());
    let evidence: Value = serde_json::from_str(body["state"][0].as_str().unwrap()).unwrap();
    assert_eq!(evidence["text"], "hi");
    assert_eq!(body["state"][1]["image_url"]["url"], "data:image/jpeg;base64,YWJj");
    assert_eq!(result[0].probability, Some(0.7));
}

#[test]
fn jev_openrouter_spec_is_opt_in() {
    let config = Config::default();
    let d = jev::create("openrouter:typesafe/jev-1.14", &config).unwrap();
    assert!(d.openrouter);
    assert_eq!(
        (d.model.as_str(), d.base_url.as_str()),
        ("typesafe/jev-1.14", "https://openrouter.ai/api/v1")
    );
    assert!(!jev::create("", &config).unwrap().openrouter);
}

#[tokio::test]
async fn invalid_and_empty() {
    let d = OpenAIDecisions::default();
    assert_eq!(d.decide(&[], "", &[], None).await.unwrap(), vec![]);
    let doubled: Vec<Question> = three().into_iter().chain(three()).collect();
    for qs in [doubled, vec![Question::new("x", "score", "?").with_levels(11)]] {
        assert!(d.decide(&qs, "", &[], None).await.unwrap_err().is_value_error());
    }
}

#[tokio::test]
async fn structured_strips_a_fence_and_passes_the_frames() {
    let script = Script::new(
        vec![
            "```json\n{\"answers\":[".into(),
            "{\"name\":\"done\",\"type\":\"predicate\",\"probability\":0.2}]}\n```".into(),
        ],
        None,
    );
    let result = StructuredDecider::new(script.clone())
        .decide(&three()[..1], "", &[frame()], None)
        .await
        .unwrap();
    assert_eq!(script.seen.lock().unwrap().as_ref().unwrap().1, 1);
    assert_eq!(result[0].probability, Some(0.2));
}

#[tokio::test]
async fn refusal_and_malformed_answers() {
    let _g = lock();
    for row in [
        r#""type": "refusal""#,
        r#""probability": 2"#,
        r#""probability": false"#,
        r#""name": "wrong""#,
    ] {
        stub(200, &format!(r#"{{"answers": [{{"name": "done", {row}}}]}}"#));
        let e = OpenAIDecisions::new(Some("test".into()), "https://api.openai.com/v1")
            .decide(&three()[..1], "test", &[], None)
            .await
            .unwrap_err();
        set_transport(None);
        assert!(e.is_value_error(), "{row}: {e:?}");
    }
}

// ---------------------------------------------------------------- tests/test_nemotron_decider.py (the decider)

#[tokio::test]
async fn nemotron_answers_have_the_same_shape_as_jev() {
    let _g = lock();
    let good = r#"{"answers": {
        "done": {"type": "noul", "noul": 0.9, "probabilities": {"yes": 0.9, "no": 0.1}},
        "target": {"type": "choice", "choice": "b", "probabilities": {"a": 0.2, "b": 0.8}},
        "risk": {"type": "score", "score": 0.4, "confidence": 0.7}}}"#;
    stub(200, good);
    let nemo = NemotronDecider::default()
        .decide(&three(), "hi", &[], None)
        .await
        .unwrap();
    stub(200, good);
    let jev = JevDecider::new("jev-latest", Some("test".into()), "https://api.typesafe.ai/v1", false)
        .decide(&three(), "hi", &[], None)
        .await
        .unwrap();
    set_transport(None);
    let shape = |rows: &[Answer]| -> Vec<Answer> {
        rows.iter()
            .map(|a| Answer {
                backend: String::new(),
                latency_ms: 0.0,
                ..a.clone()
            })
            .collect()
    };
    assert_eq!(shape(&nemo), shape(&jev));
    assert!(nemo.iter().all(|a| a.backend == format!("nemotron:{MODEL}")));
}

#[tokio::test]
async fn nemotron_bad_output_raises_malformed_decision() {
    let _g = lock();
    let risk = [three()[2].clone()];
    for (status, body) in [
        (500, "internal error"),
        (400, r#"{"error": "bad request"}"#),
        (200, ""),
        (200, "<html>gateway</html>"),
        (200, "[]"),
        (200, "null"),
        (200, "{}"),
        (200, r#"{"answers": {}}"#),
        (200, r#"{"answers": [{"name": "risk", "type": "score", "score": 0}]}"#),
        (200, r#"{"answers": {"risk": "low"}}"#),
        (200, r#"{"answers": {"risk": {"type": "score"}}}"#),
        (200, r#"{"answers": {"risk": {"type": "score", "score": 9}}}"#),
        (200, r#"{"answers": {"risk": {"type": "score", "score": -1}}}"#),
        (200, r#"{"answers": {"risk": {"type": "score", "score": "0"}}}"#),
        (200, r#"{"answers": {"risk": {"type": "score", "score": false}}}"#),
        (200, r#"{"answers": {"risk": {"type": "score", "score": NaN}}}"#),
        (200, r#"{"answers": {"risk": {"type": "noul", "noul": 0.0}}}"#),
        (200, r#"{"answers": {"risk": {"type": "noul"}}}"#),
        (200, r#"{"answers": {"other": {"type": "score", "score": 0}}}"#),
        (
            200,
            r#"{"answers": {"risk": {"type": "score", "score": 0}, "other": {"type": "score", "score": 0}}}"#,
        ),
    ] {
        stub(status, body);
        let e = NemotronDecider::default()
            .decide(&risk, "hi", &[], None)
            .await
            .unwrap_err();
        set_transport(None);
        assert!(e.is_malformed(), "{status} {body}: {e:?}");
    }
}

#[tokio::test]
async fn an_unreachable_nemotron_is_a_failed_decider() {
    let _g = lock();
    let mut r = PyDict::new();
    r.insert("raise", Py::Str("ConnectError".into()));
    set_transport(Some(Arc::new(Stub {
        reply: Py::Dict(r),
        seen: Mutex::new(Vec::new()),
    })));
    let e = NemotronDecider::default()
        .decide(&three()[2..], "hi", &[], None)
        .await
        .unwrap_err();
    set_transport(None);
    assert_eq!(e.type_name(), "ConnectError");
    assert!(!e.is_malformed());
}

#[tokio::test]
async fn nemotron_sends_no_key_and_leaks_nothing() {
    let _g = lock();
    let secret = format!("sk-{}", "nemotron".repeat(4));
    let st = stub(500, &format!(r#"{{"error": {{"message": "bad key {secret}"}}}}"#));
    let e = NemotronDecider::new(MODEL, "http://127.0.0.1:18004/v1")
        .decide(&three()[2..], "hi", &[], None)
        .await
        .unwrap_err();
    set_transport(None);
    let req = st.seen.lock().unwrap()[0].clone();
    assert!(req.header("authorization").is_none() && req.header("x-api-key").is_none());
    assert!(!String::from_utf8_lossy(&req.body).contains(&secret));
    let msg = e.message();
    assert!(!msg.contains(&secret) && !msg.contains("bad key"));
    assert!(!msg.contains("18004") && !msg.contains("127.0.0.1"));
    assert_eq!(body_of(&req)["state"], serde_json::json!({"text": "hi", "context": {}}));
}

#[tokio::test]
async fn a_fake_decider_with_a_delay_waits() {
    let d = FakeDecider::from_json(serde_json::json!({"risk": 0}), 0.05);
    let t0 = Instant::now();
    let a = d
        .decide(&[starling_brain::decide::base::risk(5)], "x", &[], None)
        .await
        .unwrap();
    assert!(t0.elapsed().as_secs_f64() >= 0.04);
    assert_eq!(a[0].score, Some(0.0));
    assert_eq!(d.calls().len(), 1);
}
