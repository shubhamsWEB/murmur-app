//! act/executor.rs held to tests/fixtures/act_executor.json (foundations-swift's recorder of Starling's
//! starling/act/executor.py, docs/starling-port/recorders/act_executor.py), plus the executor tests of
//! tests/test_act.py (kill switch during typing, a failing backend, user input while typing).

use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::{Arc, Mutex};

use starling_brain::act::events::OSEvent;
use starling_brain::act::executor::{Backend, BackendError, DryRunBackend, Executor};
use starling_brain::clock::SessionClock;
use starling_brain::safety::killswitch::KillSwitch;
use starling_brain::types::{DisplayGeometry, Frame};
use starling_lines::commands::{Command, Parsed, parse_line};
use serde_json::{Map, Value, json};

fn fixture() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/act_executor.json");
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

/// asdict() of an event, coordinates as floats (Python keeps an int where it was given one).
fn ev_json(e: &OSEvent) -> Value {
    e.to_json()
}

fn norm_events(v: &Value) -> Value {
    Value::Array(
        v.as_array()
            .unwrap()
            .iter()
            .map(|e| {
                let mut e = e.clone();
                for k in ["x", "y"] {
                    if let Some(f) = e[k].as_f64() {
                        e[k] = json!(f);
                    }
                }
                e
            })
            .collect(),
    )
}

fn frame_of(spec: &Value) -> Option<Frame> {
    let spec = spec.as_object()?;
    let mut f = Frame::new(
        Vec::new(),
        spec["width"].as_i64().unwrap(),
        spec["height"].as_i64().unwrap(),
        0.0,
    );
    if let Some(d) = spec["display"].as_object() {
        f.display = Some(DisplayGeometry {
            display_id: d["display_id"].as_i64().unwrap(),
            x: d["x"].as_f64().unwrap(),
            y: d["y"].as_f64().unwrap(),
            width_pt: d["width_pt"].as_f64().unwrap(),
            height_pt: d["height_pt"].as_f64().unwrap(),
            scale: d["scale"].as_f64().unwrap(),
            is_main: d["is_main"].as_bool().unwrap(),
        });
    }
    Some(f)
}

fn pair(p: Option<(f64, f64)>) -> Value {
    p.map_or(Value::Null, |(x, y)| json!([x, y]))
}

fn norm_pair(v: &Value) -> Value {
    match v.as_array() {
        Some(a) => json!([a[0].as_f64().unwrap(), a[1].as_f64().unwrap()]),
        None => Value::Null,
    }
}

#[tokio::test(start_paused = true)]
async fn recorded_scenarios_match() {
    let f = fixture();
    let scenarios = f["scenarios"].as_array().unwrap();
    for s in scenarios {
        let name = s["name"].as_str().unwrap();
        let backend = DryRunBackend::new();
        let log = backend.log();
        let ks = Arc::new(KillSwitch::default());
        let mut x = Executor::new(
            Box::new(backend),
            Arc::new(SessionClock::new()),
            Some(ks.clone()),
            s["live"].as_bool().unwrap(),
        );
        let frame = frame_of(&s["frame"]);
        for row in s["steps"].as_array().unwrap() {
            let step = row["step"].as_str().unwrap();
            let what = format!("{name}: {step}");
            let before = log.lock().unwrap().len();
            if step == "release_all" {
                let released: Vec<Value> = x.release_all().iter().map(ev_json).collect();
                assert_eq!(Value::Array(released), norm_events(&row["released"]), "{what}");
            } else if step == "stop" {
                ks.trigger("test");
            } else {
                let c = &row["command"];
                let cmd = Command::new(
                    c["verb"].as_str().unwrap(),
                    c["args"].as_object().cloned().unwrap_or_else(Map::new),
                    c["raw"].as_str().unwrap(),
                    0,
                );
                let res = x.execute(&cmd, frame.as_ref()).await.unwrap();
                let r = &row["result"];
                let events: Vec<Value> = res.events.iter().map(ev_json).collect();
                assert_eq!(Value::Array(events), norm_events(&r["events"]), "{what}");
                assert_eq!(json!(res.error), r["error"], "{what}");
                assert_eq!(json!(res.injected), r["injected"], "{what}");
                assert_eq!(json!(res.posted_t.is_some()), r["posted"], "{what}");
            }
            let posted: Vec<Value> = log.lock().unwrap()[before..].iter().map(ev_json).collect();
            assert_eq!(Value::Array(posted), norm_events(&row["posted"]), "{what}: posted");
            let st = &row["state"];
            assert_eq!(json!(x.held.keys), st["keys"], "{what}");
            assert_eq!(json!(x.held.button), st["button"], "{what}");
            assert_eq!(pair(x.pointer), norm_pair(&st["pointer"]), "{what}: pointer");
            assert_eq!(pair(x.pressed_at), norm_pair(&st["pressed_at"]), "{what}: pressed_at");
        }
    }
    assert!(scenarios.len() >= 17);
}

// ---- tests/test_act.py

fn parse(line: &str) -> Command {
    match parse_line(line, None, None, 0, None, false) {
        Some(Parsed::Command(c)) => c,
        other => panic!("{line}: {other:?}"),
    }
}

type AfterPost = Box<dyn FnMut(&OSEvent) -> Result<(), BackendError> + Send>;

/// A backend that records, then does what the test needs after each post.
struct Hooked {
    posted: Arc<Mutex<Vec<OSEvent>>>,
    after: AfterPost,
}

impl Backend for Hooked {
    fn post(&mut self, e: &OSEvent) -> Result<(), BackendError> {
        (self.after)(e)?;
        self.posted.lock().unwrap().push(e.clone());
        Ok(())
    }
}

#[tokio::test]
async fn test_failed_chord_releases_only_posted_keys() {
    let posted = Arc::new(Mutex::new(vec![]));
    let backend = Hooked {
        posted: posted.clone(),
        after: Box::new(|e| {
            if e.key.as_deref() == Some("a") {
                return Err(BackendError("unavailable".into()));
            }
            Ok(())
        }),
    };
    let mut ex = Executor::new(Box::new(backend), Arc::new(SessionClock::new()), None, false);
    assert_eq!(
        ex.execute(&parse("press cmd+a"), None).await.unwrap_err().0,
        "unavailable"
    );
    let got: Vec<(String, String)> = posted
        .lock()
        .unwrap()
        .iter()
        .map(|e| (e.kind.clone(), e.key.clone().unwrap()))
        .collect();
    assert_eq!(
        got,
        [
            ("key_down".to_string(), "cmd".to_string()),
            ("key_up".into(), "cmd".into())
        ]
    );
    assert!(ex.held.keys.is_empty());
}

async fn typing_stopped_at(size: usize, stop_at: usize) {
    let ks = Arc::new(KillSwitch::default());
    let posted = Arc::new(Mutex::new(vec![]));
    let chunks = Arc::new(AtomicI64::new(0));
    let (k2, c2) = (ks.clone(), chunks.clone());
    let backend = Hooked {
        posted: posted.clone(),
        after: Box::new(move |e| {
            if e.kind == "unicode" && c2.fetch_add(1, Ordering::SeqCst) + 1 == stop_at as i64 {
                // asyncio's call_soon: the stop lands at the executor's next yield.
                let k = k2.clone();
                tokio::spawn(async move { k.trigger("stop") });
            }
            Ok(())
        }),
    };
    let mut ex = Executor::new(Box::new(backend), Arc::new(SessionClock::new()), Some(ks.clone()), true);
    ex.execute(&parse("hold shift"), None).await.unwrap();
    let result = ex
        .execute(&parse(&format!("type \"{}\"", "x".repeat(size))), None)
        .await
        .unwrap();
    assert!(result.error.as_deref() == Some("stopped by kill switch") && !result.injected);
    let posted = posted.lock().unwrap().clone();
    let kinds: Vec<&str> = posted.iter().map(|e| e.kind.as_str()).collect();
    let mut want = vec!["key_down"];
    want.extend(std::iter::repeat_n("unicode", stop_at));
    want.push("key_up");
    assert_eq!(kinds, want, "{size} {stop_at}");
    assert_eq!(result.events, posted[1..posted.len() - 1]);
    let typed: String = result.events.iter().map(|e| e.text.clone().unwrap()).collect();
    assert_eq!(typed, "x".repeat(size.min(20 * stop_at)));
    assert!(posted.last().unwrap().key.as_deref() == Some("shift") && ex.held.keys.is_empty());
}

#[tokio::test]
async fn test_live_typing_honours_a_stop_even_during_the_last_chunk() {
    for (size, stop_at) in [(7, 1), (45, 1), (45, 3)] {
        typing_stopped_at(size, stop_at).await;
    }
}

#[tokio::test]
async fn test_live_typing_ignores_earlier_input_and_its_own_tagged_events() {
    // The user's input before the line does not count; the executor's own events never do.
    let user_events = Arc::new(AtomicI64::new(1));
    let posted = Arc::new(Mutex::new(vec![]));
    let backend = Hooked {
        posted: posted.clone(),
        after: Box::new(|_| Ok(())),
    };
    let mut ex = Executor::new(Box::new(backend), Arc::new(SessionClock::new()), None, true);
    let u = user_events.clone();
    ex.user_event_count = Some(Arc::new(move || u.load(Ordering::SeqCst)));
    let text = format!("{}{}last", "a".repeat(20), "b".repeat(20));
    let result = ex.execute(&parse(&format!("type \"{text}\"")), None).await.unwrap();
    assert!(result.error.is_none() && result.injected);
    let texts: Vec<String> = posted.lock().unwrap().iter().map(|e| e.text.clone().unwrap()).collect();
    assert_eq!(texts, ["a".repeat(20), "b".repeat(20), "last".to_string()]);
}

#[tokio::test]
async fn typing_stops_when_the_user_takes_over() {
    let user_events = Arc::new(AtomicI64::new(0));
    let u = user_events.clone();
    let backend = Hooked {
        posted: Arc::new(Mutex::new(vec![])),
        after: Box::new(move |_| {
            u.fetch_add(1, Ordering::SeqCst); // the user typed while the first chunk went out
            Ok(())
        }),
    };
    let mut ex = Executor::new(Box::new(backend), Arc::new(SessionClock::new()), None, true);
    let u = user_events.clone();
    ex.user_event_count = Some(Arc::new(move || u.load(Ordering::SeqCst)));
    let result = ex
        .execute(&parse(&format!("type \"{}\"", "x".repeat(45))), None)
        .await
        .unwrap();
    assert_eq!(result.error.as_deref(), Some("typing interrupted by user input"));
    assert_eq!(result.events.len(), 1);
}

#[tokio::test]
async fn test_live_typing_stops_on_esc_twice_during_the_last_chunk() {
    // Esc x2 reaches the kill switch as the input monitor would feed it.
    let ks = Arc::new(KillSwitch::default());
    let k = ks.clone();
    let posted = Arc::new(Mutex::new(vec![]));
    let backend = Hooked {
        posted: posted.clone(),
        after: Box::new(move |e| {
            if e.kind == "unicode" {
                k.on_escape(10.0);
                k.on_escape(10.2);
            }
            Ok(())
        }),
    };
    let mut ex = Executor::new(Box::new(backend), Arc::new(SessionClock::new()), Some(ks.clone()), true);
    ex.execute(&parse("hold shift"), None).await.unwrap();
    let result = ex.execute(&parse("type \"seven!!\""), None).await.unwrap();
    assert_eq!(ks.reason().as_deref(), Some("Esc pressed twice"));
    assert!(result.error.as_deref() == Some("stopped by kill switch") && !result.injected);
    let kinds: Vec<String> = posted.lock().unwrap().iter().map(|e| e.kind.clone()).collect();
    assert_eq!(kinds, ["key_down", "unicode", "key_up"]);
    assert!(ex.held.keys.is_empty());
}

#[tokio::test]
async fn test_executor_dry_run_records_and_honours_killswitch() {
    let ks = Arc::new(KillSwitch::default());
    let backend = DryRunBackend::new();
    let log = backend.log();
    let mut ex = Executor::new(
        Box::new(backend),
        Arc::new(SessionClock::new()),
        Some(ks.clone()),
        false,
    );
    let frame = Frame::new(Vec::new(), 1280, 831, 0.0).with_display(DisplayGeometry::new(1, 0.0, 0.0, 1512.0, 982.0));
    let r = ex.execute(&parse("click 10 10"), Some(&frame)).await.unwrap();
    assert!(r.error.is_none() && !r.injected && log.lock().unwrap().len() == 3);
    let r = ex.execute(&parse("say \"hi\""), Some(&frame)).await.unwrap();
    assert!(r.events.is_empty());
    ks.trigger("test");
    let r = ex.execute(&parse("click 10 10"), Some(&frame)).await.unwrap();
    assert_eq!(r.error.as_deref(), Some("stopped by kill switch"));
}

#[tokio::test(start_paused = true)]
async fn a_cancelled_line_lets_go() {
    // Python lets go on CancelledError; here, when the execute future is dropped mid-line.
    let backend = DryRunBackend::new();
    let log = backend.log();
    let mut ex = Executor::new(Box::new(backend), Arc::new(SessionClock::new()), None, false);
    let frame = Frame::new(Vec::new(), 100, 100, 0.0);
    let drag = parse("drag 0 0 50 50");
    {
        let fut = ex.execute(&drag, Some(&frame));
        let _ = tokio::time::timeout(std::time::Duration::from_millis(60), fut).await;
    }
    let posted = log.lock().unwrap().clone();
    assert_eq!(posted.last().unwrap().kind, "mouse_up");
    assert!(!ex.held.has_button());
}
