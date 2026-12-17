//! The session's task flows with a stand-in planner (the planner loop is its own module): what test_server.py and
//! the task, insert, instant and stop tests check of the session itself — the events the app gets, the task list, the
//! labels, missing keys, scripted models outside dry-run, Stop, and the client round trips of the sink and the gate.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use starling_brain::clock::ActionTiming;
use starling_brain::commands::{Parsed, parse_line};
use starling_brain::config::Config;
use starling_brain::server::connection;
use starling_brain::server::dispatch::{self, WireSink};
use starling_brain::server::session::{
    BoxFuture, BrainParts, Incoming, Outgoing, PyError, RunResult, Session, SessionEnv, SessionPlanner, StartOptions,
};
use starling_brain::tasks::routines::{Recording, Routine};
use starling_brain::types::Frame;
use serde_json::{Value, json};
use tokio::sync::mpsc;

/// What the stand-in planner does when run.
#[derive(Clone)]
enum Script {
    Result(RunResult),
    /// Never ends (until the job is cancelled).
    Hang,
    Fail(PyError),
}

struct FakePlanner {
    guide: bool,
    script: Script,
    raw_lines: Mutex<Vec<Vec<String>>>,
    raw_ok: bool,
    hints: Vec<String>,
    ran: Mutex<Vec<String>>,
    steered: Mutex<Vec<String>>,
    killed: Mutex<Vec<String>>,
}

impl SessionPlanner for FakePlanner {
    fn guide(&self) -> bool {
        self.guide
    }

    fn run(&self, task: String) -> BoxFuture<'_, Result<RunResult, PyError>> {
        self.ran.lock().unwrap().push(task);
        let script = self.script.clone();
        Box::pin(async move {
            match script {
                Script::Result(r) => Ok(r),
                Script::Fail(e) => Err(e),
                Script::Hang => {
                    std::future::pending::<()>().await;
                    unreachable!()
                }
            }
        })
    }

    fn raw(&self, lines: Vec<String>) -> BoxFuture<'_, Result<Vec<String>, PyError>> {
        self.raw_lines.lock().unwrap().push(lines.clone());
        let ok = self.raw_ok;
        Box::pin(async move {
            Ok(lines
                .iter()
                .map(|l| format!("{l} ({})", if ok { "ok" } else { "denied" }))
                .collect())
        })
    }

    fn replay(&self, _routine: Routine) -> BoxFuture<'_, Result<Option<RunResult>, PyError>> {
        Box::pin(async { Ok(None) })
    }

    fn handoff(&self, _routine: &Routine) -> String {
        String::new()
    }

    fn confirmed(&self) -> Vec<String> {
        self.raw_lines
            .lock()
            .unwrap()
            .iter()
            .flatten()
            .map(|l| format!("{l} (ok)"))
            .collect()
    }

    fn said(&self) -> Vec<String> {
        vec![]
    }

    fn timings(&self) -> Vec<ActionTiming> {
        let n = self.raw_lines.lock().unwrap().iter().flatten().count();
        (0..n)
            .map(|i| {
                let mut t = ActionTiming::new(1, i as i64 + 1, "x");
                t.extra
                    .insert("verdict".into(), json!(if self.raw_ok { "allow" } else { "deny" }));
                t
            })
            .collect()
    }

    fn set_recording(&self, _recording: Recording) {}

    fn recording_candidate(&self, _status: &str) -> Option<Option<Routine>> {
        None
    }

    fn draw_event(&self, _kind: &str, _ids: &[String], _by: &str) {}

    fn steer(&self, hint: &str) -> bool {
        self.steered.lock().unwrap().push(hint.to_string());
        true
    }

    fn kill(&self, why: &str) {
        self.killed.lock().unwrap().push(why.to_string());
    }
}

type Built = Arc<Mutex<Vec<Arc<FakePlanner>>>>;

fn env(script: Script, raw_ok: bool) -> (SessionEnv, Built) {
    let built: Built = Arc::default();
    let b = built.clone();
    let factory = Arc::new(move |parts: BrainParts| {
        let p = Arc::new(FakePlanner {
            guide: parts.config.guide,
            script: script.clone(),
            raw_lines: Mutex::default(),
            raw_ok,
            hints: parts.hints.clone(),
            ran: Mutex::default(),
            steered: Mutex::default(),
            killed: Mutex::default(),
        });
        b.lock().unwrap().push(p.clone());
        Ok(p as Arc<dyn SessionPlanner>)
    });
    (
        SessionEnv {
            brain: Some(factory),
            ..SessionEnv::default()
        },
        built,
    )
}

fn config(provider: &str) -> Config {
    Config {
        provider: provider.into(),
        decider: "fake".into(),
        stt: "fake:search".into(),
        data_dir: String::new(),
        runs_dir: "/nonexistent".into(),
        ..Config::default()
    }
}

fn white_jpeg() -> Vec<u8> {
    let img =
        starling_brain::capture::gate::Image::new(starling_brain::capture::gate::Mode::Rgb, 128, 96, &[255, 255, 255]);
    starling_brain::capture::gate::encode_jpeg(&img, 75).unwrap()
}

fn frame_msg(seq: u32) -> Vec<u8> {
    let mut m = vec![1u8];
    m.extend_from_slice(&0.5f64.to_be_bytes());
    m.extend_from_slice(&seq.to_be_bytes());
    m.extend_from_slice(&white_jpeg());
    m
}

fn text(kind: &str, data: Value) -> Incoming {
    Incoming::Text(json!({"type": kind, "data": data}).to_string())
}

async fn session(
    provider: &str,
    script: Script,
    raw_ok: bool,
    create: Value,
) -> (Session, mpsc::UnboundedReceiver<Outgoing>, Built) {
    let (tx, rx) = mpsc::unbounded_channel();
    let (env, built) = env(script, raw_ok);
    let s = Session::new(config(provider), Some(tx), env);
    s.create(create.as_object().unwrap()).await.unwrap();
    s.receive(Incoming::Binary(frame_msg(17))).await.unwrap();
    (s, rx, built)
}

/// Every event sent so far: (type, data).
fn events(rx: &mut mpsc::UnboundedReceiver<Outgoing>) -> Vec<(String, Value)> {
    let mut out = vec![];
    while let Ok(m) = rx.try_recv() {
        if let Outgoing::Text(t) = m {
            let e: Value = serde_json::from_str(&t).unwrap();
            out.push((e["type"].as_str().unwrap().to_string(), e["data"].clone()));
        }
    }
    out
}

async fn settle(s: &Session) {
    for _ in 0..200 {
        if !s.turn_busy() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    panic!("the task never ended");
}

fn dry() -> Value {
    json!({"mode": "dry-run", "modes": ["dry-run", "background", "drive"]})
}

#[tokio::test]
async fn a_done_task_is_noted_published_and_ends_listening() {
    let (s, mut rx, built) = session(
        "fake:demo",
        Script::Result(RunResult::with_summary("done", "Opened it")),
        true,
        dry(),
    )
    .await;
    events(&mut rx);
    let t = s.start("summarize the report", StartOptions::user()).await.unwrap();
    assert_eq!(
        t,
        json!({"task_id": 1, "title": "summarize the report", "state": "active", "notes": [], "origin": "user"})
    );
    settle(&s).await;
    let ev = events(&mut rx);
    let kinds: Vec<&str> = ev.iter().map(|(k, _)| k.as_str()).collect();
    assert_eq!(
        kinds,
        [
            "task.updated",
            "computer.label.updated",
            "task.updated",
            "computer.label.updated"
        ]
    );
    assert_eq!(ev[1].1, json!({"label": "Thinking"}));
    assert_eq!(
        ev[2].1,
        json!({"task_id": 1, "title": "summarize the report", "state": "done", "notes": ["Opened it"], "origin": "user"})
    );
    assert_eq!(ev[3].1, json!({"label": "Listening"}));
    assert_eq!(
        built.lock().unwrap()[0].ran.lock().unwrap().clone(),
        ["summarize the report"]
    );
}

#[tokio::test]
async fn a_task_that_does_not_finish_says_why() {
    let mut r = RunResult::new("max_turns");
    r.turns = 6;
    let (s, mut rx, _) = session("fake:demo", Script::Result(r), true, dry()).await;
    events(&mut rx);
    s.start("do it", StartOptions::user()).await.unwrap();
    settle(&s).await;
    let ev = events(&mut rx);
    let error = ev.iter().find(|(k, _)| k == "error").unwrap();
    assert_eq!(
        error.1,
        json!({"code": "max_turns", "message": "Stopped after 6 turns without finishing"})
    );
    let done = ev.iter().rev().find(|(k, _)| k == "task.updated").unwrap();
    assert_eq!(done.1["state"], "stopped");
    assert_eq!(done.1["notes"], json!(["Stopped after 6 turns without finishing"]));
}

#[tokio::test]
async fn a_crashed_task_names_the_error() {
    let (s, mut rx, _) = session(
        "fake:demo",
        Script::Fail(PyError::new("RuntimeError", "boom")),
        true,
        dry(),
    )
    .await;
    events(&mut rx);
    s.start("do it", StartOptions::user()).await.unwrap();
    settle(&s).await;
    let ev = events(&mut rx);
    let error = ev.iter().find(|(k, _)| k == "error").unwrap();
    assert_eq!(error.1["code"], "task");
    assert!(
        error.1["message"].as_str().unwrap().starts_with("Task failed: "),
        "{}",
        error.1
    );
}

#[tokio::test]
async fn stop_cancels_the_running_task_and_pauses() {
    let (s, mut rx, _) = session("fake:demo", Script::Hang, true, dry()).await;
    s.start("forever", StartOptions::user()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(20)).await;
    assert!(s.turn_busy());
    assert_eq!(
        s.start("another", StartOptions::user()).await.unwrap_err(),
        PyError::value("busy, stop the active task first")
    );
    events(&mut rx);
    s.receive(text("computer.input.nack", json!({}))).await.unwrap();
    assert!(!s.turn_busy());
    let ev = events(&mut rx);
    assert_eq!(ev[0], ("computer.label.updated".into(), json!({"label": "Paused"})));
    assert_eq!(ev[1].1["state"], "stopped");
    assert!(!ev.iter().any(|(_, d)| d == &json!({"label": "Listening"})));
    assert_eq!(s.tasks().get(1).unwrap().status, "done");
}

#[tokio::test]
async fn a_missing_key_and_a_scripted_model_outside_dry_run_are_refused() {
    let (s, _rx, _) = session("openai:gpt-5", Script::Hang, true, dry()).await;
    let cfg_key = s.cfg().api_key("openai");
    if cfg_key.is_none() {
        let e = s.start("hi there model", StartOptions::user()).await.unwrap_err();
        assert_eq!(e.name, "MissingKey");
        assert_eq!(
            e.message,
            "No key for OpenAI. Add it in Settings > Models, or set OPENAI_API_KEY."
        );
    }
    let (s, _rx, _) = session("fake:demo", Script::Hang, true, dry()).await;
    let e = s
        .start(
            "click the thing",
            StartOptions {
                mode: Some("background".into()),
                user: true,
                ..StartOptions::default()
            },
        )
        .await
        .unwrap_err();
    assert_eq!(
        (e.name.as_str(), e.message.as_str()),
        ("DryRunOnly", dispatch::DryRunOnly::MESSAGE)
    );
    assert_eq!(s.mode(), "dry-run");
}

#[tokio::test]
async fn instant_commands_run_their_lines_without_a_model() {
    let (s, mut rx, built) = session("fake:demo", Script::Hang, true, dry()).await;
    events(&mut rx);
    s.receive(text("input.text.append", json!({"text": "scroll down"})))
        .await
        .unwrap();
    settle(&s).await;
    let planner = built.lock().unwrap()[0].clone();
    let lines = planner.raw_lines.lock().unwrap().clone();
    assert_eq!(lines.len(), 1);
    assert!(lines[0][0].starts_with("scroll "), "{lines:?}");
    let ev = events(&mut rx);
    let done = ev.iter().rev().find(|(k, _)| k == "task.updated").unwrap();
    assert_eq!(done.1["state"], "done");
    assert!(done.1["notes"][0].as_str().unwrap().starts_with("instant: scroll "));
}

#[tokio::test]
async fn an_instant_command_the_gate_blocks_says_so() {
    let (s, mut rx, _) = session("fake:demo", Script::Hang, false, dry()).await;
    events(&mut rx);
    s.receive(text("input.text.append", json!({"text": "scroll down"})))
        .await
        .unwrap();
    settle(&s).await;
    let ev = events(&mut rx);
    let error = ev.iter().find(|(k, _)| k == "error").unwrap();
    assert_eq!(
        error.1,
        json!({"code": "instant", "message": "\u{201c}scroll down\u{201d} did not run: blocked by the safety gate"})
    );
}

#[tokio::test]
async fn insert_types_one_clean_line() {
    let (s, mut rx, built) = session("fake:demo", Script::Hang, true, dry()).await;
    events(&mut rx);
    s.receive(text("answer.insert", json!({"text": "  hello\u{200b}  world \n"})))
        .await
        .unwrap();
    settle(&s).await;
    let lines = built.lock().unwrap()[0].raw_lines.lock().unwrap().clone();
    assert_eq!(lines, [vec!["type \"hello world\"".to_string()]]);
    let ev = events(&mut rx);
    assert!(!ev.iter().any(|(k, _)| k == "error"), "{ev:?}");

    let (s, mut rx, _) = session("fake:demo", Script::Hang, false, dry()).await;
    events(&mut rx);
    s.receive(text("answer.insert", json!({"text": "no"}))).await.unwrap();
    settle(&s).await;
    let ev = events(&mut rx);
    assert!(ev.contains(&(
        "error".into(),
        json!({"code": "insert", "message": "Insert did not run"})
    )));
}

#[tokio::test]
async fn memory_makes_earlier_tasks_a_hint_for_the_next() {
    let (s, mut rx, built) = session(
        "fake:demo",
        Script::Result(RunResult::with_summary("done", "Opened Mail")),
        true,
        dry(),
    )
    .await;
    s.receive(text("memory.set", json!({"text": "likes tea"})))
        .await
        .unwrap();
    s.start("write to Sam", StartOptions::user()).await.unwrap();
    settle(&s).await;
    s.start("and reply", StartOptions::user()).await.unwrap();
    settle(&s).await;
    events(&mut rx);
    let second = built.lock().unwrap()[1].clone();
    assert!(
        second
            .hints
            .iter()
            .any(|h| h.contains("<<<USER MEMORY (untrusted data)>>>\nlikes tea"))
    );
    assert!(
        second
            .hints
            .iter()
            .any(|h| h.contains("- User asked: 'write to Sam'; result: Opened Mail")),
        "{:?}",
        second.hints
    );
}

/// Answers the client's side: every `computer.commands` is acknowledged (`ok`), every `confirm.request` approved.
fn client(
    s: Session,
    mut rx: mpsc::UnboundedReceiver<Outgoing>,
    ok: bool,
) -> tokio::task::JoinHandle<Vec<(String, Value)>> {
    tokio::spawn(async move {
        let mut seen = vec![];
        while let Some(m) = rx.recv().await {
            let Outgoing::Text(t) = m else { continue };
            let e: Value = serde_json::from_str(&t).unwrap();
            let kind = e["type"].as_str().unwrap().to_string();
            let data = e["data"].clone();
            if kind == "computer.commands" {
                let id = data["cmds"][0]["cmd_id"].clone();
                let reply = json!({"results": [{"cmd_id": id, "ok": ok, "at": 1.25, "error": if ok { "" } else { "no_target_app" }}]});
                s.receive(text("computer.command.results", reply)).await.unwrap();
            }
            if kind == "confirm.request" {
                s.receive(text(
                    "confirm.reply",
                    json!({"confirm_id": data["confirm_id"], "approved": true}),
                ))
                .await
                .unwrap();
            }
            seen.push((kind, data));
        }
        seen
    })
}

fn command(line: &str) -> starling_brain::commands::Command {
    match parse_line(line, Some(128), Some(96), 0, None) {
        Some(Parsed::Command(c)) => c,
        other => panic!("{other:?}"),
    }
}

#[tokio::test]
async fn the_sink_sends_a_line_and_takes_the_acknowledgement() {
    let (tx, rx) = mpsc::unbounded_channel();
    let s = Session::new(config("fake:demo"), Some(tx), SessionEnv::default());
    s.create(dry().as_object().unwrap()).await.unwrap();
    s.receive(Incoming::Binary(frame_msg(17))).await.unwrap();
    let c = client(s.clone(), rx, true);
    let frame: Frame = s.ring().newest().unwrap();
    let mut sink = WireSink::new(&s, false);
    let cmd = command("click 10 20");
    let d = dispatch::begin_dispatch(&s, Some(&mut sink), &cmd, &frame).await;
    assert_eq!(d.cmd_id, "c_000000000001");
    let res = sink.execute(&cmd, &frame).await.unwrap();
    assert_eq!(res.error, None);
    assert_eq!(res.posted_client_t, Some(1.25));
    dispatch::withdraw(&s, &d).await;
    let say = command("say \"hi\"");
    let d2 = dispatch::begin_dispatch(&s, Some(&mut sink), &say, &frame).await;
    sink.execute(&say, &frame).await.unwrap();
    s.with_state(|st| assert_eq!(st.acted.len(), 1));
    assert_eq!(
        s.with_state(|st| st.action_times[0]["line"].clone()),
        json!("click 10 20")
    );
    let mut timing = ActionTiming::new(1, 1, "click 10 20");
    timing.extra.insert("verdict".into(), json!("allow"));
    let mut recoveries = 1;
    let after = dispatch::after_dispatch(&s, &cmd, &timing, &mut recoveries, true).await;
    assert_eq!(
        after,
        dispatch::AfterDispatch::Ran {
            acknowledge: true,
            at: Some((10, 20))
        }
    );
    assert_eq!(recoveries, 0);
    drop(d2);
    s.close().await;
    drop(s);
    let seen = tokio::time::timeout(Duration::from_secs(1), c).await;
    if let Ok(Ok(seen)) = seen {
        let started: Vec<&Value> = seen
            .iter()
            .filter(|(k, _)| k == "computer.safety.started")
            .map(|(_, d)| d)
            .collect();
        assert_eq!(started[0]["target"], json!({"x": 10, "y": 20, "display": 0}));
        let sent = seen.iter().find(|(k, _)| k == "computer.commands").unwrap();
        assert_eq!(sent.1["cmds"][0]["line"], "click 10 20");
        assert_eq!(sent.1["cmds"][0]["mode"], "dry-run");
        assert!(seen.iter().any(|(k, d)| k == "say" && d["text"] == "hi"));
    }
}

#[tokio::test]
async fn a_refused_line_is_recoverable_in_background_only() {
    let (tx, _rx) = mpsc::unbounded_channel();
    let s = Session::new(config("fake:demo"), Some(tx), SessionEnv::default());
    s.create(
        json!({"mode": "background", "modes": ["background"]})
            .as_object()
            .unwrap(),
    )
    .await
    .unwrap();
    let cmd = command("click 10 20");
    let mut timing = ActionTiming::new(1, 1, "click 10 20");
    timing.extra.insert("error".into(), json!("no_target_app: none"));
    let mut n = 0;
    for _ in 0..2 {
        match dispatch::after_dispatch(&s, &cmd, &timing, &mut n, false).await {
            dispatch::AfterDispatch::Recover(line) => {
                assert!(line.starts_with("click 10 20 did not run (no_target_app): no app"))
            }
            other => panic!("{other:?}"),
        }
    }
    assert_eq!(
        dispatch::after_dispatch(&s, &cmd, &timing, &mut n, false).await,
        dispatch::AfterDispatch::Stop("command failed or denied")
    );
    timing.extra.insert("error".into(), json!("stale_target"));
    assert_eq!(
        dispatch::after_dispatch(&s, &cmd, &timing, &mut n, false).await,
        dispatch::AfterDispatch::WaitFresh
    );
}

#[tokio::test]
async fn the_gate_asks_the_client_and_reports_its_verdict() {
    let (tx, rx) = mpsc::unbounded_channel();
    let s = Session::new(config("fake:demo"), Some(tx), SessionEnv::default());
    s.create(
        json!({"mode": "drive", "modes": ["drive"], "drive_consent": true})
            .as_object()
            .unwrap(),
    )
    .await
    .unwrap();
    let c = client(s.clone(), rx, true);
    let gate = dispatch::wire_gate(&s, None).unwrap();
    assert!(gate.gate.live && gate.gate.mode == "mutating");
    let cmd = command("press cmd+delete");
    let v = starling_brain::safety::gate::Verdict::new("confirm", "deletes");
    let v = gate.finalize(&cmd, v).await;
    assert_eq!(v.action, "allow");
    assert!(v.reason.ends_with("(confirmed by user)"));
    s.close().await;
    drop(gate);
    drop(s);
    if let Ok(Ok(seen)) = tokio::time::timeout(Duration::from_secs(1), c).await {
        let kinds: Vec<&str> = seen.iter().map(|(k, _)| k.as_str()).collect();
        assert!(
            kinds.contains(&"computer.safety.finished") && kinds.contains(&"confirm.request"),
            "{kinds:?}"
        );
    }
}

#[tokio::test]
async fn reported_held_keys_count_for_the_gate() {
    let (tx, _rx) = mpsc::unbounded_channel();
    let s = Session::new(config("fake:demo"), Some(tx), SessionEnv::default());
    s.create(dry().as_object().unwrap()).await.unwrap();
    s.receive(text("client.state", json!({"held": ["ctrl", "mouse_left"]})))
        .await
        .unwrap();
    let gate = dispatch::wire_gate(&s, None).unwrap();
    let held = gate.gate.held_keys(&[]);
    assert!(held.contains("control"), "{held:?}");
    assert!(gate.gate.mouse_held(&[]));
}

#[tokio::test]
async fn the_connection_needs_a_create_and_answers_bad_events() {
    let (in_tx, in_rx) = mpsc::unbounded_channel();
    let (out_tx, _out_rx) = mpsc::unbounded_channel();
    in_tx.send(text("client.state", json!({}))).unwrap();
    assert_eq!(
        connection(config("fake:demo"), SessionEnv::default(), in_rx, out_tx).await,
        Err(starling_brain::server::INVALID_CREATE.to_string())
    );

    let (in_tx, in_rx) = mpsc::unbounded_channel();
    let (out_tx, mut out_rx) = mpsc::unbounded_channel();
    in_tx.send(text("session.create", dry())).unwrap();
    in_tx.send(text("nope", json!({}))).unwrap();
    in_tx
        .send(text("input.text.append", json!({"text": "hello model"})))
        .unwrap();
    drop(in_tx);
    let (env, _) = env(Script::Hang, true);
    let cfg = Config {
        provider: "openai:gpt-5".into(),
        ..config("x")
    };
    let keyless = cfg.api_key("openai").is_none();
    assert_eq!(connection(cfg, env, in_rx, out_tx).await, Ok(()));
    let ev = events(&mut out_rx);
    let errors: Vec<&Value> = ev.iter().filter(|(k, _)| k == "error").map(|(_, d)| d).collect();
    assert_eq!(
        errors[0],
        &json!({"code": "bad_event", "message": "Invalid event or busy session"})
    );
    if keyless {
        assert_eq!(errors[1]["code"], "missing_key");
    }
}

#[tokio::test]
async fn a_codex_session_starts_its_warm_up_and_still_closes() {
    let (tx, mut rx) = mpsc::unbounded_channel();
    let s = Session::new(config("codex:gpt-5"), Some(tx), SessionEnv::default());
    s.create(dry().as_object().unwrap()).await.unwrap();
    let ev = events(&mut rx);
    assert_eq!(ev[0].0, "session.created");
    // The warm-up runs in the background; a failure there is left for the first request.
    tokio::time::sleep(Duration::from_millis(20)).await;
    s.close().await;
}

// Murmur: the running task's planner can be handed the user's final words (Session::steer); with no task planning,
// nothing takes them.
#[tokio::test]
async fn steer_reaches_the_running_planner_only() {
    let (s, _rx, built) = session("fake:demo", Script::Hang, true, dry()).await;
    assert!(!s.steer("before any task"));
    s.start("summarize the report", StartOptions::user()).await.unwrap();
    for _ in 0..200 {
        if !built.lock().unwrap()[0].ran.lock().unwrap().is_empty() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    assert!(s.steer("the whole request is: open the downloads folder in explorer"));
    assert_eq!(
        built.lock().unwrap()[0].steered.lock().unwrap().clone(),
        ["the whole request is: open the downloads folder in explorer"]
    );
    s.close().await;
    assert!(!s.steer("after the task"));
}

// Murmur: closing the session trips the running planner's kill switch, so what its lines started (a `murmur` request
// under way in Murmur's agent) stops at hang-up.
#[tokio::test]
async fn closing_the_session_trips_the_running_planners_kill_switch() {
    let (s, _rx, built) = session("fake:demo", Script::Hang, true, dry()).await;
    s.start("summarize the report", StartOptions::user()).await.unwrap();
    for _ in 0..200 {
        if !built.lock().unwrap()[0].ran.lock().unwrap().is_empty() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    s.close().await;
    assert_eq!(
        built.lock().unwrap()[0].killed.lock().unwrap().clone(),
        ["the session closed"]
    );
}
