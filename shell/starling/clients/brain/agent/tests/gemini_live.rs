//! providers::gemini_live held to tests/fixtures/gemini_live.json (docs/starling-port/recorders/gemini_live.py, from
//! Starling's providers/gemini_live.py): the WebSocket URL, every setup message, message decoding, GeminiLiveSession
//! over scripted sockets (each call's result or error, every frame sent, the connects, the closes, the state, the
//! timing and the callbacks) and GeminiLiveProvider.stream. Then the Gemini Live tests of tests/test_gemini_providers.py.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

use base64::Engine;
use starling_brain::decide::structured::dumps;
use starling_brain::live::base::{BoxFut, PyErr};
use starling_brain::live::openai::{WsConnection, WsConnector, WsError, WsRequest};
use starling_brain::providers::base::{Frame, Message, Provider, StreamChunk, TimingCell, ToolSpec};
use starling_brain::providers::gemini_live::{
    self as gl, Clock, GeminiLiveProvider, GeminiLiveSession, LiveInputs, LiveSessionConfig, LiveSessionState,
    SessionOptions, Sleep, build_setup_message, build_ws_url, decode_ws_message,
};
use starling_brain::providers::pyjson::Py;
use futures_util::StreamExt;
use serde_json::{Value, json};

fn fixture() -> &'static Value {
    static F: std::sync::OnceLock<Value> = std::sync::OnceLock::new();
    F.get_or_init(|| {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/gemini_live.json");
        serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
    })
}

fn rt() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
}

fn b64(s: &str) -> Vec<u8> {
    base64::engine::general_purpose::STANDARD.decode(s).unwrap()
}

fn b64e(b: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(b)
}

fn tools(name: &str) -> Vec<ToolSpec> {
    match name {
        "none" => vec![],
        "one" => vec![ToolSpec::new("act", "Execute an action")],
        "params" => vec![
            ToolSpec::new("act", "Run lines").with_parameters(
                json!({"type": "object", "properties": {"lines": {"type": "array"}}, "required": ["lines"]}),
            ),
            ToolSpec::new("find", "Find").with_parameters(json!({"type": "object"})),
        ],
        other => panic!("{other}"),
    }
}

fn opt_i(v: &Value) -> Option<i64> {
    v.as_i64()
}

fn opt_s(v: &Value) -> Option<String> {
    v.as_str().map(str::to_string)
}

/// `LiveSessionConfig(**kw)`
fn config_from(kw: &Value) -> LiveSessionConfig {
    let mut c = LiveSessionConfig::default();
    let Some(kw) = kw.as_object() else {
        return c;
    };
    for (k, v) in kw {
        match k.as_str() {
            "response_modalities" => {
                c.response_modalities = v
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|m| m.as_str().unwrap().into())
                    .collect();
            }
            "output_audio_transcription" => c.output_audio_transcription = v.as_bool().unwrap(),
            "input_audio_transcription" => c.input_audio_transcription = v.as_bool().unwrap(),
            "audio_sample_rate" => c.audio_sample_rate = v.as_i64().unwrap(),
            "max_fps" => c.max_fps = v.as_f64().unwrap(),
            "enable_context_compression" => c.enable_context_compression = v.as_bool().unwrap(),
            "compression_trigger_tokens" => c.compression_trigger_tokens = opt_i(v),
            "compression_target_tokens" => c.compression_target_tokens = opt_i(v),
            "enable_session_resumption" => c.enable_session_resumption = v.as_bool().unwrap(),
            "activity_handling" => c.activity_handling = v.as_str().unwrap().into(),
            "disable_automatic_vad" => c.disable_automatic_vad = v.as_bool().unwrap(),
            "silence_duration_ms" => c.silence_duration_ms = opt_i(v),
            "prefix_padding_ms" => c.prefix_padding_ms = opt_i(v),
            "turn_coverage" => c.turn_coverage = opt_s(v),
            "media_resolution" => c.media_resolution = opt_s(v),
            "thinking_level" => c.thinking_level = opt_s(v),
            "proactive_video" => c.proactive_video = v.as_bool().unwrap(),
            "max_reconnects" => c.max_reconnects = v.as_i64().unwrap(),
            "recv_timeout_s" => c.recv_timeout_s = v.as_f64().unwrap(),
            other => panic!("config field {other}"),
        }
    }
    c
}

/// Equal text, or equal JSON where the order came from a serde_json value (a setup's tool schemas; a tool response the
/// test read from the fixture).
fn same_frame(got: &str, want: &str) -> bool {
    if got == want {
        return true;
    }
    (want.contains("\"parameters\"") || want.contains("\"toolResponse\""))
        && serde_json::from_str::<Value>(got).ok() == serde_json::from_str::<Value>(want).ok()
}

fn assert_frames(ctx: &str, got: &[Vec<String>], want: &Value) {
    let want: Vec<Vec<String>> = serde_json::from_value(want.clone()).unwrap();
    assert_eq!(got.len(), want.len(), "{ctx}: sockets\n got {got:?}\nwant {want:?}");
    for (i, (g, w)) in got.iter().zip(&want).enumerate() {
        assert_eq!(g.len(), w.len(), "{ctx}: socket {i} frames\n got {g:#?}\nwant {w:#?}");
        for (j, (a, b)) in g.iter().zip(w).enumerate() {
            assert!(same_frame(a, b), "{ctx}: socket {i} frame {j}\n got {a}\nwant {b}");
        }
    }
}

// ------------------------------------------------------------------------------------------------- scripted sockets

/// The recorder's FakeWS: `{"msg"}` / `{"bytes"}` items are received, `{"close": [code, reason]}` raises
/// ConnectionClosed (no code: 1006), `{"block"}` and an empty script block.
struct ScriptWs {
    index: usize,
    items: Mutex<VecDeque<Value>>,
    sent: Mutex<Vec<String>>,
    log: Arc<Mutex<Vec<Value>>>,
}

impl WsConnection for ScriptWs {
    fn send(&self, text: String) -> BoxFut<'_, Result<(), PyErr>> {
        self.sent.lock().unwrap().push(text);
        Box::pin(async { Ok(()) })
    }

    fn recv(&self) -> BoxFut<'_, Result<String, WsError>> {
        let item = self.items.lock().unwrap().pop_front();
        Box::pin(async move {
            let Some(item) = item else {
                return std::future::pending().await;
            };
            if let Some(m) = item.get("msg").or_else(|| item.get("bytes")) {
                return Ok(m.as_str().unwrap().to_string());
            }
            if let Some(c) = item.get("close") {
                let code = c[0].as_u64().map_or(1006, |c| c as u16);
                return Err(WsError::Closed(code, c[1].as_str().unwrap().to_string()));
            }
            assert!(item.get("block").is_some(), "{item}");
            std::future::pending().await
        })
    }

    fn close(&self) -> BoxFut<'_, Result<(), PyErr>> {
        self.log.lock().unwrap().push(json!(["closed", self.index]));
        Box::pin(async { Ok(()) })
    }
}

#[derive(Clone, Default)]
struct Net {
    scripts: Arc<Mutex<VecDeque<Value>>>,
    sockets: Arc<Mutex<Vec<Arc<ScriptWs>>>>,
    connects: Arc<Mutex<Vec<WsRequest>>>,
    log: Arc<Mutex<Vec<Value>>>,
}

impl Net {
    fn new(scripts: &Value) -> Net {
        let net = Net::default();
        net.scripts
            .lock()
            .unwrap()
            .extend(scripts.as_array().unwrap().iter().cloned());
        net
    }

    fn connector(&self) -> WsConnector {
        let net = self.clone();
        Arc::new(move |req: WsRequest| {
            let net = net.clone();
            Box::pin(async move {
                net.connects.lock().unwrap().push(req);
                let script = net
                    .scripts
                    .lock()
                    .unwrap()
                    .pop_front()
                    .unwrap_or_else(|| json!({"items": []}));
                if let Some(e) = script.get("connect_error") {
                    return Err(PyErr::new("OSError", e.as_str().unwrap()));
                }
                let mut sockets = net.sockets.lock().unwrap();
                let ws = Arc::new(ScriptWs {
                    index: sockets.len(),
                    items: Mutex::new(script["items"].as_array().unwrap().iter().cloned().collect()),
                    sent: Mutex::new(Vec::new()),
                    log: net.log.clone(),
                });
                sockets.push(ws.clone());
                Ok(ws as Arc<dyn WsConnection>)
            })
        })
    }

    fn sent(&self) -> Vec<Vec<String>> {
        self.sockets
            .lock()
            .unwrap()
            .iter()
            .map(|s| s.sent.lock().unwrap().clone())
            .collect()
    }

    fn assert_connects(&self, ctx: &str, want: &Value) {
        let got = self.connects.lock().unwrap().clone();
        let want = want.as_array().unwrap();
        assert_eq!(got.len(), want.len(), "{ctx}: connects");
        for (g, w) in got.iter().zip(want) {
            assert_eq!(g.url, w["url"].as_str().unwrap(), "{ctx}: url");
            let headers: serde_json::Map<String, Value> = g
                .headers
                .iter()
                .map(|(k, v)| (k.clone(), Value::String(v.clone())))
                .collect();
            assert_eq!(Value::Object(headers), w["headers"], "{ctx}: headers");
            assert_eq!(g.proxy.map_or(Value::Null, Value::Bool), w["proxy"], "{ctx}: proxy");
            assert_eq!(g.url.starts_with("wss://"), w["tls"].as_bool().unwrap(), "{ctx}: tls");
            assert_eq!(g.max_size, gl::MAX_MESSAGE);
        }
    }
}

/// A clock the sleeps move (the recorder patches `asyncio.sleep`).
fn fake_time(start: f64) -> (Arc<Mutex<f64>>, Clock, Sleep) {
    let t = Arc::new(Mutex::new(start));
    let c = t.clone();
    let clock: Clock = Arc::new(move || *c.lock().unwrap());
    let c = t.clone();
    let sleep: Sleep = Arc::new(move |dt| {
        *c.lock().unwrap() += dt;
        Box::pin(tokio::task::yield_now())
    });
    (t, clock, sleep)
}

fn callbacks_log() -> (Arc<Mutex<Vec<Value>>>, gl::OnAudio, gl::OnText, gl::OnInterrupt) {
    let log = Arc::new(Mutex::new(Vec::new()));
    let l = log.clone();
    let on_audio: gl::OnAudio = Arc::new(move |b| l.lock().unwrap().push(json!(["audio", b64e(b)])));
    let l = log.clone();
    let on_text: gl::OnText = Arc::new(move |t| l.lock().unwrap().push(json!(["input", t])));
    let l = log.clone();
    let on_interrupt: gl::OnInterrupt = Arc::new(move || l.lock().unwrap().push(json!(["interrupt"])));
    (log, on_audio, on_text, on_interrupt)
}

fn err_value(e: &PyErr) -> Value {
    json!({"error": e.type_name, "message": e.message})
}

fn timing_value(t: &TimingCell) -> Value {
    let t = t.get();
    json!([
        t.input_tokens,
        t.output_tokens,
        t.first_token_at.is_some(),
        t.done_at.is_some(),
        t.headers_at.is_some()
    ])
}

async fn run_op(session: &GeminiLiveSession, time: &Arc<Mutex<f64>>, op: &Value, timing: &TimingCell) -> Value {
    let name = op[0].as_str().unwrap();
    let unit = |r: Result<(), PyErr>| r.map(|()| Value::Null);
    let r: Result<Value, PyErr> = match name {
        "connect" => unit(session.connect(Some(timing)).await),
        "recv" => match tokio::time::timeout(std::time::Duration::from_secs(2), session.recv_message()).await {
            Ok(r) => r.map(|m| Value::String(dumps(&Py::Dict(m)))),
            Err(_) => Err(PyErr::new("TimeoutError", "")),
        },
        "audio" => unit(session.send_audio(&b64(op[1].as_str().unwrap()), op[2].as_i64()).await),
        "audio_end" => unit(session.send_audio_end().await),
        "frame" => {
            let frame = Frame::new(b64(op[1].as_str().unwrap()), 4, 4, 0.0);
            session
                .send_frame(&frame, op[2].as_bool().unwrap())
                .await
                .map(Value::Bool)
        }
        "text" => unit(session.send_text(op[1].as_str().unwrap()).await),
        "client_content" => {
            let msgs: Vec<Message> = op[1]
                .as_array()
                .unwrap()
                .iter()
                .map(|m| Message::new(m[0].as_str().unwrap(), m[1].as_str().unwrap()))
                .collect();
            unit(session.send_client_content(&msgs, op[2].as_bool().unwrap()).await)
        }
        "tool_response" => unit(session.send_tool_response(op[1].as_array().unwrap()).await),
        "cancel" => {
            session.cancel().await;
            Ok(Value::Null)
        }
        "reset_cancel" => {
            session.reset_cancel();
            Ok(Value::Null)
        }
        "turn" => {
            let cancel_after_first = op.get(1).and_then(Value::as_str) == Some("cancel_after_first");
            let mut out = vec![];
            let mut turn = session.receive_turn(Some(timing));
            let mut result = Ok(());
            while let Some(d) = turn.next().await {
                match d {
                    Ok(d) => out.push(Value::String(d)),
                    Err(e) => {
                        result = Err(e);
                        break;
                    }
                }
                if cancel_after_first {
                    session.cancel().await;
                }
            }
            result.map(|()| Value::Array(out))
        }
        "reconnect" => session.reconnect(None).await.map(Value::Bool),
        "close" => {
            session.close().await;
            Ok(Value::Null)
        }
        "advance" => {
            *time.lock().unwrap() += op[1].as_f64().unwrap();
            Ok(Value::Null)
        }
        other => panic!("{other}"),
    };
    match r {
        Ok(v) => json!({"out": v}),
        Err(e) => err_value(&e),
    }
}

#[test]
fn consts_and_config_defaults() {
    let c = &fixture()["consts"];
    assert_eq!(c["default_model"], gl::DEFAULT_MODEL);
    assert_eq!(c["default_base_url"], gl::DEFAULT_BASE_URL);
    assert_eq!(c["rate"], gl::DEFAULT_AUDIO_SAMPLE_RATE);
    assert_eq!(c["max_video_fps"].as_f64().unwrap(), gl::MAX_VIDEO_FPS);
    assert_eq!(c["ttl"].as_f64().unwrap(), gl::RESUMPTION_HANDLE_TTL_S);
    assert_eq!(c["recv_timeout"].as_f64().unwrap(), gl::DEFAULT_RECV_TIMEOUT_S);
    assert_eq!(config_from(&c["config_defaults"]), LiveSessionConfig::default());
}

#[test]
fn ws_urls() {
    let cases = fixture()["urls"].as_array().unwrap();
    for case in cases {
        let base = case["base"].as_str().unwrap();
        assert!(case.get("error").is_none(), "{case}");
        assert_eq!(build_ws_url(base), case["out"].as_str().unwrap(), "{base}");
    }
    assert_eq!(cases.len(), 18);
}

#[test]
fn setup_messages() {
    let cases = fixture()["setups"].as_array().unwrap();
    for case in cases {
        let cfg = config_from(&case["config"]);
        let msg = build_setup_message(
            case["model"].as_str().unwrap(),
            &cfg,
            case["system"].as_str().unwrap(),
            &tools(case["tools"].as_str().unwrap()),
            case["max_tokens"].as_i64(),
            case["handle"].as_str(),
        );
        let got = dumps(&msg);
        assert!(same_frame(&got, case["out"].as_str().unwrap()), "{case}\n got {got}");
    }
    assert_eq!(cases.len(), 300);
}

#[test]
fn decodes() {
    for case in fixture()["decodes"].as_array().unwrap() {
        let raw = match &case["raw"] {
            Value::String(s) => Ok(s.clone()),
            other => starling_brain::live::ws::utf8_decode(&b64(other["b64"].as_str().unwrap())),
        };
        let got = match raw.and_then(|r| decode_ws_message(&r)) {
            Ok(d) => json!({"out": dumps(&Py::Dict(d))}),
            Err(e) => err_value(&e),
        };
        let mut want = case.clone();
        want.as_object_mut().unwrap().remove("raw");
        assert_eq!(got, want, "{case}");
    }
}

#[test]
fn session_scenarios() {
    let scenarios = fixture()["sessions"].as_array().unwrap();
    for sc in scenarios {
        let name = sc["name"].as_str().unwrap();
        let net = Net::new(&sc["sockets"]);
        let (time, clock, sleep) = fake_time(sc.get("clock").and_then(Value::as_f64).unwrap_or(100.0));
        let (callbacks, on_audio, on_text, on_interrupt) = callbacks_log();
        let opts = SessionOptions {
            base_url: sc
                .get("base_url")
                .and_then(Value::as_str)
                .unwrap_or(gl::DEFAULT_BASE_URL)
                .into(),
            config: config_from(sc.get("config").unwrap_or(&Value::Null)),
            system_instruction: sc.get("system").and_then(Value::as_str).unwrap_or("").into(),
            tools: tools(sc.get("tools").and_then(Value::as_str).unwrap_or("none")),
            max_tokens: sc.get("max_tokens").and_then(Value::as_i64),
            on_audio: Some(on_audio),
            on_input_transcription: Some(on_text),
            on_interrupt: Some(on_interrupt),
            clock,
            sleep,
            connector: Some(net.connector()),
            ..SessionOptions::default()
        };
        let session = GeminiLiveSession::new(
            sc.get("model").and_then(Value::as_str).unwrap_or("gemini-4-live"),
            sc.get("key").and_then(Value::as_str).unwrap_or("k"),
            opts,
        );
        let steps = sc["steps"].as_array().unwrap();
        rt().block_on(async {
            for want in steps {
                let op = &want["op"];
                let timing = TimingCell::new();
                let got = run_op(&session, &time, op, &timing).await;
                let ctx = format!("{name}: {op}");
                for key in ["out", "error", "message"] {
                    if let Some(w) = want.get(key) {
                        assert_eq!(got.get(key).unwrap_or(&Value::Null), w, "{ctx}: {key}");
                    }
                }
                assert_eq!(got.get("error").is_some(), want.get("error").is_some(), "{ctx}: {got}");
                assert_eq!(session.state().to_value(), want["state"], "{ctx}: state");
                assert_eq!(Value::Bool(session.connected()), want["connected"], "{ctx}: connected");
                assert_eq!(
                    session.last_send_at().map_or(Value::Null, |t| json!(t)),
                    want["last_send_at"],
                    "{ctx}"
                );
                assert_eq!(
                    json!(*time.lock().unwrap()),
                    json!(want["clock"].as_f64().unwrap()),
                    "{ctx}: clock"
                );
                assert_eq!(timing_value(&timing), want["timing"], "{ctx}: timing");
            }
        });
        assert_frames(name, &net.sent(), &sc["sent"]);
        net.assert_connects(name, &sc["connects"]);
        assert_eq!(
            Value::Array(callbacks.lock().unwrap().clone()),
            sc["callbacks"],
            "{name}: callbacks"
        );
        assert_eq!(
            Value::Array(net.log.lock().unwrap().clone()),
            sc["closes"],
            "{name}: closes"
        );
    }
    assert_eq!(scenarios.len(), 25);
}

fn provider_for(net: &Net, model: &str, key: Option<&str>, start: f64) -> (GeminiLiveProvider, Arc<Mutex<Vec<Value>>>) {
    let (_, clock, sleep) = fake_time(start);
    let (callbacks, on_audio, _, on_interrupt) = callbacks_log();
    let mut p = GeminiLiveProvider::new(model, key, gl::DEFAULT_BASE_URL);
    p.clock = clock;
    p.sleep = sleep;
    p.on_audio = Some(on_audio);
    p.on_interrupt = Some(on_interrupt);
    p.connector = Some(net.connector());
    (p, callbacks)
}

fn frames_of(v: Option<&Value>, size: i64) -> Vec<Frame> {
    v.map_or(vec![], |v| {
        v.as_array()
            .unwrap()
            .iter()
            .map(|f| Frame::new(b64(f.as_str().unwrap()), size, size, 0.0))
            .collect()
    })
}

#[test]
fn provider_scenarios() {
    let scenarios = fixture()["providers"].as_array().unwrap();
    for pc in scenarios {
        let name = pc["name"].as_str().unwrap();
        let net = Net::new(&pc["sockets"]);
        let key = match pc.get("key") {
            None => Some("k"),
            Some(k) => k.as_str(),
        };
        let start = pc.get("clock").and_then(Value::as_f64).unwrap_or(0.0);
        let (provider, callbacks) = provider_for(
            &net,
            pc.get("model").and_then(Value::as_str).unwrap_or("gemini-4-live"),
            key,
            start,
        );
        let messages: Vec<Message> = pc["messages"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| Message::new(m[0].as_str().unwrap(), m[1].as_str().unwrap()))
            .collect();
        let images = frames_of(pc.get("images"), 4);
        let tool_specs = tools(pc.get("tools").and_then(Value::as_str).unwrap_or("none"));
        let inputs = LiveInputs {
            audio: pc.get("audio").map(|a| {
                let chunks: Vec<Vec<u8>> = a.as_array().unwrap().iter().map(|c| b64(c.as_str().unwrap())).collect();
                futures_util::stream::iter(chunks).boxed()
            }),
            frames: pc
                .get("frames")
                .map(|_| futures_util::stream::iter(frames_of(pc.get("frames"), 2)).boxed()),
            pace_images: pc.get("pace_images").and_then(Value::as_bool),
        };
        let max_tokens = pc.get("max_tokens").and_then(Value::as_i64).unwrap_or(800);
        let (out, err) = rt().block_on(async {
            let mut out = vec![];
            let mut err = None;
            let mut s = provider.stream_live(&messages, &images, &tool_specs, max_tokens, inputs);
            while let Some(c) = s.next().await {
                match c {
                    Ok(StreamChunk::Text(t)) => out.push(Value::String(t)),
                    Ok(other) => panic!("{other:?}"),
                    Err(e) => {
                        err = Some(json!({"error": e.type_name(), "message": e.message()}));
                        break;
                    }
                }
            }
            (out, err)
        });
        assert_eq!(Value::Array(out), pc["out"], "{name}: out");
        match err {
            Some(e) => {
                assert_eq!(e["error"], pc["error"], "{name}");
                assert_eq!(e["message"], pc["message"], "{name}");
            }
            None => assert!(pc.get("error").is_none(), "{name}: {pc}"),
        }
        assert_frames(name, &net.sent(), &pc["sent"]);
        net.assert_connects(name, &pc["connects"]);
        assert_eq!(
            Value::Array(callbacks.lock().unwrap().clone()),
            pc["callbacks"],
            "{name}: callbacks"
        );
        assert_eq!(provider.state.lock().unwrap().to_value(), pc["state"], "{name}: state");
        let t = provider.timing().unwrap();
        assert_eq!(json!([t.input_tokens, t.output_tokens]), pc["timing"], "{name}: timing");
    }
    assert_eq!(scenarios.len(), 11);
}

// ------------------------------------------------------------------------------- tests/test_gemini_providers.py

fn items(msgs: &[Value]) -> Value {
    json!({"items": msgs.iter().map(|m| json!({"msg": m.to_string()})).collect::<Vec<_>>()})
}

fn setup_complete() -> Value {
    json!({"setupComplete": {}})
}

#[test]
fn test_live_ws_url_and_setup_payload() {
    assert_eq!(
        build_ws_url("https://generativelanguage.googleapis.com/v1beta"),
        "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    );
    let custom = "wss://proxy.example/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent";
    assert_eq!(build_ws_url(custom), custom);
    let cfg = LiveSessionConfig {
        compression_trigger_tokens: Some(7000),
        compression_target_tokens: Some(4000),
        silence_duration_ms: Some(400),
        proactive_video: true,
        ..LiveSessionConfig::default()
    };
    let msg = build_setup_message(
        "gemini-4-live",
        &cfg,
        "Be brief.",
        &[ToolSpec::new("act", "Execute an action")],
        Some(400),
        Some("resume-tok-1"),
    );
    let setup: Value = serde_json::from_str(&dumps(&msg)).unwrap();
    let setup = &setup["setup"];
    assert_eq!(setup["model"], "models/gemini-4-live");
    assert_eq!(setup["generationConfig"]["responseModalities"], json!(["AUDIO"]));
    assert_eq!(setup["generationConfig"]["maxOutputTokens"], 400);
    assert_eq!(setup["outputAudioTranscription"], json!({}));
    assert_eq!(
        setup["contextWindowCompression"],
        json!({"slidingWindow": {"targetTokens": "4000"}, "triggerTokens": "7000"})
    );
    assert_eq!(setup["sessionResumption"], json!({"handle": "resume-tok-1"}));
    assert_eq!(
        setup["realtimeInputConfig"]["activityHandling"],
        "START_OF_ACTIVITY_INTERRUPTS"
    );
    assert_eq!(
        setup["realtimeInputConfig"]["automaticActivityDetection"]["silenceDurationMs"],
        400
    );
    assert_eq!(
        setup["proactivity"],
        json!({"proactiveAudio": true, "proactiveVideo": true})
    );
    assert_eq!(setup["tools"][0]["functionDeclarations"][0]["name"], "act");
}

#[test]
fn test_live_paces_planner_images_before_the_prompt() {
    for mode in ["planner", "unpaced", "live"] {
        let net = Net::new(&json!([items(&[
            setup_complete(),
            json!({"serverContent": {"turnComplete": true}})
        ])]));
        let (time, clock, sleep) = fake_time(0.0);
        let mut p = GeminiLiveProvider::new("", Some("k"), "");
        p.clock = clock;
        p.sleep = sleep;
        // Each frame sent with the clock at the time.
        let sent_at = Arc::new(Mutex::new(Vec::new()));
        let (inner, s, t) = (net.connector(), sent_at.clone(), time.clone());
        p.connector = Some(Arc::new(move |req| {
            let (inner, s, t) = (inner.clone(), s.clone(), t.clone());
            Box::pin(async move {
                let ws = inner(req).await?;
                Ok(Arc::new(Timed(ws, s, t)) as Arc<dyn WsConnection>)
            })
        }));
        let frame_1280 = Frame::new(b"frame-1280".to_vec(), 1280, 800, 0.0);
        let zoom = Frame::new(b"zoom".to_vec(), 64, 48, 1.0);
        let prompt = "Image 2 shows inspect (0, 0, 16, 12).";
        let inputs = LiveInputs {
            pace_images: (mode == "unpaced").then_some(false),
            frames: (mode == "live")
                .then(|| futures_util::stream::iter(vec![Frame::new(b"frame-1440".to_vec(), 1440, 900, 0.0)]).boxed()),
            audio: None,
        };
        let msgs = [Message::new("user", prompt)];
        let images = [frame_1280.clone(), zoom.clone()];
        rt().block_on(async {
            let mut s = p.stream_live(&msgs, &images, &[], 800, inputs);
            while s.next().await.is_some() {}
        });
        let sent = sent_at.lock().unwrap().clone();
        let videos: Vec<(f64, Vec<u8>)> = sent[1..sent.len() - 1]
            .iter()
            .map(|(t, m)| (*t, b64(m["realtimeInput"]["video"]["data"].as_str().unwrap())))
            .collect();
        let mut expected = vec![(0.0, frame_1280.jpeg.to_vec())];
        if mode == "planner" {
            expected.push((1.0, zoom.jpeg.to_vec()));
        }
        assert_eq!(videos, expected, "{mode}");
        assert_eq!(
            sent.last().unwrap().1["clientContent"]["turns"][0]["parts"],
            json!([{"text": prompt}])
        );
    }
}

struct Timed(Arc<dyn WsConnection>, Arc<Mutex<Vec<(f64, Value)>>>, Arc<Mutex<f64>>);

impl WsConnection for Timed {
    fn send(&self, text: String) -> BoxFut<'_, Result<(), PyErr>> {
        let now = *self.2.lock().unwrap();
        self.1.lock().unwrap().push((now, serde_json::from_str(&text).unwrap()));
        self.0.send(text)
    }

    fn recv(&self) -> BoxFut<'_, Result<String, WsError>> {
        self.0.recv()
    }

    fn close(&self) -> BoxFut<'_, Result<(), PyErr>> {
        self.0.close()
    }
}

#[test]
fn test_live_frame_rate_cap_allows_after_one_second() {
    let net = Net::new(&json!([items(&[setup_complete()])]));
    let (time, clock, sleep) = fake_time(50.0);
    let mut p = GeminiLiveProvider::new("", Some("k"), "");
    p.clock = clock;
    p.sleep = sleep;
    p.connector = Some(net.connector());
    rt().block_on(async {
        let session = p.open_session("", &[], None).unwrap();
        session.connect(None).await.unwrap();
        let f1280 = Frame::new(b"a".to_vec(), 1280, 800, 0.0);
        let f1440 = Frame::new(b"b".to_vec(), 1440, 900, 0.0);
        assert!(session.send_frame(&f1280, false).await.unwrap());
        *time.lock().unwrap() += 0.4;
        assert!(!session.send_frame(&f1280, false).await.unwrap());
        *time.lock().unwrap() += 0.6;
        assert!(session.send_frame(&f1440, false).await.unwrap());
        assert_eq!(session.state().frames_sent, 2);
        assert_eq!(session.state().frames_dropped_rate_limit, 1);
        session.close().await;
    });
}

/// A socket whose third `recv` waits on a release that never comes.
struct Held {
    calls: Mutex<u32>,
    sent: Mutex<Vec<String>>,
}

impl WsConnection for Held {
    fn send(&self, text: String) -> BoxFut<'_, Result<(), PyErr>> {
        self.sent.lock().unwrap().push(text);
        Box::pin(async { Ok(()) })
    }

    fn recv(&self) -> BoxFut<'_, Result<String, WsError>> {
        let n = {
            let mut c = self.calls.lock().unwrap();
            *c += 1;
            *c
        };
        Box::pin(async move {
            match n {
                1 => Ok(setup_complete().to_string()),
                2 => Ok(json!({"serverContent": {"outputTranscription": {"text": "Part 1 "}}}).to_string()),
                _ => std::future::pending().await,
            }
        })
    }

    fn close(&self) -> BoxFut<'_, Result<(), PyErr>> {
        Box::pin(async { Ok(()) })
    }
}

#[test]
fn test_live_client_barge_in_cancel() {
    let ws = Arc::new(Held {
        calls: Mutex::new(0),
        sent: Mutex::new(Vec::new()),
    });
    let mut p = GeminiLiveProvider::new("", Some("k"), "");
    let w = ws.clone();
    p.connector = Some(Arc::new(move |_| {
        let w = w.clone();
        Box::pin(async move { Ok(w as Arc<dyn WsConnection>) })
    }));
    let out = rt().block_on(async {
        let msgs = [Message::new("user", "talk")];
        let mut out = vec![];
        let mut s = p.stream(&msgs, &[], &[], 800);
        while let Some(d) = s.next().await {
            out.push(d.unwrap().to_string());
            p.cancel().await;
        }
        out
    });
    assert_eq!(out, ["Part 1 "]);
    let sent: Vec<Value> = ws
        .sent
        .lock()
        .unwrap()
        .iter()
        .map(|m| serde_json::from_str(m).unwrap())
        .collect();
    assert!(sent.iter().any(|m| m["clientContent"]["turnComplete"] == json!(false)));
}

#[test]
fn test_live_session_resumption_on_goaway_and_socket_drop() {
    let net = Net::new(&json!([
        {"items": [
            {"msg": setup_complete().to_string()},
            {"msg": json!({"sessionResumptionUpdate": {"newHandle": "handle-v1", "resumable": true}}).to_string()},
            {"msg": json!({"serverContent": {"outputTranscription": {"text": "Before drop. "}}}).to_string()},
            {"msg": json!({"goAway": {"timeLeft": "45s"}}).to_string()},
            {"close": [1000, "rotating"]},
        ]},
        items(&[
            setup_complete(),
            json!({"sessionResumptionUpdate": {"newHandle": "handle-v2", "resumable": true}}),
            json!({"serverContent": {"outputTranscription": {"text": "After resume."}, "turnComplete": true}}),
        ]),
    ]));
    let (provider, _) = provider_for(&net, "", Some("k"), 1000.0);
    let out = rt().block_on(async {
        let msgs = [Message::new("user", "keep going")];
        let mut s = provider.stream(&msgs, &[], &[], 800);
        let mut out = vec![];
        while let Some(d) = s.next().await {
            out.push(d.unwrap().to_string());
        }
        out
    });
    assert_eq!(out, ["Before drop. ", "After resume."]);
    let state: LiveSessionState = provider.state.lock().unwrap().clone();
    assert_eq!(state.reconnect_count, 1);
    assert_eq!(state.resumption_handle.as_deref(), Some("handle-v2"));
    let sent = net.sent();
    let setup1: Value = serde_json::from_str(&sent[0][0]).unwrap();
    let setup2: Value = serde_json::from_str(&sent[1][0]).unwrap();
    assert_eq!(setup1["setup"]["sessionResumption"], json!({}));
    assert_eq!(setup2["setup"]["sessionResumption"], json!({"handle": "handle-v1"}));
    assert!(
        setup1["setup"]["contextWindowCompression"]
            .get("slidingWindow")
            .is_some()
    );
    // Expired handles (> 2 hours) must not be reused.
    assert_eq!(state.valid_handle(1000.0 + gl::RESUMPTION_HANDLE_TTL_S + 1.0), None);
}

#[test]
fn test_live_setup_non_blocking_tools_for_deeper_thinking() {
    let tools = [ToolSpec::new("act", "Execute an action")];
    let low = LiveSessionConfig {
        thinking_level: Some("LOW".into()),
        ..LiveSessionConfig::default()
    };
    let msg: Value = serde_json::from_str(&dumps(&build_setup_message(
        "gemini-4-live",
        &low,
        "",
        &tools,
        None,
        None,
    )))
    .unwrap();
    assert_eq!(
        msg["setup"]["generationConfig"]["thinkingConfig"],
        json!({"thinkingLevel": "LOW"})
    );
    assert_eq!(
        msg["setup"]["tools"][0]["functionDeclarations"][0]["behavior"],
        "NON_BLOCKING"
    );
    let min = LiveSessionConfig {
        thinking_level: Some("MINIMAL".into()),
        ..LiveSessionConfig::default()
    };
    let msg: Value = serde_json::from_str(&dumps(&build_setup_message(
        "gemini-4-live",
        &min,
        "",
        &tools,
        None,
        None,
    )))
    .unwrap();
    assert!(
        msg["setup"]["tools"][0]["functionDeclarations"][0]
            .get("behavior")
            .is_none()
    );
}

#[test]
fn test_live_ws_closed_includes_redacted_reason() {
    let key = "AIzaSySecretValue12345678901234567890";
    let net = Net::new(&json!([{"items": [{"close": [1007, format!("Invalid key {key}")]}]}]));
    let (p, _) = provider_for(&net, "", Some(key), 0.0);
    let err = rt().block_on(async { p.open_session("", &[], None).unwrap().connect(None).await.unwrap_err() });
    assert_eq!(err.type_name, "ProviderError");
    assert!(err.message.contains("code=1007"));
    assert!(err.message.contains("Invalid key"));
    assert!(!err.message.contains("AIzaSySecretValue"));
}

#[test]
fn test_live_failed_goaway_rotation_closes_socket_and_raises() {
    let net = Net::new(&json!([
        items(&[
            setup_complete(),
            json!({"sessionResumptionUpdate": {"newHandle": "h1", "resumable": true}}),
            json!({"goAway": {"timeLeft": "30s"}}),
        ]),
        items(&[json!({"error": {"status": "INVALID_ARGUMENT"}})]),
    ]));
    let (p, _) = provider_for(&net, "", Some("k"), 0.0);
    rt().block_on(async {
        let session = p.open_session("", &[], None).unwrap();
        session.connect(None).await.unwrap();
        session.recv_message().await.unwrap();
        session.recv_message().await.unwrap();
        let err = tokio::time::timeout(std::time::Duration::from_millis(500), session.recv_message())
            .await
            .unwrap()
            .unwrap_err();
        assert!(err.message.contains("rotation failed"), "{err:?}");
        assert_eq!(net.log.lock().unwrap().iter().filter(|c| c[1] == 1).count(), 1);
        assert!(!session.connected());
    });
}

#[test]
fn test_live_setup_timeout_closes_socket_and_raises_provider_error() {
    let net = Net::new(&json!([{"items": [{"block": true}]}]));
    let (mut p, _) = provider_for(&net, "", Some("k"), 0.0);
    // A real clock: the deadline is real time, as asyncio's.
    p.clock = gl::monotonic_clock();
    p.config.recv_timeout_s = 0.05;
    rt().block_on(async {
        let session = p.open_session("", &[], None).unwrap();
        let err = session.connect(None).await.unwrap_err();
        assert_eq!(err.type_name, "ProviderError");
        assert!(err.message.contains("timed out"));
        assert_eq!(net.log.lock().unwrap().len(), 1);
        assert!(!session.connected());
    });
}

#[test]
fn live_backend_uses_gemini_live_session_by_default() {
    // live::gemini's GeminiLiveBackend with no factory set opens a GeminiLiveSession on the app's connector.
    use starling_brain::live::base::LiveBackend;
    use starling_brain::live::gemini::{GeminiLiveBackend, GeminiOptions};
    let net = Net::new(&json!([items(&[setup_complete()])]));
    starling_brain::live::openai::set_ws_connector(Some(net.connector()));
    let backend = GeminiLiveBackend::new("gemini-4-live", Some("k"), "", GeminiOptions::default()).unwrap();
    rt().block_on(async {
        backend.connect("Be brief.", &[]).await.unwrap();
        backend.close().await.unwrap();
    });
    starling_brain::live::openai::set_ws_connector(None);
    let sent = net.sent();
    let setup: Value = serde_json::from_str(&sent[0][0]).unwrap();
    assert_eq!(setup["setup"]["model"], "models/gemini-4-live");
    assert_eq!(setup["setup"]["systemInstruction"]["parts"][0]["text"], "Be brief.");
    assert_eq!(
        net.connects.lock().unwrap()[0].headers,
        vec![("x-goog-api-key".to_string(), "k".to_string())]
    );
}
