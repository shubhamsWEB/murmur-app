//! brain/loop.rs (port of Starling's src/starling/brain/loop.py, MIT) against the Python:
//! - every scenario of tests/fixtures/brain_loop.json (docs/starling-port/recorders/brain_loop.py): whole runs with the
//!   fakes, held to what the Python loop decided (result, timings and verdicts, planner requests, posted events,
//!   confirmed lines, feedback, tasks, decider questions, telemetry);
//! - Starling's loop tests that check timing, ordering and cancellation (test_brain.py, test_stream_repeats.py,
//!   test_cli_stops_on_refusal.py, test_stop_before_send.py), ported.

mod brain_support;

use std::sync::Arc;
use std::time::Duration;

use brain_support::*;
use starling_brain::brain::r#loop::{
    ANSWER_KEY, AXElement, BrainConfig, CommandSink, global_shortcut, moves_focus, return_keycodes, same_app,
    timing_table,
};
use starling_brain::commands::{Parsed, parse_line};
use starling_brain::types::Frame;
use serde_json::{Map, Value, json};

fn rt() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
}

fn fixture() -> Value {
    let p = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/brain_loop.json");
    serde_json::from_str(&std::fs::read_to_string(p).unwrap()).unwrap()
}

fn spec_of(s: &Value) -> Spec {
    let scripts: Vec<String> = s["scripts"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| v.as_str().unwrap().into())
        .collect();
    let mut spec = Spec::new(&scripts.iter().map(String::as_str).collect::<Vec<_>>());
    spec.chunk = s.get("chunk").and_then(Value::as_u64).unwrap_or(100000) as usize;
    spec.unreliable_seed = s.get("unreliable_seed").and_then(Value::as_i64).map(|v| v as i128);
    spec.restart_after = s.get("restart_after").and_then(Value::as_i64);
    spec.answers = match s.get("answers") {
        Some(Value::Null) => None,
        Some(a) => Some(a.clone()),
        None => Some(json!({"risk": 0, "step_done": 0.9})),
    };
    spec.decider_mode = s.get("decider_mode").and_then(Value::as_str).map(String::from);
    let mut cfg = BrainConfig {
        max_turns: 3,
        ..BrainConfig::default()
    };
    if let Some(c) = s.get("cfg").and_then(Value::as_object) {
        for (k, v) in c {
            match k.as_str() {
                "max_turns" => cfg.max_turns = v.as_i64().unwrap(),
                "dry_run" => cfg.dry_run = v.as_bool().unwrap(),
                "app_response_timeout_s" => cfg.app_response_timeout_s = v.as_f64().unwrap(),
                "early_done_threshold" => cfg.early_done_threshold = v.as_f64(),
                "verify_done" => cfg.verify_done = v.as_bool().unwrap(),
                "guide" => cfg.guide = v.as_bool().unwrap(),
                "draw" => cfg.draw = v.as_bool().unwrap(),
                "background" => cfg.background = v.as_bool().unwrap(),
                "app_client" => cfg.app_client = v.as_bool().unwrap(),
                "platform" => cfg.platform = v.as_str().map(String::from),
                "coordinate_space" => cfg.coordinate_space = v.as_str().unwrap().into(),
                "language" => cfg.language = v.as_str().unwrap().into(),
                other => panic!("cfg {other}"),
            }
        }
    }
    spec.cfg = cfg;
    if let Some(g) = s.get("gate") {
        spec.gate_platform = g.get("platform").and_then(Value::as_str).map(String::from);
        spec.gate_live = g.get("live").and_then(Value::as_bool).unwrap_or(false);
        spec.gate_confirmations = g.get("confirmations").and_then(Value::as_bool).unwrap_or(true);
        spec.confirm = g.get("confirm").and_then(Value::as_bool);
    }
    spec.executor_live = s.get("executor_live").and_then(Value::as_bool).unwrap_or(false);
    spec.moves = match s.get("screen_moves") {
        Some(Value::String(e)) if e == "each" => Moves::Each,
        Some(Value::Number(n)) => Moves::First(n.as_u64().unwrap() as usize),
        _ => Moves::Never,
    };
    if let Some(f) = s.get("frame").and_then(Value::as_array) {
        spec.frame = (f[0].as_i64().unwrap(), f[1].as_i64().unwrap());
    }
    spec.with_display = s.get("display").and_then(Value::as_bool).unwrap_or(true);
    spec
}

const TELEMETRY: &[(&str, Option<&[&str]>)] = &[
    ("rejected", None),
    ("after_done", None),
    ("stream_diverged", None),
    ("stream_gap", None),
    ("guide_refused", None),
    ("background_refused", None),
    ("draw_refused", None),
    ("stroke_limit", None),
    ("repeat_skipped", None),
    ("stop_skipped", None),
    ("asked", None),
    ("done_check", None),
    ("run_done", None),
    ("early_done", Some(&["turn"])),
    ("turn", Some(&["turn", "frame_seq", "context", "elements"])),
    (
        "turn_done",
        Some(&[
            "turn",
            "commands",
            "text",
            "prose",
            "repeated_chunks",
            "reordered_chunks",
            "restarts",
        ]),
    ),
    ("interrupt", None),
    ("interrupt_ignored", None),
    ("decision_error", None),
    ("provider_error", None),
];

fn observe(spec: &Value) -> Map<String, Value> {
    let made = make(spec_of(spec));
    let task = spec.get("task").and_then(Value::as_str).unwrap_or("t").to_string();
    {
        let mut st = made.brain.state();
        if let Some(h) = spec.get("hints").and_then(Value::as_array) {
            st.hints.extend(h.iter().map(|v| v.as_str().unwrap().to_string()));
        }
        if let Some(h) = spec.get("transcript").and_then(Value::as_array) {
            st.transcript.extend(h.iter().map(|v| v.as_str().unwrap().to_string()));
        }
        if let Some(c) = spec.get("cursor").and_then(Value::as_array) {
            let (x, y) = (c[0].as_f64().unwrap(), c[1].as_f64().unwrap());
            st.cursor = Some(Arc::new(move || Ok((x, y))));
        }
    }
    let result =
        match rt().block_on(async { tokio::time::timeout(Duration::from_secs(20), made.brain.run(&task)).await }) {
            Ok(r) => r.unwrap(),
            Err(_) => {
                let mut o = Map::new();
                o.insert("result".into(), json!("timed out (20 s)"));
                return o;
            }
        };
    let mut o = Map::new();
    o.insert(
        "result".into(),
        json!([
            result.status,
            result.summary,
            result.turns,
            result.commands,
            result.error,
            result.verified_p,
            result.failed_model
        ]),
    );
    o.insert(
        "timings".into(),
        Value::Array(
            result
                .timing_values()
                .iter()
                .map(|t| {
                    let mut e = t.extra.clone();
                    e.remove("risk_ms");
                    e.remove("app_frame_seq");
                    json!([t.command, t.turn, t.index, e])
                })
                .collect(),
        ),
    );
    o.insert(
        "calls".into(),
        Value::Array(
            made.provider
                .calls
                .lock()
                .unwrap()
                .iter()
                .map(|c| json!([c.messages[0].content, c.messages[1].content, c.images]))
                .collect(),
        ),
    );
    o.insert(
        "posted".into(),
        json!(made.posted().iter().map(|e| e.describe()).collect::<Vec<_>>()),
    );
    let st = made.brain.state();
    o.insert("confirmed".into(), json!(st.confirmed));
    o.insert("feedback".into(), json!(st.feedback));
    o.insert("said".into(), json!(st.said));
    o.insert("takeovers".into(), json!(st.takeovers));
    drop(st);
    o.insert(
        "tasks".into(),
        Value::Array(
            made.brain
                .tasks
                .list(None)
                .iter()
                .map(|t| json!([t.id, t.title, t.status]))
                .collect(),
        ),
    );
    o.insert("notes".into(), json!(made.brain.tasks.notes(None, 10)));
    o.insert("held".into(), json!(made.sink.held().describe()));
    o.insert(
        "gate_held".into(),
        json!(made.gate.held_set().iter().cloned().collect::<Vec<_>>()),
    );
    o.insert(
        "decider".into(),
        Value::Array(
            made.decider
                .as_ref()
                .map(|d| d.calls())
                .unwrap_or_default()
                .into_iter()
                .filter(|c| c.questions != ["risk"])
                .map(|c| json!([c.questions, c.images, c.text]))
                .collect(),
        ),
    );
    o.insert("asked".into(), json!(made.asked.lock().unwrap().clone()));
    let mut tele = Map::new();
    for ev in made.telemetry_events() {
        let ty = ev["type"].as_str().unwrap().to_string();
        let Some((_, keep)) = TELEMETRY.iter().find(|(t, _)| *t == ty) else {
            continue;
        };
        let fields: Map<String, Value> = ev
            .iter()
            .filter(|(k, _)| *k != "t" && *k != "type" && keep.is_none_or(|ks| ks.contains(&k.as_str())))
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        tele.entry(ty)
            .or_insert_with(|| json!([]))
            .as_array_mut()
            .unwrap()
            .push(Value::Object(fields));
    }
    o.insert("telemetry".into(), Value::Object(tele));
    o
}

#[test]
fn every_recorded_scenario_runs_as_in_the_python() {
    let fx = fixture();
    let scenarios = fx["scenarios"].as_array().unwrap();
    assert!(scenarios.len() >= 70);
    let mut bad: Vec<String> = vec![];
    for sc in scenarios {
        let name = sc["name"].as_str().unwrap();
        let got = observe(&sc["spec"]);
        let want = sc["observed"].as_object().unwrap();
        for (k, w) in want {
            let g = got.get(k).cloned().unwrap_or(Value::Null);
            if g != *w {
                bad.push(format!("{name}.{k}:\n  rust:   {g}\n  python: {w}"));
            }
        }
    }
    assert!(bad.is_empty(), "{} differences:\n{}", bad.len(), bad.join("\n"));
}

// ------------------------------------------------------------------------------------ test_brain.py, ported

#[test]
fn commands_dispatch_while_model_is_still_streaming() {
    let mut s = Spec::new(&[&format!("click 10 10\n{}\ndone \"ok\"\n", "x".repeat(200))]);
    s.delay_s = 0.005;
    let m = make(s);
    let r = rt().block_on(m.brain.run("test")).unwrap();
    assert_eq!(r.status, "done");
    let first = r.timing_values()[0].clone();
    let done_at = m.provider.timing.get().done_at.unwrap();
    assert!(m.brain.clock.from_mono(done_at) - first.dispatched_t.unwrap() > 0.1);
    let kinds: Vec<String> = m.posted().iter().take(3).map(|e| e.kind.clone()).collect();
    assert_eq!(kinds, ["mouse_move", "mouse_down", "mouse_up"]);
}

#[test]
fn cancelled_run_releases_held_input() {
    let mut s = Spec::new(&[&format!("hold shift\n{}\n", "x".repeat(2000))]);
    s.delay_s = 0.01;
    let m = make(s);
    rt().block_on(async {
        let b = m.brain.clone();
        let run = tokio::spawn(async move { b.run("t").await });
        for _ in 0..200 {
            tokio::time::sleep(Duration::from_millis(10)).await;
            if m.sink.held().keys == ["shift"] {
                break;
            }
        }
        assert_eq!(m.sink.held().keys, ["shift"]);
        m.brain.cancel();
        let r = run.await.unwrap();
        assert!(r.unwrap_err().is_cancelled());
    });
    assert!(m.sink.held().keys.is_empty());
    let last = m.posted().last().cloned().unwrap();
    assert_eq!((last.kind.as_str(), last.key.as_deref()), ("key_up", Some("shift")));
}

#[test]
fn kill_switch_stops_run() {
    let mut s = Spec::new(&[&"click 1 1\n".repeat(50)]);
    s.delay_s = 0.01;
    let m = make(s);
    let r = rt().block_on(async {
        let ks = m.killswitch.clone();
        let posted = m.posted.clone();
        tokio::spawn(async move {
            while posted.lock().unwrap().is_empty() {
                tokio::task::yield_now().await;
            }
            ks.trigger("test");
        });
        m.brain.run("t").await.unwrap()
    });
    assert_eq!(r.status, "stopped");
    assert!(r.timings.len() < 50);
}

#[test]
fn target_decider_sees_the_newest_frame() {
    let mut s = Spec::new(&["done \"ok\"\n"]);
    s.cfg.verify_done = false;
    let m = make(s);
    {
        let mut st = m.brain.state();
        st.cursor = Some(Arc::new(|| Ok((50.0, 30.0))));
        st.ax_chain = Some(Arc::new(|_, _| {
            Ok(vec![
                AXElement::new("AXButton", "Save"),
                AXElement::new("AXWindow", "Editor"),
            ])
        }));
        st.transcript.push("What does this do?".into());
    }
    m.ring.push(
        Frame::new(b"new screen".to_vec(), 1280, 831, 0.0).with_display(display()),
        None,
    );
    rt().block_on(m.brain.run("Explain the control")).unwrap();
    let calls = m.decider.as_ref().unwrap().calls();
    let target: Vec<_> = calls.iter().filter(|c| c.questions == ["target"]).collect();
    assert_eq!(target.len(), 1);
    assert_eq!(target[0].text, "User said: What does this do?");
    assert!(
        m.brain
            .state()
            .hints
            .iter()
            .any(|h| h.starts_with("User most likely means: Button 'Save'"))
    );
}

#[test]
fn early_step_done_ends_task_before_the_next_turn_acts() {
    let mut s = Spec::new(&["click 10 10\n", "click 20 20\ndone \"x\"\n"]);
    s.cfg.app_response_timeout_s = 0.05;
    s.cfg.dry_run = false;
    let m = make(s);
    let d = m.decider.clone().unwrap();
    // delay_s 0.05 on the step_done answer, as in the Python test
    let d2 = Arc::new(ScenarioDecider {
        answers: std::sync::Mutex::new(d.answers.lock().unwrap().clone()),
        mode: None,
        delay_s: 0.05,
        calls: std::sync::Mutex::new(vec![]),
        on_risk: std::sync::Mutex::new(None),
    });
    m.brain.state().decider = Some(d2.clone());
    let r = rt().block_on(m.brain.run("t")).unwrap();
    assert_eq!((r.status.as_str(), r.verified_p, r.turns), ("done", Some(0.9), 1));
    assert!(r.summary.contains("step_done"));
    assert_eq!(m.n_calls(), 2);
    assert_eq!(m.clicks(), 1);
    assert_eq!(
        r.timing_values().iter().map(|t| t.command.clone()).collect::<Vec<_>>(),
        ["click 10 10"]
    );
}

#[test]
fn timing_table_names_the_clocks() {
    let m = make(Spec::new(&["done \"finished\"\n"]));
    let r = rt().block_on(m.brain.run("t")).unwrap();
    let table = timing_table(&r.timing_values());
    assert!(table.contains("obs") && table.contains("done"));
}

#[test]
fn small_changes_and_new_windows() {
    let m = make(Spec::new(&["done \"x\"\n"]));
    let f = Frame::new(vec![], 1000, 500, 0.0);
    f.meta.insert("changed_rect", json!([]));
    assert!(m.brain.small_change(&f, None));
    f.meta.insert("changed_rect", json!([0, 0, 50, 50]));
    assert!(m.brain.small_change(&f, None));
    f.meta.insert("changed_rect", json!([0, 0, 400, 300]));
    assert!(!m.brain.small_change(&f, None));
    f.meta.remove("changed_rect");
    assert!(!m.brain.small_change(&f, None));
    let base = Frame::new(vec![], 1000, 500, 0.0);
    base.meta.insert("windows", json!(1));
    let g = Frame::new(vec![], 1000, 500, 1.0);
    g.meta.insert("changed_rect", json!([10, 10, 40, 20]));
    g.meta.insert("windows", json!(1));
    assert!(m.brain.small_change(&g, Some(&base)));
    g.meta.insert("windows", json!(2));
    assert!(!m.brain.small_change(&g, Some(&base)));
    let h = Frame::new(vec![], 1000, 560, 1.0);
    h.meta.insert("changed_rect", json!([10, 10, 40, 20]));
    h.meta.insert("windows", json!(1));
    assert!(!m.brain.small_change(&h, Some(&base)));
}

// ------------------------------------------------------------------------- test_stream_repeats.py, ported

const PLAN: &str = "click 100 200\ntype \"cats\"\nclick 300 400\npress return\ndone \"searched\"\n";

#[test]
fn the_brain_runs_each_line_once_from_an_unreliable_provider() {
    for seed in 0..12 {
        let mut s = Spec::live(&[PLAN]);
        s.cfg.max_turns = 1;
        s.unreliable_seed = Some(seed);
        let m = make(s);
        let r = rt().block_on(m.brain.run("search for cats")).unwrap();
        assert_eq!(m.clicks(), 2, "seed {seed}");
        assert_eq!(m.typed(), ["cats"]);
        let cmds: Vec<String> = r.timing_values().iter().map(|t| t.command.clone()).collect();
        assert_eq!(
            cmds,
            [
                "click 100 200",
                "type \"cats\"",
                "click 300 400",
                "press return",
                "done \"searched\""
            ]
        );
    }
}

// ------------------------------------------------------------------ test_cli_stops_on_refusal.py, ported

#[test]
fn esc_twice_mid_drag_lets_go_where_the_mouse_went_down() {
    let mut s = Spec::live(&["move 10 72\nhold mouse\nmove 70 74\nwait 200\nmove 90 74\ndone \"x\"\n"]);
    s.cfg.max_turns = 3;
    s.answers = Some(json!({"risk": 0, "step_done": 0.9}));
    let m = make(s);
    let ks = m.killswitch.clone();
    let posted = m.posted.clone();
    *m.sink.after.lock().unwrap() = Some(Arc::new(move |_c| {
        let mid_drag = posted.lock().unwrap().iter().any(|e| e.kind == "mouse_drag");
        if mid_drag && !ks.stopped() {
            ks.trigger("Esc pressed twice");
        }
    }));
    let r = rt().block_on(m.brain.run("drag")).unwrap();
    assert_eq!(r.status, "stopped");
    let p = m.posted();
    let down = &p[0];
    assert_eq!(down.kind, "mouse_move");
    assert_eq!(p.iter().filter(|e| e.kind == "mouse_down").count(), 1);
    let (back, up) = (&p[p.len() - 2], &p[p.len() - 1]);
    assert_eq!((back.kind.as_str(), up.kind.as_str()), ("mouse_drag", "mouse_up"));
    assert_eq!((back.x, back.y), (down.x, down.y));
    assert_eq!((up.x, up.y), (down.x, down.y));
}

#[test]
fn takeover_while_the_gate_decides_skips_the_typing_line() {
    let script = format!("type \"{}\"\npress return\ndone \"filled\"\n", "x".repeat(45));
    let mut s = Spec::live(&[&script]);
    s.cfg.max_turns = 3;
    s.answers = Some(json!({"risk": 0, "step_done": 0.9}));
    s.executor_live = true;
    let m = make(s);
    let b = Arc::downgrade(&m.brain);
    *m.decider.as_ref().unwrap().on_risk.lock().unwrap() = Some(Arc::new(move || {
        if let Some(b) = b.upgrade() {
            b.interrupt("user mouse_move", None, None);
        }
    }));
    rt().block_on(m.brain.run("fill the form")).unwrap();
    assert!(m.posted().is_empty());
    assert!(
        m.confirmed()
            .iter()
            .any(|l| l.starts_with("type") && l.ends_with("(skipped: interrupted)"))
    );
}

#[test]
fn the_keys_that_answer_a_terminal_confirmation_are_not_a_takeover() {
    let m = make(Spec::new(&["done \"x\"\n"]));
    let now = starling_brain::clock::monotonic();
    {
        let mut st = m.brain.state();
        st.answering = true;
        st.asked_t = now - 1.0;
    }
    m.brain.interrupt(ANSWER_KEY, Some(16), Some(now));
    assert!(!m.brain.interrupted.is_set() && m.brain.takeovers() == 0);
    {
        let mut st = m.brain.state();
        st.answering = false;
        st.answered_t = now;
    }
    // A Return just after the prompt closed is still its answer; any other key is a takeover.
    m.brain
        .interrupt(ANSWER_KEY, Some(return_keycodes()[0]), Some(now + 0.05));
    assert!(!m.brain.interrupted.is_set());
    m.brain.interrupt(ANSWER_KEY, Some(0), Some(now + 0.05));
    assert!(m.brain.interrupted.is_set() && m.brain.takeovers() == 1);
    // A key pressed before the prompt opened is a takeover even while it is open.
    m.brain.interrupted.clear();
    m.brain.state().answering = true;
    m.brain.interrupt(ANSWER_KEY, Some(16), Some(now - 2.0));
    assert!(m.brain.interrupted.is_set() && m.brain.takeovers() == 2);
    // Only user input counts as a takeover.
    m.brain.interrupt("needs_replan", None, None);
    assert_eq!(m.brain.takeovers(), 2);
}

// ------------------------------------------------------------------------------------- module functions

fn cmd(line: &str) -> starling_brain::commands::Command {
    match parse_line(line, Some(1280), Some(800), 0, None) {
        Some(Parsed::Command(c)) => c,
        other => panic!("{line}: {other:?}"),
    }
}

#[test]
fn focus_shortcuts_and_app_names() {
    assert!(moves_focus(&cmd("click 1 1")) && moves_focus(&cmd("press tab")) && moves_focus(&cmd("hold a")));
    assert!(
        !moves_focus(&cmd("press shift")) && !moves_focus(&cmd("hold cmd")) && !moves_focus(&cmd("scroll 1 1 0 3"))
    );
    assert!(moves_focus(&cmd("release all")));
    assert!(global_shortcut(&cmd("press cmd+space"), Some("macos")).unwrap());
    assert!(!global_shortcut(&cmd("press cmd+space"), Some("windows")).unwrap());
    assert!(global_shortcut(&cmd("press win"), Some("windows")).unwrap());
    assert!(global_shortcut(&cmd("press alt+tab"), Some("linux")).unwrap());
    assert!(global_shortcut(&cmd("press rightcmd+tab"), Some("macos")).unwrap());
    assert!(!global_shortcut(&cmd("press control+space"), Some("linux")).unwrap());
    assert!(global_shortcut(&cmd("press a"), Some("beos")).is_err());
    assert!(same_app("Chrome", "Google Chrome") && same_app("Downloads", "Finder") && same_app("Safari.app", "safari"));
    assert!(!same_app("Mail", "Notes") && !same_app("", "Notes"));
}
