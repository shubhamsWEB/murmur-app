//! The session on the real planner loop (`dispatch::loop_factory`): a scripted model's lines go through the wire
//! gate, get command ids, reach the client as `computer.commands`, and the task ends as test_server.py's do.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use starling_brain::config::Config;
use starling_brain::providers::fake::FakeProvider;
use starling_brain::server::dispatch::loop_factory;
use starling_brain::server::session::{
    BrainFactory, BrainParts, Incoming, Outgoing, Session, SessionEnv, StartOptions,
};
use serde_json::{Value, json};
use tokio::sync::mpsc;

fn config() -> Config {
    Config {
        provider: "fake".into(),
        decider: "fake".into(),
        stt: "fake:search".into(),
        data_dir: String::new(),
        runs_dir: "/nonexistent".into(),
        max_seconds: 20.0,
        ..Config::default()
    }
}

/// The loop's factory with a scripted model in place of the configured one.
fn scripted(script: Vec<&str>) -> BrainFactory {
    let inner = loop_factory(None);
    let script: Vec<String> = script.into_iter().map(str::to_string).collect();
    Arc::new(move |mut parts: BrainParts| {
        if parts.provider.is_some() {
            parts.provider = Some(Arc::new(FakeProvider::new("", Some(script.clone()))));
        }
        inner(parts)
    })
}

fn jpeg() -> Vec<u8> {
    let img =
        starling_brain::capture::gate::Image::new(starling_brain::capture::gate::Mode::Rgb, 128, 96, &[255, 255, 255]);
    starling_brain::capture::gate::encode_jpeg(&img, 75).unwrap()
}

fn frame_msg(seq: u32, ts: f64) -> Vec<u8> {
    let mut m = vec![1u8];
    m.extend_from_slice(&ts.to_be_bytes());
    m.extend_from_slice(&seq.to_be_bytes());
    m.extend_from_slice(&jpeg());
    m
}

fn text(kind: &str, data: Value) -> Incoming {
    Incoming::Text(json!({"type": kind, "data": data}).to_string())
}

/// The client: acknowledges every command (and sends a fresh frame after it), records every event.
fn client(s: Session, mut rx: mpsc::UnboundedReceiver<Outgoing>, seen: Arc<Mutex<Vec<(String, Value)>>>) {
    tokio::spawn(async move {
        let mut seq = 18u32;
        while let Some(m) = rx.recv().await {
            let Outgoing::Text(t) = m else { continue };
            let e: Value = serde_json::from_str(&t).unwrap();
            let kind = e["type"].as_str().unwrap().to_string();
            let data = e["data"].clone();
            seen.lock().unwrap().push((kind.clone(), data.clone()));
            if kind == "computer.commands" {
                let id = data["cmds"][0]["cmd_id"].clone();
                let _ = s
                    .receive(text(
                        "computer.command.results",
                        json!({"results": [{"cmd_id": id, "ok": true, "at": 1.0}]}),
                    ))
                    .await;
                let _ = s.receive(Incoming::Binary(frame_msg(seq, 2.0 + seq as f64))).await;
                seq += 1;
            }
        }
    });
}

async fn until_idle(s: &Session) {
    for _ in 0..2000 {
        if !s.turn_busy() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    panic!("the task never ended");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_scripted_task_runs_its_lines_through_the_client() {
    let (tx, rx) = mpsc::unbounded_channel();
    let env = SessionEnv {
        brain: Some(scripted(vec!["click 10 20\ndone \"clicked it\"\n"])),
        ..SessionEnv::default()
    };
    let s = Session::new(config(), Some(tx), env);
    s.create(
        json!({"mode": "dry-run", "modes": ["dry-run", "background"]})
            .as_object()
            .unwrap(),
    )
    .await
    .unwrap();
    s.receive(Incoming::Binary(frame_msg(17, 0.5))).await.unwrap();
    let seen = Arc::new(Mutex::new(vec![]));
    client(s.clone(), rx, seen.clone());
    s.start("press the button", StartOptions::user()).await.unwrap();
    until_idle(&s).await;
    tokio::time::sleep(Duration::from_millis(50)).await;
    let seen = seen.lock().unwrap().clone();
    let kinds: Vec<&str> = seen.iter().map(|(k, _)| k.as_str()).collect();
    let cmds: Vec<&Value> = seen
        .iter()
        .filter(|(k, _)| k == "computer.commands")
        .map(|(_, d)| d)
        .collect();
    let lines: Vec<&Value> = cmds.iter().map(|c| &c["cmds"][0]["line"]).collect();
    // `done` goes through the gate and to the client too, as in the Python.
    assert_eq!(lines, [&json!("click 10 20"), &json!("done \"clicked it\"")]);
    let item = &cmds[0]["cmds"][0];
    assert_eq!(item["cmd_id"], "c_000000000001");
    assert_eq!(item["line"], "click 10 20");
    assert_eq!(item["mode"], "dry-run");
    assert_eq!(item["target"], json!({"x": 10, "y": 20, "display": 0}));
    assert!(kinds.contains(&"computer.safety.started") && kinds.contains(&"computer.safety.finished"));
    assert!(kinds.contains(&"clock.report"), "{kinds:?}");
    let done = seen.iter().rev().find(|(k, _)| k == "task.updated").unwrap();
    assert_eq!(done.1["state"], "done", "{seen:?}");
    assert_eq!(done.1["notes"], json!(["clicked it"]));
    assert_eq!(
        seen.last().unwrap(),
        &("computer.label.updated".to_string(), json!({"label": "Listening"}))
    );
    s.close().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn mcp_act_runs_lines_without_a_model() {
    let (tx, rx) = mpsc::unbounded_channel();
    let env = SessionEnv {
        brain: Some(scripted(vec![])),
        ..SessionEnv::default()
    };
    let s = Session::new(config(), Some(tx), env);
    s.create(json!({"mode": "dry-run", "modes": ["dry-run"]}).as_object().unwrap())
        .await
        .unwrap();
    s.receive(Incoming::Binary(frame_msg(17, 0.5))).await.unwrap();
    let seen = Arc::new(Mutex::new(vec![]));
    client(s.clone(), rx, seen.clone());
    let out = s
        .call(
            "act",
            json!({"lines": ["move 5 5", "click 10 20"]}).as_object().unwrap(),
        )
        .await
        .unwrap();
    let out: Vec<String> = serde_json::from_value(out).unwrap();
    assert_eq!(out.len(), 2, "{out:?}");
    assert!(out.iter().all(|l| l.ends_with("(ok)")), "{out:?}");
    let ids: Vec<Value> = seen
        .lock()
        .unwrap()
        .iter()
        .filter(|(k, _)| k == "computer.commands")
        .map(|(_, d)| d["cmds"][0]["cmd_id"].clone())
        .collect();
    assert_eq!(ids, [json!("c_000000000001"), json!("c_000000000002")]);
    let bad = s
        .call("act", json!({"lines": ["click 10"]}).as_object().unwrap())
        .await
        .unwrap_err();
    assert_eq!(bad.message, "invalid command batch");
    s.close().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn stop_ends_a_running_task_and_lets_go_of_the_mouse() {
    let (tx, rx) = mpsc::unbounded_channel();
    let inner = loop_factory(None);
    let factory: BrainFactory = Arc::new(move |mut parts: BrainParts| {
        if parts.provider.is_some() {
            let slow = FakeProvider::new(
                "",
                Some(vec![
                    "move 20 20\nhold mouse\nmove 30 30\nmove 40 40\nmove 50 50\nmove 60 60\n".into(),
                ]),
            )
            .with_chunk(12)
            .with_delays(0.3, 0.0);
            parts.provider = Some(Arc::new(slow));
        }
        inner(parts)
    });
    let env = SessionEnv {
        brain: Some(factory),
        ..SessionEnv::default()
    };
    let s = Session::new(config(), Some(tx), env);
    s.create(json!({"mode": "dry-run", "modes": ["dry-run"]}).as_object().unwrap())
        .await
        .unwrap();
    s.receive(Incoming::Binary(frame_msg(17, 0.5))).await.unwrap();
    let seen = Arc::new(Mutex::new(vec![]));
    client(s.clone(), rx, seen.clone());
    s.start("drag something", StartOptions::user()).await.unwrap();
    for _ in 0..300 {
        // The hold has run (its clocks went out): the brain knows the button is down.
        if seen
            .lock()
            .unwrap()
            .iter()
            .any(|(k, d)| k == "clock.report" && d["cmd_id"] == "c_000000000002")
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    s.receive(text("computer.input.nack", json!({}))).await.unwrap();
    assert!(!s.turn_busy());
    tokio::time::sleep(Duration::from_millis(100)).await;
    let seen = seen.lock().unwrap().clone();
    let lines: Vec<Value> = seen
        .iter()
        .filter(|(k, _)| k == "computer.commands")
        .map(|(_, d)| d["cmds"][0]["line"].clone())
        .collect();
    assert!(lines.contains(&json!("hold mouse")), "{lines:?} {seen:?}");
    assert_eq!(
        lines.last(),
        Some(&json!("release mouse")),
        "{lines:?} {:?}",
        seen.iter().map(|(k, d)| format!("{k} {d}")).collect::<Vec<_>>()
    );
    assert!(seen.contains(&("computer.label.updated".to_string(), json!({"label": "Paused"}))));
    let last_task = seen.iter().rev().find(|(k, _)| k == "task.updated").unwrap();
    assert_eq!(last_task.1["state"], "stopped");
    s.close().await;
}

/// A pointer lane that asks for one click and reports done.
struct OneClick;

impl starling_brain::point::Pointer for OneClick {
    fn name(&self) -> &str {
        "fake-dexter"
    }

    fn point<'a>(
        &'a self,
        _instruction: &'a str,
        _frames: &'a starling_brain::capture::ring::FrameRing,
        dispatch: starling_brain::point::Dispatch,
        _should_stop: starling_brain::point::ShouldStop,
        _stop_after_press: bool,
    ) -> starling_brain::point::BoxFut<'a, starling_brain::point::PointResult> {
        Box::pin(async move {
            let ran = dispatch("click 30 40".into()).await;
            starling_brain::point::PointResult {
                status: if ran == Ok(true) { "done".into() } else { "error".into() },
                lines: vec!["click 30 40".into()],
                steps: 1,
                ..Default::default()
            }
        })
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_point_line_goes_through_the_pointer_lane_and_the_client() {
    use starling_brain::server::dispatch::{PointerFactory, PointerLane};
    let lanes: PointerFactory = Arc::new(|_spec, _cfg, ring| {
        Ok(Some(Arc::new(PointerLane {
            pointer: Arc::new(OneClick),
            ring,
        }) as Arc<dyn starling_brain::brain::r#loop::BrainPointer>))
    });
    let inner = loop_factory(Some(lanes));
    let factory: BrainFactory = Arc::new(move |mut parts: BrainParts| {
        if parts.provider.is_some() {
            parts.provider = Some(Arc::new(FakeProvider::new(
                "",
                Some(vec!["point \"Click Apply\"\ndone \"applied\"\n".into()]),
            )));
        }
        inner(parts)
    });
    let (tx, rx) = mpsc::unbounded_channel();
    let cfg = Config {
        pointer: "dexter:ws://127.0.0.1:8770/ws".into(),
        ..config()
    };
    let s = Session::new(
        cfg,
        Some(tx),
        SessionEnv {
            brain: Some(factory),
            ..SessionEnv::default()
        },
    );
    s.create(
        json!({"mode": "dry-run", "modes": ["dry-run"], "target_app": "Mail", "capture": "app"})
            .as_object()
            .unwrap(),
    )
    .await
    .unwrap();
    s.receive(Incoming::Binary(frame_msg(17, 0.5))).await.unwrap();
    let seen = Arc::new(Mutex::new(vec![]));
    client(s.clone(), rx, seen.clone());
    s.start("apply it", StartOptions::default()).await.unwrap();
    until_idle(&s).await;
    tokio::time::sleep(Duration::from_millis(50)).await;
    let seen = seen.lock().unwrap().clone();
    let lines: Vec<Value> = seen
        .iter()
        .filter(|(k, _)| k == "computer.commands")
        .map(|(_, d)| d["cmds"][0]["line"].clone())
        .collect();
    assert!(lines.contains(&json!("click 30 40")), "{lines:?}");
    let done = seen.iter().rev().find(|(k, _)| k == "task.updated").unwrap();
    assert_eq!(done.1["state"], "done", "{seen:?}");
    s.close().await;
}

#[test]
fn dexter_lanes_come_from_the_pointer_config() {
    let lanes = starling_brain::server::dispatch::dexter_lanes(None);
    let ring = Arc::new(starling_brain::capture::ring::FrameRing::new(4));
    let cfg = config();
    let lane = lanes("dexter:ws://127.0.0.1:8770/ws", &cfg, ring.clone())
        .unwrap()
        .unwrap();
    assert!(!lane.name().is_empty());
    assert!(lanes("off", &cfg, ring.clone()).unwrap().is_none());
    match lanes("other", &cfg, ring) {
        Err(e) => assert!(e.starts_with("unknown pointer 'other'"), "{e}"),
        Ok(_) => panic!("an unknown pointer was accepted"),
    }
}
