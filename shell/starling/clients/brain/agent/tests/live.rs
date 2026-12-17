//! live/ held to tests/fixtures/live.json (docs/starling-port/recorders/live.py, from Starling's starling/live/):
//! prices and usage, resampling and the energy check, the AX matcher and resolver tiers, the grounder's prompt and
//! parse, the realtime backends' exact wire messages and event parsing (OpenAI, Qwen, Gemini), act outcomes, the
//! frame change boxes and crops, and LiveAgent's tool calls and events against the recorder's stub session.

mod live_support;

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

use starling_brain::live::agent::{
    LiveAgent, LiveAgentOptions, act_failed, crop_frame, decode_rgb, diff_box, tools, trailing_group, voiced,
};
use starling_brain::live::base::{Frame, LiveBackend, LiveEvent, PRICE_KEYS, PRICES, Usage, resample_pcm16};
use starling_brain::live::fake::{FakeLiveBackend, fixture_script};
use starling_brain::live::gemini::{GeminiLiveBackend, GeminiOptions};
use starling_brain::live::openai::{OpenAIRealtimeBackend, RealtimeOptions, WsConnection, WsRequest};
use starling_brain::live::qwen::QwenOmniBackend;
use starling_brain::live::resolve::{
    self, Found, Grounder, ProviderGrounder, Resolver, candidate_text, describe, match_ax, words,
};
use starling_brain::live::{self as live, MakeOptions, make_backend_with};
use starling_brain::providers::base::{
    Message, Provider, StreamChunk, StreamError, StreamTiming, TextStream, ToolSpec,
};
use starling_brain::providers::pyjson::{self, from_value};
use futures_util::StreamExt;
use live_support::*;
use serde_json::{Map, Value, json};

type Sockets = Arc<Mutex<Vec<(WsRequest, Arc<FakeWs>)>>>;

fn rt() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .unwrap()
}

fn err_value(e: &starling_brain::live::base::PyErr) -> Value {
    json!({"error": e.type_name, "message": e.message})
}

// ------------------------------------------------------------------------------------------------------------ base

#[test]
fn prices_and_tables() {
    let b = &fixture()["base"];
    let rows = b["prices"].as_array().unwrap();
    assert_eq!(rows.len(), PRICES.len());
    for (row, (model, p)) in rows.iter().zip(PRICES) {
        assert_eq!(row[0], *model);
        for (i, kv) in row[1].as_array().unwrap().iter().enumerate() {
            assert_eq!(kv[0], PRICE_KEYS[i]);
            assert_eq!(kv[1].as_f64().unwrap(), p[i], "{model}");
        }
    }
    assert_eq!(
        b["decisions_per_m_input"].as_f64().unwrap(),
        live::base::DECISIONS_PER_M_INPUT
    );
    let stt: Vec<Value> = live::base::STT_PER_MIN.iter().map(|(k, v)| json!([k, v])).collect();
    assert_same(&json!(stt), &b["stt_per_min"], "stt");
    assert_eq!(b["default_live"], live::DEFAULT_LIVE);
    let vendors: Vec<Value> = live::LIVE_VENDORS.iter().map(|(k, v)| json!([k, v])).collect();
    assert_eq!(json!(vendors), b["live_vendors"]);
}

#[test]
fn usage_matches() {
    for c in fixture()["base"]["usage"].as_array().unwrap() {
        let v: Vec<i64> = c["usage"]
            .as_array()
            .unwrap()
            .iter()
            .map(|x| x.as_i64().unwrap())
            .collect();
        let o: Vec<i64> = c["other"]
            .as_array()
            .unwrap()
            .iter()
            .map(|x| x.as_i64().unwrap())
            .collect();
        let mut u = Usage::new(v[0], v[1], v[2], v[3], v[4]);
        for (model, want) in c["costs"].as_object().unwrap() {
            assert_eq!(u.cost(model), want.as_f64().unwrap(), "{model} {c}");
        }
        assert_eq!(u.total(), c["total"].as_i64().unwrap());
        u.add(&Usage::new(o[0], o[1], o[2], o[3], o[4]));
        assert_eq!(json!(u.fields()), c["added"]);
    }
}

#[test]
fn resample_matches() {
    let cases = fixture()["base"]["resample"].as_array().unwrap();
    for c in cases {
        let got = resample_pcm16(
            &unb64(&c["pcm"]),
            c["src"].as_i64().unwrap(),
            c["dst"].as_i64().unwrap(),
        );
        match (&c["out"], got) {
            (Value::String(_), Ok(out)) => assert_eq!(out, unb64(&c["out"]), "{c}"),
            (Value::Null, Err(e)) => assert_eq!(err_value(&e), json!({"error": c["error"], "message": c["message"]})),
            (_, got) => panic!("{c} -> {got:?}"),
        }
    }
    assert!(cases.len() > 100);
}

#[test]
fn voiced_matches() {
    for c in fixture()["base"]["voiced"].as_array().unwrap() {
        let pcm = unb64(&c["pcm"]);
        for (th, want) in c["thresholds"]
            .as_array()
            .unwrap()
            .iter()
            .zip(c["out"].as_array().unwrap())
        {
            assert_eq!(voiced(&pcm, th.as_f64().unwrap()), want.as_bool().unwrap(), "{th}");
        }
    }
}

// --------------------------------------------------------------------------------------------------------- resolve

#[test]
fn words_and_candidates_match() {
    let r = &fixture()["resolve"];
    for c in r["words"].as_array().unwrap() {
        assert_eq!(json!(words(c["text"].as_str().unwrap())), c["out"], "{c}");
    }
    for c in r["candidates"].as_array().unwrap() {
        assert_eq!(candidate_text(&c["c"]), c["text"].as_str().unwrap(), "{c}");
        assert_eq!(describe(&c["c"]), c["describe"].as_str().unwrap(), "{c}");
    }
    let k = &r["constants"];
    let sorted = |v: &[&str]| {
        let mut v: Vec<&str> = v.to_vec();
        v.sort();
        json!(v)
    };
    assert_eq!(sorted(resolve::TEXT_ROLES), k["text_roles"]);
    assert_eq!(sorted(resolve::BUTTON_ROLES), k["button_roles"]);
    assert_eq!(sorted(resolve::STOP), k["stop"]);
    assert_eq!(sorted(resolve::INTERACTIVE), k["interactive"]);
    for (w, roles) in resolve::ROLE_WORDS {
        assert_eq!(sorted(roles), k["role_words"][*w]);
    }
    assert_eq!(k["role_words"].as_object().unwrap().len(), resolve::ROLE_WORDS.len());
    for (w, n) in resolve::ORDINALS {
        assert_eq!(k["ordinals"][*w], json!(n));
    }
    assert_eq!(k["ax_poll_s"].as_f64().unwrap(), resolve::AX_POLL_S);
}

#[test]
fn match_ax_matches() {
    let r = &fixture()["resolve"];
    let sets: Map<String, Value> = [
        ("fixture", fixture()["match_fixture"].clone()),
        ("mail", Value::Null),
        ("dupes", Value::Null),
        ("empty", json!([])),
    ]
    .into_iter()
    .map(|(k, v)| (k.to_string(), v))
    .collect();
    // Rebuild the candidate sets from the recorded candidates, in order.
    let all = r["candidates"].as_array().unwrap();
    let fixture_len = fixture()["match_fixture"].as_array().unwrap().len();
    let mail_len = 27;
    let set = |name: &str| -> Vec<Value> {
        match name {
            "fixture" => sets["fixture"].as_array().unwrap().clone(),
            "mail" => all[fixture_len..fixture_len + mail_len]
                .iter()
                .map(|c| c["c"].clone())
                .collect(),
            "dupes" => all[fixture_len + mail_len..].iter().map(|c| c["c"].clone()).collect(),
            _ => vec![],
        }
    };
    let mut n = 0;
    for c in r["match"].as_array().unwrap() {
        let cands = set(c["set"].as_str().unwrap());
        let target = c["target"].as_str().unwrap();
        if let Value::Array(scores) = &c["scores"] {
            let toks = words(target);
            let _ = toks; // scores are checked through match_ax's own scoring below
            assert_eq!(scores.len(), cands.len());
        }
        let got = match_ax(target, &cands, c["threshold"].as_f64().unwrap()).unwrap();
        let got = got.map_or(Value::Null, |(i, s)| json!([i, s]));
        assert_same(&got, &c["out"], &format!("{} {target:?} {}", c["set"], c["threshold"]));
        n += 1;
    }
    assert!(n > 1000);
    for c in r["match_errors"].as_array().unwrap() {
        let cands = c["cands"].as_array().unwrap().clone();
        match match_ax(c["target"].as_str().unwrap(), &cands, 0.5) {
            Ok(Some((i, s))) => assert_same(&json!([cands[i], s]), &c["out"], "match_errors"),
            Ok(None) => assert_eq!(c["out"], Value::Null),
            Err(e) => assert_eq!(err_value(&e), json!({"error": c["error"], "message": c["message"]})),
        }
    }
}

#[test]
fn score_candidate_matches() {
    // The recorder's per-candidate scores for threshold 0.5 rows.
    let r = &fixture()["resolve"];
    let all = r["candidates"].as_array().unwrap();
    let fixture_len = fixture()["match_fixture"].as_array().unwrap().len();
    for c in r["match"].as_array().unwrap() {
        let Value::Array(scores) = &c["scores"] else { continue };
        let cands: Vec<Value> = match c["set"].as_str().unwrap() {
            "fixture" => fixture()["match_fixture"].as_array().unwrap().clone(),
            "mail" => all[fixture_len..fixture_len + 27]
                .iter()
                .map(|c| c["c"].clone())
                .collect(),
            _ => all[fixture_len + 27..].iter().map(|c| c["c"].clone()).collect(),
        };
        let toks = words(c["target"].as_str().unwrap());
        let mut roles: Option<Vec<&str>> = None;
        for t in &toks {
            if let Some((_, r)) = resolve::ROLE_WORDS.iter().find(|(k, _)| k == t) {
                let set = roles.get_or_insert_with(Vec::new);
                for x in *r {
                    if !set.contains(x) {
                        set.push(x);
                    }
                }
            }
        }
        let content: Vec<String> = toks
            .iter()
            .filter(|t| {
                !resolve::STOP.contains(&t.as_str())
                    && !resolve::ORDINALS.iter().any(|(k, _)| k == t)
                    && !resolve::ROLE_WORDS.iter().any(|(k, _)| k == t)
            })
            .cloned()
            .collect();
        for (cand, want) in cands.iter().zip(scores) {
            let got = resolve::score_candidate(&content, roles.as_deref(), cand).unwrap();
            assert_eq!(got, want.as_f64().unwrap(), "{} {cand}", c["target"]);
        }
    }
}

struct StubProvider {
    space: Option<String>,
    reply: Vec<String>,
    timing: Option<StreamTiming>,
    seen: Mutex<Option<(Vec<Message>, usize, i64)>>,
}

impl Provider for StubProvider {
    fn name(&self) -> String {
        "stub".into()
    }
    fn supports_images(&self) -> bool {
        true
    }
    fn supports_audio_in(&self) -> bool {
        false
    }
    fn coordinate_space(&self) -> Option<String> {
        self.space.clone()
    }
    fn timing(&self) -> Option<StreamTiming> {
        self.timing.clone()
    }
    fn stream<'a>(
        &'a self,
        messages: &'a [Message],
        images: &'a [Frame],
        _tools: &'a [ToolSpec],
        max_tokens: i64,
    ) -> TextStream<'a> {
        *self.seen.lock().unwrap() = Some((messages.to_vec(), images.len(), max_tokens));
        let parts: Vec<Result<StreamChunk, StreamError>> =
            self.reply.iter().map(|p| Ok(StreamChunk::Text(p.clone()))).collect();
        Box::pin(futures_util::stream::iter(parts))
    }
}

#[test]
fn grounder_matches() {
    let rt = rt();
    for c in fixture()["resolve"]["grounder"].as_array().unwrap() {
        let reply: Vec<String> = c["reply"]
            .as_array()
            .unwrap()
            .iter()
            .map(|x| x.as_str().unwrap().to_string())
            .collect();
        let timing = (reply == ["click 0 0"]).then(|| {
            let mut t = StreamTiming::new();
            t.input_tokens = Some(11);
            t
        });
        let p = Arc::new(StubProvider {
            space: c["space"].as_str().map(str::to_string),
            reply,
            timing,
            seen: Mutex::new(None),
        });
        let g = ProviderGrounder::with_provider("stub", p.clone());
        let frame = Frame::new(b"j".to_vec(), c["w"].as_i64().unwrap(), c["h"].as_i64().unwrap(), 0.0);
        let got = rt.block_on(g.locate("the Search button", &frame)).unwrap();
        assert_eq!(got.map_or(Value::Null, |(x, y)| json!([x, y])), c["out"], "{c}");
        let (msgs, images, max_tokens) = p.seen.lock().unwrap().clone().unwrap();
        let msgs: Vec<Value> = msgs.iter().map(|m| json!([m.role, m.content])).collect();
        assert_eq!(json!(msgs), c["messages"]);
        assert_eq!((images, max_tokens), (1, c["max_tokens"].as_i64().unwrap()));
        assert_eq!(
            (g.calls(), g.input_tokens(), g.output_tokens()),
            (
                c["calls"].as_i64().unwrap(),
                c["input_tokens"].as_i64().unwrap(),
                c["output_tokens"].as_i64().unwrap()
            )
        );
    }
}

struct ScriptedChooser(Option<Vec<starling_brain::decide::base::Answer>>, Mutex<Vec<Value>>);

impl starling_brain::decide::base::Decider for ScriptedChooser {
    fn name(&self) -> &str {
        "chooser"
    }
    fn decide<'a>(
        &'a self,
        questions: &'a [starling_brain::decide::base::Question],
        _text: &'a str,
        _images: &'a [Frame],
        _state: Option<&'a Value>,
    ) -> starling_brain::decide::base::DecideFuture<'a> {
        let qs: Vec<Value> = questions
            .iter()
            .map(|q| json!([q.name, q.kind, q.instructions, q.options]))
            .collect();
        self.1.lock().unwrap().push(json!(qs));
        let a = self.0.clone();
        Box::pin(async move { a.ok_or_else(|| starling_brain::decide::base::DecideError::value("bad")) })
    }
}

struct StubGrounder(Option<Option<(i64, i64)>>, Mutex<Vec<Value>>);

impl Grounder for StubGrounder {
    fn name(&self) -> String {
        "stub-g".into()
    }
    fn locate<'a>(
        &'a self,
        target: &'a str,
        frame: &'a Frame,
    ) -> starling_brain::live::base::BoxFut<'a, Result<Option<(i64, i64)>, starling_brain::live::base::PyErr>> {
        self.1.lock().unwrap().push(json!([target, frame.width]));
        let r = self.0;
        Box::pin(async move { r.ok_or_else(|| starling_brain::live::base::PyErr::new("RuntimeError", "boom")) })
    }
}

#[test]
fn resolver_find_matches() {
    let rt = rt();
    let r = &fixture()["resolve"];
    let answers = r["chooser_answers"].as_object().unwrap();
    for c in r["find"].as_array().unwrap() {
        let chooser = c["chooser"].as_str().map(|label| {
            let a = answers[label].as_array().map(|list| {
                list.iter()
                    .map(|x| {
                        let mut a = starling_brain::decide::base::Answer::new("target", "choice");
                        a.choice = x["choice"].as_str().map(str::to_string);
                        a.confidence = x["confidence"].as_f64();
                        a.probabilities = x["probabilities"].as_array().map(|ps| {
                            ps.iter()
                                .map(|p| (p[0].as_str().unwrap().to_string(), p[1].as_f64().unwrap()))
                                .collect()
                        });
                        a
                    })
                    .collect()
            });
            Arc::new(ScriptedChooser(a, Mutex::new(Vec::new())))
        });
        let grounder = match c["grounder"].as_str().unwrap() {
            "none" => None,
            "error" => Some(Arc::new(StubGrounder(None, Mutex::new(Vec::new())))),
            _ => Some(Arc::new(StubGrounder(
                Some(
                    c["point"]
                        .as_array()
                        .map(|p| (p[0].as_i64().unwrap(), p[1].as_i64().unwrap())),
                ),
                Mutex::new(Vec::new()),
            ))),
        };
        let script: Option<Arc<Mutex<VecDeque<Value>>>> = c["script"]
            .as_array()
            .map(|s| Arc::new(Mutex::new(s.iter().cloned().collect())));
        let calls = Arc::new(Mutex::new(0));
        let ax = script.clone().map(|script| {
            let calls = calls.clone();
            let q: resolve::AxQuery = Arc::new(move || {
                *calls.lock().unwrap() += 1;
                let next = script.lock().unwrap().pop_front().unwrap_or(json!([]));
                Box::pin(async move { next.as_array().cloned() })
            });
            q
        });
        let has_frame = c["has_frame"].as_bool().unwrap();
        let frame: resolve::FrameSource = Arc::new(move || has_frame.then(|| Frame::new(b"j".to_vec(), 640, 480, 0.0)));
        let res = Resolver::new(
            ax,
            grounder.clone().map(|g| g as Arc<dyn Grounder>),
            frame,
            chooser
                .clone()
                .map(|c| c as Arc<dyn starling_brain::decide::base::Decider>),
            None,
        );
        let found = rt
            .block_on(res.find_target(c["target"].as_str().unwrap(), 0.0))
            .unwrap();
        let got = found.map_or(
            Value::Null,
            |f| json!({"x": f.x, "y": f.y, "label": f.label, "via": f.via, "score": f.score, "role": f.role}),
        );
        let label = c["label"].as_str().unwrap();
        assert_same(&got, &c["found"], label);
        assert_eq!(res.stats_snapshot().to_value(), c["stats"], "{label}");
        assert_eq!(*calls.lock().unwrap(), c["ax_calls"].as_i64().unwrap(), "{label}");
        if let Some(g) = grounder {
            assert_eq!(json!(*g.1.lock().unwrap()), c["grounder_calls"], "{label}");
        }
        if let Some(ch) = chooser {
            assert_eq!(json!(*ch.1.lock().unwrap()), c["questions"], "{label}");
        }
    }
}

#[test]
fn found_as_dict_matches() {
    for c in fixture()["resolve"]["found_as_dict"].as_array().unwrap() {
        let f = &c["found"];
        let found = Found::new(
            f[0].as_i64().unwrap(),
            f[1].as_i64().unwrap(),
            f[2].as_str().unwrap(),
            f[3].as_str().unwrap(),
            f[4].as_f64().unwrap(),
        );
        assert_same(&found.as_dict(), &c["out"], "as_dict");
    }
}

// ------------------------------------------------------------------------------------------------------------ wire

fn realtime(key: &str, kw: &Value) -> OpenAIRealtimeBackend {
    let mut opts = RealtimeOptions::default();
    if let Some(s) = kw["silence_ms"].as_i64() {
        opts.silence_ms = s;
    }
    if let Some(s) = kw["speak"].as_bool() {
        opts.speak = s;
    }
    if kw.get("transcribe").is_some() {
        opts.transcribe = kw["transcribe"].as_str().map(str::to_string);
    }
    let model = kw["model"].as_str();
    let base = kw["base_url"].as_str();
    if key == "qwen" {
        // The subclass keeps OpenAIRealtimeBackend's constructor defaults (create() passes Qwen's).
        QwenOmniBackend::new(
            model.unwrap_or("gpt-realtime-2.1"),
            Some("k"),
            base.unwrap_or("https://api.openai.com/v1"),
            opts,
        )
        .unwrap()
    } else {
        OpenAIRealtimeBackend::new(
            model.unwrap_or("gpt-realtime-2.1"),
            Some("k"),
            base.unwrap_or("https://api.openai.com/v1"),
            opts,
        )
        .unwrap()
    }
}

/// A wire message: byte for byte, except where Rust's tool schemas and result dicts order their keys (session.update
/// and function_call_output), which must be the same JSON.
fn assert_frame(got: &str, want: &str, ctx: &str) {
    let g: Value = serde_json::from_str(got).unwrap();
    let w: Value = serde_json::from_str(want).unwrap();
    let ordered = !(got.contains("\"session.update\"") || got.contains("\"function_call_output\""));
    if ordered {
        assert_eq!(got, want, "{ctx}");
        return;
    }
    if let (Some(go), Some(wo)) = (g["item"]["output"].as_str(), w["item"]["output"].as_str()) {
        let (go, wo): (Value, Value) = (serde_json::from_str(go).unwrap(), serde_json::from_str(wo).unwrap());
        assert_same(&go, &wo, ctx);
        let mut g2 = g.clone();
        let mut w2 = w.clone();
        g2["item"]["output"] = Value::Null;
        w2["item"]["output"] = Value::Null;
        assert_same(&g2, &w2, ctx);
        return;
    }
    assert_same(&g, &w, ctx);
}

#[test]
fn realtime_construct_matches() {
    for key in ["openai", "qwen"] {
        let w = &fixture()["wire"][key];
        for c in w["construct"].as_array().unwrap() {
            let b = realtime(key, &c["kw"]);
            let ctx = format!("{key} {}", c["kw"]);
            assert_eq!(b.name, c["name"].as_str().unwrap(), "{ctx}");
            assert_eq!(b.model, c["model"].as_str().unwrap(), "{ctx}");
            assert_eq!(b.base_url, c["base_url"].as_str().unwrap(), "{ctx}");
            assert_eq!(b.url(), c["url"].as_str().unwrap(), "{ctx}");
            let t = tools();
            for (sys, tl, name) in [
                ("You are live.", &t[..], "session_all"),
                ("", &[][..], "session_none"),
                ("é\n\"q\"", &t[..1], "session_one"),
            ] {
                assert_same(&pyjson::to_value(&b.session_update(sys, tl)), &c[name], &ctx);
            }
            assert_eq!(b.max_fps(), c["max_fps"].as_f64().unwrap());
            assert_eq!(b.audio_rate(), c["audio_rate"].as_i64().unwrap());
            assert_eq!(b.prefers_crops(), c["prefers_crops"].as_bool().unwrap());
            assert_eq!(b.state().keep_images as i64, c["keep_images"].as_i64().unwrap());
            assert_eq!(b.vendor(), c["vendor"].as_str().unwrap());
            assert_eq!(b.function_call_event(), c["function_call_event"].as_str().unwrap());
        }
        let e = if key == "qwen" {
            QwenOmniBackend::new("m", None, "https://x", RealtimeOptions::default())
                .err()
                .unwrap()
        } else {
            OpenAIRealtimeBackend::new("m", Some(""), "https://x", RealtimeOptions::default())
                .err()
                .unwrap()
        };
        assert_eq!(
            (e.type_name.as_str(), e.message.as_str()),
            ("ProviderError", w["no_key"].as_str().unwrap())
        );
        let b = realtime(key, &json!({}));
        let e = rt().block_on(b.text("x")).unwrap_err();
        assert_eq!(e.message, w["not_connected"].as_str().unwrap());
    }
}

#[test]
fn realtime_sends_match() {
    let rt = rt();
    for key in ["openai", "qwen"] {
        for script in fixture()["wire"][key]["sends"].as_array().unwrap() {
            let mut b = realtime(key, &json!({}));
            b.set_keep_images(script["keep_images"].as_u64().unwrap() as usize);
            let sockets: Sockets = Arc::new(Mutex::new(Vec::new()));
            let s2 = sockets.clone();
            b.connector = Some(Arc::new(move |req: WsRequest| {
                let ws = FakeWs::new(vec![], 1006);
                s2.lock().unwrap().push((req, ws.clone()));
                Box::pin(async move { Ok(ws as Arc<dyn WsConnection>) })
            }));
            let ctx = format!("{key} {} keep {}", script["name"], script["keep_images"]);
            let sent_now = |sockets: &Sockets| sockets.lock().unwrap().last().unwrap().1.sent();
            rt.block_on(b.connect_socket("sys", &tools()[..2])).unwrap();
            let first = sent_now(&sockets);
            assert_eq!(first.len(), 1);
            for st in script["steps"].as_array().unwrap() {
                let before = sent_now(&sockets).len();
                let op = st["op"].as_str().unwrap();
                match op {
                    "frame" => {
                        let jpeg = unb64(&st["jpeg"]);
                        let f = if st["kind"] == "full" {
                            Frame::new(jpeg, 320, 160, 0.0)
                        } else {
                            Frame::new(jpeg, 16, 16, 0.0)
                                .with_meta(json!({"crop": [8, 8, 16, 16]}).as_object().unwrap().clone())
                        };
                        let out = rt.block_on(b.frame(&f, st["note"].as_str().unwrap())).unwrap();
                        assert_eq!(out, st["out"].as_bool().unwrap(), "{ctx}");
                        assert_eq!(b.prefers_crops(), st["prefers_crops"].as_bool().unwrap(), "{ctx}");
                        assert_eq!(b.frames_sent(), st["frames_sent"].as_i64().unwrap(), "{ctx}");
                        assert_eq!(json!(b.state().images), st["images"], "{ctx}");
                    }
                    "reconnect" => {
                        rt.block_on(LiveBackend::close(&b)).unwrap();
                        rt.block_on(b.connect_socket("sys", &[])).unwrap();
                        assert_eq!(b.prefers_crops(), st["prefers_crops"].as_bool().unwrap());
                        assert_eq!(json!(b.state().images), st["images"]);
                        let sent = sent_now(&sockets);
                        let want = st["sent"].as_array().unwrap();
                        assert_eq!(sent.len(), want.len(), "{ctx}");
                        for (g, w) in sent.iter().zip(want) {
                            assert_frame(g, w.as_str().unwrap(), &ctx);
                        }
                        continue;
                    }
                    "audio" => {
                        rt.block_on(b.audio(&unb64(&st["pcm"]), st["rate"].as_i64().unwrap()))
                            .unwrap();
                    }
                    "text" => rt.block_on(b.text(st["text"].as_str().unwrap())).unwrap(),
                    _ => rt
                        .block_on(b.tool_result(st["call_id"].as_str().unwrap(), &st["result"]))
                        .unwrap(),
                }
                let sent = sent_now(&sockets);
                let want = st["sent"].as_array().unwrap();
                assert_eq!(sent.len() - before, want.len(), "{ctx} {op}");
                for (g, w) in sent[before..].iter().zip(want) {
                    assert_frame(g, w.as_str().unwrap(), &format!("{ctx} {op}"));
                }
            }
            let reqs: Vec<Value> = sockets
                .lock()
                .unwrap()
                .iter()
                .map(|(r, _)| {
                    json!({"url": r.url, "headers": {"Authorization": r.headers[0].1}, "max_size": r.max_size,
                           "proxy": r.proxy})
                })
                .collect();
            assert_eq!(json!(reqs), script["connects"], "{ctx}");
        }
    }
}

fn event_value(e: &LiveEvent) -> Value {
    json!({
        "kind": e.kind, "text": e.text, "final": e.final_, "call_id": e.call_id, "name": e.name, "args": e.args,
        "audio": b64(&e.audio), "active": e.active, "usage": e.usage.map(|u| u.to_value()),
    })
}

fn collect(stream: starling_brain::live::base::LiveEvents, rt: &tokio::runtime::Runtime) -> Vec<Value> {
    rt.block_on(async move {
        let mut out = Vec::new();
        let mut s = stream;
        while let Some(e) = s.next().await {
            match e {
                Ok(e) => out.push(event_value(&e)),
                Err(e) => out.push(json!({"raised": err_value(&e)})),
            }
        }
        out
    })
}

#[test]
fn realtime_events_match() {
    let rt = rt();
    for key in ["openai", "qwen"] {
        let rows = fixture()["wire"][key]["events"].as_array().unwrap();
        for c in rows {
            let b = Arc::new(realtime(key, &json!({})));
            let frames: Vec<String> = c["frames"]
                .as_array()
                .unwrap()
                .iter()
                .map(|f| f.as_str().unwrap().to_string())
                .collect();
            let code = c["close_code"].as_u64().unwrap_or(1006) as u16;
            b.set_ws(Some(FakeWs::new(frames, code)));
            let got = collect(b.events(), &rt);
            assert_same(&json!(got), &c["events"], &format!("{key} {}", c["frames"]));
        }
        assert!(rows.len() > 15);
    }
    for c in fixture()["wire"]["openai"]["usage_from"].as_array().unwrap() {
        match starling_brain::live::openai::usage_from(&from_value(&c["u"])) {
            Ok(u) => assert_eq!(json!(u.fields()), c["out"], "{c}"),
            Err(e) => assert_eq!(err_value(&e), json!({"error": c["error"], "message": c["message"]})),
        }
    }
}

#[test]
fn gemini_matches() {
    let rt = rt();
    let g = &fixture()["wire"]["gemini"];
    for c in g["usage_from"].as_array().unwrap() {
        match starling_brain::live::gemini::usage_from(&from_value(&c["u"])) {
            Ok(u) => assert_eq!(json!(u.fields()), c["out"], "{c}"),
            Err(e) => assert_eq!(err_value(&e), json!({"error": c["error"], "message": c["message"]})),
        }
    }
    for c in g["events"].as_array().unwrap() {
        let b = Arc::new(
            GeminiLiveBackend::new("gemini-4-live", Some("k"), "https://x", GeminiOptions::default()).unwrap(),
        );
        let msgs = c["messages"].as_array().unwrap().iter().map(from_value).collect();
        b.set_session(Some(StubGemini::new(msgs, c["end"].as_str().unwrap())));
        let got = collect(b.events(), &rt);
        assert_same(&json!(got), &c["events"], &format!("{}", c["messages"]));
    }
    for c in g["construct"].as_array().unwrap() {
        let kw = &c["kw"];
        let mut o = GeminiOptions::default();
        if kw.get("silence_ms").is_some() {
            o.silence_ms = kw["silence_ms"].as_i64();
        }
        if let Some(p) = kw["proactive_video"].as_bool() {
            o.proactive_video = p;
        }
        if kw.get("thinking_level").is_some() {
            o.thinking_level = kw["thinking_level"].as_str().map(str::to_string);
        }
        if kw.get("media_resolution").is_some() {
            o.media_resolution = kw["media_resolution"].as_str().map(str::to_string);
        }
        let b = GeminiLiveBackend::new(
            kw["model"].as_str().unwrap_or("gemini-4-live"),
            Some("k"),
            kw["base_url"]
                .as_str()
                .unwrap_or(starling_brain::live::gemini::DEFAULT_BASE_URL),
            o,
        )
        .unwrap();
        assert_eq!(
            (b.name.as_str(), b.model.as_str()),
            (c["name"].as_str().unwrap(), c["model"].as_str().unwrap())
        );
        assert_eq!(b.base_url, c["base_url"].as_str().unwrap());
        assert_eq!(b.max_fps(), c["max_fps"].as_f64().unwrap());
        assert_eq!(b.audio_rate(), c["audio_rate"].as_i64().unwrap());
        assert_eq!(b.prefers_crops(), c["prefers_crops"].as_bool().unwrap());
        let cfg = &b.config;
        assert_same(
            &json!({"input_audio_transcription": cfg.input_audio_transcription,
                    "silence_duration_ms": cfg.silence_duration_ms, "proactive_video": cfg.proactive_video,
                    "thinking_level": cfg.thinking_level, "media_resolution": cfg.media_resolution,
                    "max_reconnects": cfg.max_reconnects}),
            &c["config"],
            "config",
        );
        assert_eq!((b.reconnects(), b.idle_s()), (0, 0.0));
    }
    assert_eq!(g["default_base_url"], starling_brain::live::gemini::DEFAULT_BASE_URL);
    let e = GeminiLiveBackend::new("m", None, "https://x", GeminiOptions::default())
        .err()
        .unwrap();
    assert_eq!(e.message, g["no_key"].as_str().unwrap());

    // Sends through the session.
    let sends = &g["sends"];
    let b = GeminiLiveBackend::new("gemini-4-live", Some("k"), "https://x", GeminiOptions::default()).unwrap();
    let s = StubGemini::new(vec![], "closed");
    s.frames.lock().unwrap().extend([true, false, true]);
    b.set_session(Some(s.clone()));
    let pcm = unb64(&sends["pcm"]);
    rt.block_on(async {
        b.send_audio(&pcm, 24000).await.unwrap();
        b.send_audio(&pcm, 16000).await.unwrap();
        let mut oks = Vec::new();
        for _ in 0..3 {
            oks.push(b.send_frame(&Frame::new(b"f".to_vec(), 2, 2, 0.0), "").await.unwrap());
        }
        assert_eq!(json!(oks), sends["frame_oks"]);
        b.send_text("note").await.unwrap();
        b.send_tool_result("c1", "act", &json!({"ok": true})).await.unwrap();
    });
    let audio: Vec<Value> = s
        .audio
        .lock()
        .unwrap()
        .iter()
        .map(|(p, r)| json!([b64(p), {"sample_rate": r}]))
        .collect();
    assert_eq!(json!(audio), sends["audio"]);
    assert_eq!(b.frames_sent(), sends["frames_sent"].as_i64().unwrap());
    let waits: Vec<Value> = s
        .frame_waits
        .lock()
        .unwrap()
        .iter()
        .map(|w| json!({"wait": w}))
        .collect();
    assert_eq!(json!(waits), sends["frame_kwargs"]);
    assert_eq!(json!([[s.texts.lock().unwrap()[0]]]), sends["text"]);
    assert_eq!(json!([[s.tools.lock().unwrap()[0]]]), sends["tool"]);
}

#[test]
fn make_backend_matches() {
    for c in fixture()["wire"]["make_backend"].as_array().unwrap() {
        let keyed = c["keyed"].as_bool().unwrap_or(false);
        let key = |v: &str| keyed.then(|| format!("key-{v}"));
        let url = |v: &str| {
            Ok(if keyed && v == "dashscope" {
                "https://dash.test/api-ws/v1".to_string()
            } else {
                String::new()
            })
        };
        let got = make_backend_with(c["spec"].as_str(), &key, &url, MakeOptions::default());
        match got {
            Ok(b) => {
                assert_eq!(b.name(), c["name"].as_str().unwrap(), "{c}");
                assert_eq!(b.model(), c["model"].as_str().unwrap(), "{c}");
            }
            Err(e) => assert_eq!(
                err_value(&e),
                json!({"error": c["error"], "message": c["message"]}),
                "{c}"
            ),
        }
    }
}

// ----------------------------------------------------------------------------------------------------------- agent

#[test]
fn act_outcomes_match() {
    let a = &fixture()["agent"];
    for c in a["act_failed"].as_array().unwrap() {
        assert_eq!(
            act_failed(c["status"].as_str().unwrap()),
            c["out"].as_bool().unwrap(),
            "{c}"
        );
    }
    for c in a["trailing_group"].as_array().unwrap() {
        assert_eq!(json!(trailing_group(c["text"].as_str().unwrap())), c["out"], "{c}");
    }
    let k = &a["consts"];
    assert_eq!(
        k["raw_tolerance_px"].as_i64().unwrap(),
        starling_brain::live::agent::RAW_TOLERANCE_PX
    );
    assert_eq!(json!(starling_brain::live::agent::ACT_FAIL), k["act_fail"]);
    let mut rv = starling_brain::live::agent::ref_verbs();
    rv.sort();
    assert_eq!(json!(rv), k["ref_verbs"]);
    // Recorded on Linux: sys.platform is not win32.
    assert_eq!(
        starling_brain::live::agent::live_prompt(),
        k["prompt"].as_str().unwrap()
    );
    let t: Vec<Value> = tools()
        .iter()
        .map(|t| json!({"name": t.name, "description": t.description, "parameters": t.parameters}))
        .collect();
    assert_eq!(json!(t), k["tools"]);
}

fn gray_of(img: &starling_brain::capture::gate::Image) -> Vec<u8> {
    img.convert(starling_brain::capture::gate::Mode::L).data
}

#[test]
fn decode_and_diff_box_match() {
    let a = &fixture()["agent"];
    let images = a["images"].as_object().unwrap();
    let mut decoded = std::collections::HashMap::new();
    let mut exact = 0;
    for (key, im) in images {
        let img = decode_rgb(&unb64(&im["jpeg"])).unwrap();
        assert_eq!(
            (img.width as i64, img.height as i64),
            (im["w"].as_i64().unwrap(), im["h"].as_i64().unwrap())
        );
        if gray_of(&img) == unb64(&im["gray"]) {
            exact += 1;
        }
        decoded.insert(key.clone(), img);
    }
    // Every baseline JPEG decodes to Pillow's pixels; the progressive one goes through zune-jpeg.
    assert!(exact >= images.len() - 1, "{exact} of {}", images.len());
    // diff_box on Pillow's own decoded pixels: the change boxes are the Python's to the pixel.
    let pillow = |key: &str| {
        let im = &images[key];
        starling_brain::capture::gate::Image::from_raw(
            starling_brain::capture::gate::Mode::L,
            im["w"].as_u64().unwrap() as u32,
            im["h"].as_u64().unwrap() as u32,
            unb64(&im["gray"]),
        )
        .unwrap()
        .convert(starling_brain::capture::gate::Mode::Rgb)
    };
    for c in a["diff_box"].as_array().unwrap() {
        let prev = c["prev"].as_str().map(pillow);
        let cur = pillow(c["cur"].as_str().unwrap());
        let (frac, bx) = diff_box(prev.as_ref(), &cur, c["threshold"].as_u64().unwrap() as u8);
        assert_eq!(frac, c["frac"].as_f64().unwrap(), "{c}");
        assert_eq!(bx.map_or(Value::Null, |b| json!([b.0, b.1, b.2, b.3])), c["box"], "{c}");
    }
    for c in a["crops"].as_array().unwrap() {
        let img = decoded[c["image"].as_str().unwrap()].clone();
        let f = Frame::new(
            unb64(&images[c["image"].as_str().unwrap()]["jpeg"]),
            img.width as i64,
            img.height as i64,
            3.5,
        )
        .with_seq(4)
        .with_meta(json!({"a": 1}).as_object().unwrap().clone());
        let b = c["box"].as_array().unwrap();
        let bx = (
            b[0].as_i64().unwrap(),
            b[1].as_i64().unwrap(),
            b[2].as_i64().unwrap(),
            b[3].as_i64().unwrap(),
        );
        match crop_frame(&f, &img, bx) {
            Ok((frame, note)) => {
                assert_eq!(note, c["note"].as_str().unwrap());
                assert_eq!(
                    (frame.width, frame.height, frame.seq),
                    (c["w"].as_i64().unwrap(), c["h"].as_i64().unwrap(), 4)
                );
                assert_eq!(frame.t, 3.5);
                assert_eq!(Value::Object(frame.meta.snapshot()), c["meta"]);
                let back = decode_rgb(&frame.jpeg).unwrap();
                assert_eq!((back.width as i64, back.height as i64), (frame.width, frame.height));
            }
            Err(e) => assert_eq!(err_value(&e), json!({"error": c["error"], "message": c["message"]})),
        }
    }
}

#[test]
fn frames_loop_matches() {
    let rt = rt();
    let a = &fixture()["agent"];
    let loop_fx = &a["frames_loop"];
    let images = a["images"].as_object().unwrap();
    let frames: Vec<Frame> = loop_fx["frames"]
        .as_array()
        .unwrap()
        .iter()
        .enumerate()
        .map(|(i, k)| {
            Frame::new(unb64(&images[k.as_str().unwrap()]["jpeg"]), 320, 160, (i + 1) as f64).with_seq(i as i64 + 1)
        })
        .collect();
    for run in loop_fx["runs"].as_array().unwrap() {
        let s = StubSession::new(true, false);
        *s.scripted_frames.lock().unwrap() = Some((frames.clone().into(), frames.clone().into()));
        let backend =
            Arc::new(OpenAIRealtimeBackend::new("m", Some("k"), "https://x", RealtimeOptions::default()).unwrap());
        backend.set_keep_images(run["keep_images"].as_u64().unwrap() as usize);
        let ws = FakeWs::new(vec![], 1006);
        backend.set_ws(Some(ws.clone()));
        let agent = LiveAgent::new(s.clone(), backend.clone(), None, None, LiveAgentOptions::default());
        agent.set_frame_gap(Some(Arc::new(|| 0.0)));
        let a2 = agent.clone();
        rt.block_on(async move {
            let _ = tokio::time::timeout(std::time::Duration::from_millis(1500), a2.frames_loop()).await;
        });
        let msgs: Vec<Value> = ws
            .sent()
            .iter()
            .map(|m| {
                let m: Value = serde_json::from_str(m).unwrap();
                if m["type"] == "conversation.item.delete" {
                    json!(["delete", m["item_id"]])
                } else {
                    let content = m["item"]["content"].as_array().unwrap();
                    let crop = content[0]["type"] == "input_text";
                    json!([
                        "create",
                        m["item"]["id"],
                        if crop { "C" } else { "F" },
                        if crop { content[0]["text"].clone() } else { Value::Null },
                        if crop {
                            Value::Null
                        } else {
                            content.last().unwrap()["image_url"].clone()
                        }
                    ])
                }
            })
            .collect();
        assert_eq!(json!(msgs), run["messages"], "keep {}", run["keep_images"]);
        let st = agent.state();
        assert_eq!(st.metrics.frames_sent, run["frames_sent"].as_i64().unwrap());
        assert_eq!(st.metrics.crops_sent, run["crops_sent"].as_i64().unwrap());
        assert_eq!(st.metrics.frames_skipped, run["frames_skipped"].as_i64().unwrap());
    }
}

fn live_event(e: &Value) -> LiveEvent {
    let mut ev = LiveEvent::new(e["kind"].as_str().unwrap())
        .with_text(e["text"].as_str().unwrap())
        .with_final(e["final"].as_bool().unwrap())
        .with_call(
            e["call_id"].as_str().unwrap(),
            e["name"].as_str().unwrap(),
            e["args"].clone(),
        )
        .with_audio(unb64(&e["audio"]))
        .with_active(e["active"].as_bool().unwrap());
    if let Value::Object(u) = &e["usage"] {
        let n = |k: &str| u[k].as_i64().unwrap();
        ev.usage = Some(Usage::new(
            n("in_text"),
            n("in_audio"),
            n("in_image"),
            n("out_text"),
            n("out_audio"),
        ));
    }
    ev
}

#[test]
fn agent_runs_match() {
    let rt = rt();
    let mut steps_checked = 0;
    for run in fixture()["agent"]["runs"].as_array().unwrap() {
        let name = run["name"].as_str().unwrap();
        let s = StubSession::new(run["held"].as_bool().unwrap(), true);
        let backend = Arc::new(FakeLiveBackend::new("fixture", None, 300, 0.0));
        let resolver = StubResolver::new(fixture_cands());
        let decider = Arc::new(StubDecider::default());
        let opts = LiveAgentOptions {
            speak: run["speak"].as_bool().unwrap(),
            ..LiveAgentOptions::default()
        };
        let agent = LiveAgent::new(
            s.clone(),
            backend.clone(),
            Some(resolver.clone()),
            Some(decider.clone()),
            opts,
        );
        for (i, st) in run["steps"].as_array().unwrap().iter().enumerate() {
            let mark = {
                let r = s.rec();
                (
                    r.emitted.len(),
                    r.acted.len(),
                    backend.results().len(),
                    agent.state().trace.len(),
                    resolver.finds.lock().unwrap().len(),
                )
            };
            if let Some(tool) = st["tool"].as_str() {
                let ev = LiveEvent::new("tool_call").with_call(format!("c{i}"), tool, st["args"].clone());
                rt.block_on(agent.tool(&ev));
            } else {
                rt.block_on(agent.on_event(live_event(&st["event"])));
            }
            let ctx = format!("{name} step {i}: {}", st.get("tool").unwrap_or(&st["event"]));
            let r = s.rec();
            let replies: Vec<Value> = backend.results()[mark.2..].iter().map(|(n, r)| json!([n, r])).collect();
            assert_same(&json!(replies), &st["replies"], &ctx);
            assert_same(&json!(r.emitted[mark.0..]), &st["emitted"], &ctx);
            assert_eq!(json!(r.acted[mark.1..]), st["acted"], "{ctx}");
            let state = agent.state();
            assert_same(&json!(state.trace[mark.3..]), &st["trace"], &ctx);
            // find(target=None): the Python hands None to the resolver, which then raises; here the error comes first.
            if !st["args"]["target"].is_null() || st["args"].get("target").is_none() {
                assert_same(&json!(resolver.finds.lock().unwrap()[mark.4..]), &st["finds"], &ctx);
            }
            assert_eq!(state.user_text, st["user_text"].as_str().unwrap(), "{ctx}");
            assert_eq!(state.agent_text, st["agent_text"].as_str().unwrap(), "{ctx}");
            assert_same(&json!(state.last_act_t), &st["last_act_t"], &ctx);
            steps_checked += 1;
        }
        rt.block_on(async {
            for h in agent.task_handles() {
                h.wait().await;
            }
        });
        let state = agent.state();
        let refs: Map<String, Value> = state
            .refs
            .iter()
            .map(|(k, f)| (k.clone(), resolve::found_value(f)))
            .collect();
        assert_same(&Value::Object(refs), &run["refs"], name);
        let m = &state.metrics;
        assert_same(&json!(m.tool_calls), &run["metrics"]["tool_calls"], name);
        assert_eq!(m.decisions, run["metrics"]["decisions"].as_i64().unwrap());
        assert_eq!(m.interrupts, run["metrics"]["interrupts"].as_i64().unwrap());
        assert_eq!(json!(m.errors), run["metrics"]["errors"]);
        assert_same(&json!(m.speech_events), &run["metrics"]["speech_events"], name);
        assert_eq!(m.usage.to_value(), run["metrics"]["usage"]);
        assert_eq!(json!(*decider.asked.lock().unwrap()), run["decider"], "{name}");
        let r = s.rec();
        assert_eq!(r.turns, run["turns"].as_i64().unwrap(), "{name}");
        assert_eq!(json!(r.started), run["started"]);
        assert_eq!(r.stops, run["stops"].as_i64().unwrap());
        assert_eq!(r.published, run["published"].as_i64().unwrap());
        // A non-str text reaches the task list as its str() here (the Python stores the object).
        let added: Vec<Value> = run["tasks_added"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| match v {
                Value::String(_) => v.clone(),
                other => Value::String(pyjson::py_str(&from_value(other))),
            })
            .collect();
        assert_eq!(json!(r.added), json!(added));
    }
    assert!(steps_checked > 80, "{steps_checked}");
}

#[test]
fn delegate_summary_and_pacing_match() {
    let rt = rt();
    let a = &fixture()["agent"];
    // Delegate: the planner's note goes back to the model when the job ends.
    let s = StubSession::new(true, true);
    let backend = Arc::new(FakeLiveBackend::new("fixture", None, 300, 0.0));
    let agent = LiveAgent::new(
        s.clone(),
        backend.clone(),
        Some(StubResolver::new(fixture_cands())),
        Some(Arc::new(StubDecider::default())),
        LiveAgentOptions::default(),
    );
    let r = rt.block_on(agent.dispatch("task", &json!({"op": "delegate", "text": "research cats"})));
    assert_same(&r, &a["delegate"]["result"], "delegate");
    rt.block_on(async {
        for h in agent.task_handles() {
            h.wait().await;
        }
    });
    let notes: Vec<Value> = backend.drain().iter().map(event_value).collect();
    assert_same(&json!(notes), &a["delegate"]["backend_events"], "notes");
    assert_eq!(json!(s.rec().started), a["delegate"]["started"]);

    for c in a["summary"].as_array().unwrap() {
        let s = StubSession::new(true, true);
        let backend = Arc::new(FakeLiveBackend::new(c["model"].as_str().unwrap(), None, 300, 0.0));
        let stats = Arc::new(FixedStats(json!({"ax": 3, "ax_choice": 1, "grounder": 2, "miss": 4})));
        let agent = LiveAgent::new(s, backend, Some(stats), None, LiveAgentOptions::default());
        {
            let mut st = agent.state();
            let m = &mut st.metrics;
            m.started_t = 12.5 - c["minutes"].as_f64().unwrap() * 60.0;
            m.frames_sent = c["frames_sent"].as_i64().unwrap();
            m.crops_sent = 3;
            m.audio_s = 61.25;
            m.tool_calls = vec![json!({}); 4];
            let u: Vec<i64> = c["usage"]
                .as_array()
                .unwrap()
                .iter()
                .map(|x| x.as_i64().unwrap())
                .collect();
            m.usage = Usage::new(u[0], u[1], u[2], u[3], u[4]);
            m.decisions = 2;
            m.interrupts = 1;
            m.errors = c["errors"]
                .as_array()
                .unwrap()
                .iter()
                .map(|e| e.as_str().unwrap().to_string())
                .collect();
        }
        assert_same(&agent.summary(), &c["out"], &format!("{c}"));
    }

    for c in a["frame_gap"].as_array().unwrap() {
        let s = StubSession::new(true, true);
        let backend = Arc::new(FakeLiveBackend::new("fixture", None, 300, 0.0));
        let s2 = s.clone();
        let s = s2;
        backend.set_max_fps(c["max_fps"].as_f64().unwrap());
        let opts = LiveAgentOptions {
            idle_gap_s: c["idle_gap_s"].as_f64().unwrap(),
            ..LiveAgentOptions::default()
        };
        let agent = LiveAgent::new(s.clone(), backend, None, None, opts);
        {
            let mut st = agent.state();
            st.last_voice_t = 12.5 - c["voice_ago"].as_f64().unwrap();
            st.last_tool_t = 12.5 - c["tool_ago"].as_f64().unwrap();
        }
        let gap = if c["tasks"].as_bool().unwrap() {
            // A running tool counts as busy: hold one open while reading the gap.
            let act: ActFn = Arc::new(|_| Box::pin(std::future::pending()));
            *s.act.lock().unwrap() = Some(act);
            rt.block_on(async {
                agent
                    .on_event(LiveEvent::new("tool_call").with_call("hold", "act", json!({"lines": ["press tab"]})))
                    .await;
                let gap = agent.frame_gap();
                for h in agent.cancel_tools() {
                    h.wait().await;
                }
                gap
            })
        } else {
            agent.frame_gap()
        };
        assert_eq!(gap, c["out"].as_f64().unwrap(), "{c}");
    }

    let script: Vec<Value> = fixture_script()
        .iter()
        .map(|turn| json!(turn.iter().map(|(n, a)| json!([n, a])).collect::<Vec<_>>()))
        .collect();
    assert_eq!(json!(script), a["fake_script"]);
}
