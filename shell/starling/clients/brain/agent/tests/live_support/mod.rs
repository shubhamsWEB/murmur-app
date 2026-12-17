//! Stubs for the live tests: the session the recorder (docs/starling-port/recorders/live.py) ran LiveAgent against,
//! its resolver and decider, a recording WebSocket, and a scripted Gemini session.
#![allow(dead_code)]

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

use base64::Engine;
use starling_brain::capture::ring::FrameRing;
use starling_brain::decide::base::{Answer, DecideError, DecideFuture, Decider, Question};
use starling_brain::live::agent::{FramePredicate, LiveHost, TurnGuard, wait_in_ring};
use starling_brain::live::base::{BoxFut, Frame, PyErr};
use starling_brain::live::gemini::GeminiSession;
use starling_brain::live::openai::{WsConnection, WsError};
use starling_brain::live::resolve::{Found, TargetFinder, describe, match_ax};
use starling_brain::providers::pyjson::Py;
use serde_json::{Value, json};

pub fn fixture() -> &'static Value {
    static F: std::sync::OnceLock<Value> = std::sync::OnceLock::new();
    F.get_or_init(|| {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/live.json");
        serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
    })
}

pub fn b64(b: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(b)
}

pub fn unb64(s: &Value) -> Vec<u8> {
    base64::engine::general_purpose::STANDARD
        .decode(s.as_str().unwrap())
        .unwrap()
}

/// JSON equality with numbers compared by value (Python's 1 and 1.0 alike).
pub fn same(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Number(x), Value::Number(y)) => x.as_f64() == y.as_f64(),
        (Value::Array(x), Value::Array(y)) => x.len() == y.len() && x.iter().zip(y).all(|(a, b)| same(a, b)),
        (Value::Object(x), Value::Object(y)) => {
            x.len() == y.len() && x.iter().all(|(k, v)| y.get(k).is_some_and(|w| same(v, w)))
        }
        _ => a == b,
    }
}

#[track_caller]
pub fn assert_same(got: &Value, want: &Value, ctx: &str) {
    assert!(same(got, want), "{ctx}\n got: {got}\nwant: {want}");
}

pub fn fixture_cands() -> Vec<Value> {
    fixture()["match_fixture"].as_array().unwrap().clone()
}

// ----------------------------------------------------------------------------------------------------- the session

pub fn outcome(line: &str) -> Vec<String> {
    if line.contains("DENY") || line.starts_with("press return") {
        return vec![format!("{line} (denied: risk 1.00 (not confirmed))")];
    }
    if line.starts_with("box") {
        return vec![format!("{line} (not drawn: no overlay)")];
    }
    if line.contains("BUSY") {
        return vec!["busy: another action is running".into()];
    }
    if line.contains("EMPTY") {
        return vec![];
    }
    if line.contains("ERRWORD") {
        return vec![format!("{line} (error: stale)")];
    }
    vec![format!("{line} (ok)")]
}

#[derive(Default)]
pub struct Recorded {
    pub emitted: Vec<Value>,
    pub acted: Vec<Vec<String>>,
    pub turns: i64,
    pub started: Vec<Value>,
    pub stops: i64,
    pub published: i64,
    pub added: Vec<Value>,
}

pub type ActFn = Arc<dyn Fn(Vec<String>) -> BoxFut<'static, Result<Vec<String>, PyErr>> + Send + Sync>;

pub struct StubSession {
    pub now: Mutex<f64>,
    pub ring: FrameRing,
    pub held: Mutex<bool>,
    pub rec: Mutex<Recorded>,
    pub act: Mutex<Option<ActFn>>,
    pub on_stop: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    pub live_id: Mutex<Option<u64>>,
    pub disconnected: Mutex<i64>,
    /// Frames the scripted wait/newest hand out (the Python test's Mock side effects), when set.
    pub scripted_frames: Mutex<Option<(VecDeque<Frame>, VecDeque<Frame>)>>,
}

impl StubSession {
    pub fn new(held: bool, frame: bool) -> Arc<StubSession> {
        let ring = FrameRing::new(8);
        if frame {
            ring.push(Frame::new(b"jpg".to_vec(), 1280, 831, 100.0), None);
        }
        Arc::new(StubSession {
            now: Mutex::new(12.5),
            ring,
            held: Mutex::new(held),
            rec: Mutex::new(Recorded::default()),
            act: Mutex::new(None),
            on_stop: Mutex::new(None),
            live_id: Mutex::new(None),
            disconnected: Mutex::new(0),
            scripted_frames: Mutex::new(None),
        })
    }

    pub fn rec(&self) -> std::sync::MutexGuard<'_, Recorded> {
        self.rec.lock().unwrap()
    }

    pub fn describe(id: Value, text: &str) -> Value {
        json!({"id": id, "state": "done", "notes": ["n1", "last note"], "text": text})
    }
}

impl LiveHost for StubSession {
    fn now(&self) -> f64 {
        *self.now.lock().unwrap()
    }

    fn newest_frame(&self) -> Option<Frame> {
        if let Some((_, newest)) = self.scripted_frames.lock().unwrap().as_mut() {
            return newest.pop_front();
        }
        self.ring.newest()
    }

    fn wait_frame(&self, predicate: FramePredicate, timeout: f64) -> BoxFut<'_, Option<Frame>> {
        let scripted = self
            .scripted_frames
            .lock()
            .unwrap()
            .as_mut()
            .map(|(w, _)| w.pop_front());
        match scripted {
            Some(Some(f)) => Box::pin(async move { Some(f) }),
            Some(None) => Box::pin(std::future::pending()),
            None => wait_in_ring(&self.ring, predicate, timeout),
        }
    }

    fn emit<'a>(&'a self, kind: &'a str, data: Value) -> BoxFut<'a, ()> {
        self.rec().emitted.push(json!([kind, data]));
        Box::pin(async {})
    }

    fn emit_media(&self, kind: u8, payload: Vec<u8>) -> BoxFut<'_, ()> {
        self.rec()
            .emitted
            .push(json!(["media", {"kind": kind, "payload": b64(&payload)}]));
        Box::pin(async {})
    }

    fn live_turn(&self) -> TurnGuard {
        self.rec().turns += 1;
        TurnGuard::new(*self.held.lock().unwrap(), None)
    }

    fn live_act(&self, lines: Vec<String>) -> BoxFut<'_, Result<Vec<String>, PyErr>> {
        self.rec().acted.push(lines.clone());
        if let Some(f) = self.act.lock().unwrap().clone() {
            return f(lines);
        }
        Box::pin(async move { Ok(lines.iter().flat_map(|l| outcome(l)).collect()) })
    }

    fn start<'a>(&'a self, text: &'a str, user: bool) -> BoxFut<'a, Result<Value, PyErr>> {
        self.rec().started.push(json!([text, user]));
        Box::pin(async move {
            if text.contains("busy") {
                Err(PyErr::new("ValueError", "busy: another action is running"))
            } else {
                Ok(json!({"task_id": 7, "state": "active"}))
            }
        })
    }

    fn add_task(&self, text: &str) -> Value {
        let mut r = self.rec();
        r.added.push(Value::String(text.to_string()));
        json!(40 + r.added.len())
    }

    fn publish_tasks(&self) -> BoxFut<'_, ()> {
        self.rec().published += 1;
        Box::pin(async {})
    }

    fn stop(&self) -> BoxFut<'_, ()> {
        self.rec().stops += 1;
        let hook = self.on_stop.lock().unwrap().clone();
        if let Some(h) = hook {
            h();
        }
        Box::pin(async {})
    }

    fn recent_tasks(&self, n: usize) -> Vec<Value> {
        (1..4)
            .take(n)
            .map(|i| StubSession::describe(json!(i), &format!("task {i}")))
            .collect()
    }

    fn describe_task(&self, task_id: &Value) -> Value {
        StubSession::describe(task_id.clone(), "")
    }

    fn wait_job(&self) -> BoxFut<'_, ()> {
        Box::pin(async {})
    }

    fn is_live(&self, agent_id: u64) -> bool {
        *self.live_id.lock().unwrap() == Some(agent_id)
    }

    fn live_stop_disconnected(&self) -> BoxFut<'_, ()> {
        *self.disconnected.lock().unwrap() += 1;
        *self.live_id.lock().unwrap() = None;
        Box::pin(async {})
    }
}

// -------------------------------------------------------------------------------------------- resolver and decider

pub struct StubResolver {
    pub cands: Vec<Value>,
    pub finds: Mutex<Vec<Value>>,
    pub stats: Mutex<[i64; 4]>,
}

impl StubResolver {
    pub fn new(cands: Vec<Value>) -> Arc<StubResolver> {
        Arc::new(StubResolver {
            cands,
            finds: Mutex::new(Vec::new()),
            stats: Mutex::new([0; 4]),
        })
    }
}

impl TargetFinder for StubResolver {
    fn find<'a>(&'a self, target: &'a str, wait_s: f64) -> BoxFut<'a, Result<Option<Found>, PyErr>> {
        Box::pin(async move {
            self.finds.lock().unwrap().push(json!([target, wait_s]));
            let Some((i, s)) = match_ax(target, &self.cands, 0.5)? else {
                self.stats.lock().unwrap()[3] += 1;
                return Ok(None);
            };
            self.stats.lock().unwrap()[0] += 1;
            let c = &self.cands[i];
            let n = |k: &str| c[k].as_f64().unwrap();
            let mut f = Found::new(
                (n("x") + n("w") / 2.0) as i64,
                (n("y") + n("h") / 2.0) as i64,
                describe(c),
                "ax",
                0.0,
            );
            f.score = s;
            f.role = c["role"].as_str().unwrap_or("").to_string();
            Ok(Some(f))
        })
    }

    fn stats(&self) -> Value {
        let s = self.stats.lock().unwrap();
        json!({"ax": s[0], "ax_choice": s[1], "grounder": s[2], "miss": s[3]})
    }
}

pub struct FixedStats(pub Value);

impl TargetFinder for FixedStats {
    fn find<'a>(&'a self, _target: &'a str, _wait_s: f64) -> BoxFut<'a, Result<Option<Found>, PyErr>> {
        Box::pin(async { Ok(None) })
    }

    fn stats(&self) -> Value {
        self.0.clone()
    }
}

#[derive(Default)]
pub struct StubDecider {
    pub asked: Mutex<Vec<Value>>,
}

impl Decider for StubDecider {
    fn name(&self) -> &str {
        "stub"
    }

    fn decide<'a>(
        &'a self,
        questions: &'a [Question],
        _text: &'a str,
        images: &'a [Frame],
        _state: Option<&'a Value>,
    ) -> DecideFuture<'a> {
        Box::pin(async move {
            let q = &questions[0];
            self.asked
                .lock()
                .unwrap()
                .push(json!([q.name, q.kind, q.instructions, images.len()]));
            let s = &q.instructions;
            if s.contains("boom") {
                return Err(DecideError::other("RuntimeError", "boom"));
            }
            if s.contains("none") {
                return Ok(vec![]);
            }
            let mut a = Answer::new("check", "predicate");
            a.probability = if s.contains("nullp") {
                None
            } else if s.contains("half") {
                Some(0.5)
            } else if s.contains("yes") {
                Some(0.834)
            } else {
                Some(0.2)
            };
            Ok(vec![a])
        })
    }
}

// --------------------------------------------------------------------------------------------------------- sockets

/// A WebSocket that records what is sent and replays scripted frames, then closes with `code`.
pub struct FakeWs {
    pub sent: Mutex<Vec<String>>,
    pub incoming: Mutex<VecDeque<String>>,
    pub code: u16,
    pub closed: Mutex<bool>,
}

impl FakeWs {
    pub fn new(incoming: Vec<String>, code: u16) -> Arc<FakeWs> {
        Arc::new(FakeWs {
            sent: Mutex::new(Vec::new()),
            incoming: Mutex::new(incoming.into()),
            code,
            closed: Mutex::new(false),
        })
    }

    pub fn sent(&self) -> Vec<String> {
        self.sent.lock().unwrap().clone()
    }
}

impl WsConnection for FakeWs {
    fn send(&self, text: String) -> BoxFut<'_, Result<(), PyErr>> {
        self.sent.lock().unwrap().push(text);
        Box::pin(async { Ok(()) })
    }

    fn recv(&self) -> BoxFut<'_, Result<String, WsError>> {
        let next = self.incoming.lock().unwrap().pop_front();
        let code = self.code;
        Box::pin(async move { next.ok_or(WsError::Closed(code, String::new())) })
    }

    fn close(&self) -> BoxFut<'_, Result<(), PyErr>> {
        *self.closed.lock().unwrap() = true;
        Box::pin(async { Ok(()) })
    }
}

/// A Gemini session that replays messages, then raises ProviderError(end).
pub struct StubGemini {
    pub msgs: Mutex<VecDeque<Py>>,
    pub end: String,
    pub audio: Mutex<Vec<(Vec<u8>, i64)>>,
    pub frames: Mutex<VecDeque<bool>>,
    pub frame_waits: Mutex<Vec<bool>>,
    pub texts: Mutex<Vec<String>>,
    pub tools: Mutex<Vec<Vec<Value>>>,
}

impl StubGemini {
    pub fn new(msgs: Vec<Py>, end: &str) -> Arc<StubGemini> {
        Arc::new(StubGemini {
            msgs: Mutex::new(msgs.into()),
            end: end.to_string(),
            audio: Mutex::new(Vec::new()),
            frames: Mutex::new(VecDeque::new()),
            frame_waits: Mutex::new(Vec::new()),
            texts: Mutex::new(Vec::new()),
            tools: Mutex::new(Vec::new()),
        })
    }
}

impl GeminiSession for StubGemini {
    fn connect(&self) -> BoxFut<'_, Result<(), PyErr>> {
        Box::pin(async { Ok(()) })
    }

    fn reconnect_count(&self) -> i64 {
        0
    }

    fn last_send_at(&self) -> Option<f64> {
        None
    }

    fn clock(&self) -> f64 {
        0.0
    }

    fn send_audio<'a>(&'a self, pcm: &'a [u8], sample_rate: i64) -> BoxFut<'a, Result<(), PyErr>> {
        self.audio.lock().unwrap().push((pcm.to_vec(), sample_rate));
        Box::pin(async { Ok(()) })
    }

    fn send_frame<'a>(&'a self, _frame: &'a Frame, wait: bool) -> BoxFut<'a, Result<bool, PyErr>> {
        self.frame_waits.lock().unwrap().push(wait);
        let ok = self.frames.lock().unwrap().pop_front().unwrap_or(true);
        Box::pin(async move { Ok(ok) })
    }

    fn send_text<'a>(&'a self, text: &'a str) -> BoxFut<'a, Result<(), PyErr>> {
        self.texts.lock().unwrap().push(text.to_string());
        Box::pin(async { Ok(()) })
    }

    fn send_tool_response<'a>(&'a self, responses: &'a [Value]) -> BoxFut<'a, Result<(), PyErr>> {
        self.tools.lock().unwrap().push(responses.to_vec());
        Box::pin(async { Ok(()) })
    }

    fn recv_message(&self) -> BoxFut<'_, Result<Py, PyErr>> {
        let next = self.msgs.lock().unwrap().pop_front();
        let end = self.end.clone();
        Box::pin(async move { next.ok_or_else(|| PyErr::new("ProviderError", end)) })
    }

    fn close(&self) -> BoxFut<'_, Result<(), PyErr>> {
        Box::pin(async { Ok(()) })
    }
}
