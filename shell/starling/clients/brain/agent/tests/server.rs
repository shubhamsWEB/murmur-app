//! server/{session,dispatch,routines}.rs held to tests/fixtures/server.json (docs/starling-port/recorders/server.py):
//! the helpers, and sessions fed messages that need no planner (each message's events, exception and the session's
//! fields after it).

use std::sync::Arc;

use starling_brain::commands::{Parsed, parse_line};
use starling_brain::config::Config;
use starling_brain::server::dispatch;
use starling_brain::server::routines;
use starling_brain::server::session::{
    self, Incoming, Outgoing, RunResult, Session, SessionEnv, failure_message, failure_note, history_hint, insert_text,
    key_vendor, memory_hint, point_of,
};
use starling_brain::types::Frame;
use serde_json::{Map, Value, json};
use tokio::sync::mpsc;

fn fixture() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/server.json");
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

fn s(v: &Value) -> &str {
    v.as_str().unwrap()
}

fn unhex(h: &str) -> Vec<u8> {
    (0..h.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&h[i..i + 2], 16).unwrap())
        .collect()
}

fn opt_str(v: &Value) -> Option<&str> {
    v.as_str()
}

#[test]
fn hints_text_and_failures() {
    let f = fixture();
    let h = &f["helpers"];
    for c in h["memory_hint"].as_array().unwrap() {
        assert_eq!(memory_hint(s(&c[0])), s(&c[1]));
    }
    for c in h["history_hint"].as_array().unwrap() {
        let rows: Vec<(String, String, bool)> = c[0]
            .as_array()
            .unwrap()
            .iter()
            .map(|r| (s(&r[0]).into(), s(&r[1]).into(), r[2].as_bool().unwrap()))
            .collect();
        assert_eq!(history_hint(&rows), s(&c[1]));
    }
    for c in h["insert_text"].as_array().unwrap() {
        assert_eq!(insert_text(s(&c[0])), s(&c[1]), "{c}");
    }
    for c in h["failure"].as_array().unwrap() {
        let r = &c[0];
        let result = RunResult {
            status: s(&r["status"]).into(),
            summary: s(&r["summary"]).into(),
            turns: r["turns"].as_i64().unwrap(),
            error: opt_str(&r["error"]).map(str::to_string),
            failed_model: s(&r["failed_model"]).into(),
            ..RunResult::default()
        };
        let message = failure_message(&result);
        assert_eq!(message, s(&c[1]), "{r}");
        assert_eq!(failure_note(&result, &message), s(&c[2]), "{r}");
    }
    for c in h["point"].as_array().unwrap() {
        let want = c[1]
            .as_object()
            .map(|o| (o["x"].as_f64().unwrap(), o["y"].as_f64().unwrap()));
        let arg = if c[0].is_null() { None } else { Some(&c[0]) };
        assert_eq!(point_of(arg), want, "{c}");
    }
    for c in h["key_vendor"].as_array().unwrap() {
        assert_eq!(key_vendor(s(&c[0])).as_deref(), opt_str(&c[1]), "{c}");
    }
    assert_eq!(dispatch::DryRunOnly::MESSAGE, s(&h["dry_run_only"]));
    for c in h["missing_key"].as_array().unwrap() {
        assert_eq!(dispatch::MissingKey::new(s(&c[0]), s(&c[1])).to_string(), s(&c[2]));
    }
}

#[test]
fn dispatch_helpers() {
    let f = fixture();
    let h = &f["helpers"];
    for c in h["recoverable"].as_array().unwrap() {
        // Python's isinstance(error, str): a number is not an error text.
        let error = c[0].as_str();
        assert_eq!(dispatch::recoverable(error, s(&c[1])), opt_str(&c[2]), "{c}");
    }
    for c in h["cmd_serial"].as_array().unwrap() {
        let arg = if c[0].is_null() { None } else { Some(&c[0]) };
        // serde_json reads the 22-digit one as a float.
        assert_eq!(dispatch::cmd_serial(arg) as f64, c[1].as_f64().unwrap(), "{c}");
    }
    for c in h["client_to_session"].as_array().unwrap() {
        let frame = Frame::new(Vec::new(), 10, 10, 5.0).with_meta(c[1].as_object().unwrap().clone());
        let at = if c[0].is_null() { None } else { Some(&c[0]) };
        assert_eq!(dispatch::client_to_session(at, Some(&frame)), c[2].as_f64(), "{c}");
    }
    for c in h["scripted"].as_array().unwrap() {
        assert_eq!(dispatch::scripted(opt_str(&c[0])), c[1].as_bool().unwrap(), "{c}");
    }
    for c in h["reported_name"].as_array().unwrap() {
        assert_eq!(dispatch::reported_name(s(&c[0])), s(&c[1]), "{c}");
    }
    for c in h["reported_held"].as_array().unwrap() {
        let mut state = Map::new();
        state.insert("held".into(), c[0].clone());
        let got: Vec<String> = dispatch::reported_held(&state).into_iter().collect();
        let want: Vec<String> = c[1].as_array().unwrap().iter().map(|v| s(v).to_string()).collect();
        assert_eq!(got, want, "{c}");
    }
}

#[test]
fn targets_stale_frames_and_copies() {
    let f = fixture();
    let h = &f["helpers"];
    let frames: Map<String, Value> = h["frames"].as_object().unwrap().clone();
    let jpeg = |name: &str| -> Arc<[u8]> { Arc::from(unhex(s(&frames[name]))) };
    let size = |name: &str| {
        let img = dispatch::decode_frame(&jpeg(name)).unwrap();
        (img.width as i64, img.height as i64)
    };
    let mut meta = Map::new();
    meta.insert("display".into(), json!(2));
    for c in h["dispatch_frames"].as_array().unwrap() {
        let name = s(&c["frame"]);
        let (w, hh) = size(name);
        let parsed = parse_line(s(&c["line"]), Some(w), Some(hh), 0, None);
        let cmd = match parsed {
            Some(Parsed::Command(cmd)) => cmd,
            _ => {
                assert_eq!(c["rejected"], json!(true), "{c}");
                continue;
            }
        };
        let fr = Frame::new(jpeg(name), w, hh, 1.0).with_seq(3).with_meta(meta.clone());
        assert_eq!(
            dispatch::target(&cmd, &fr).unwrap_or(Value::Null),
            c["target"],
            "{}",
            c["line"]
        );
        if cmd.verb == "copy" {
            match (dispatch::crop_png(&fr, &cmd.args), &c["crop"]) {
                (None, Value::Null) => {}
                (Some(png), want) => {
                    use base64::Engine;
                    let bytes = base64::engine::general_purpose::STANDARD
                        .decode(s(&png["png"]))
                        .unwrap();
                    let decoder = png::Decoder::new(std::io::Cursor::new(bytes));
                    let mut reader = decoder.read_info().unwrap();
                    let mut buf = vec![0; reader.output_buffer_size()];
                    let info = reader.next_frame(&mut buf).unwrap();
                    buf.truncate(info.buffer_size());
                    assert_eq!(png["width"], want["width"]);
                    assert_eq!(png["height"], want["height"]);
                    assert_eq!(info.color_type, png::ColorType::Rgb);
                    assert_eq!(buf, unhex(s(&want["pixels"])), "{} on {name}", c["line"]);
                }
                (got, want) => panic!("{}: {got:?} vs {want}", c["line"]),
            }
        }
        for st in c["stale"].as_array().unwrap() {
            let other = s(&st[0]);
            let (ow, oh) = size(other);
            let latest = Frame::new(jpeg(other), ow, oh, 2.5).with_seq(4).with_meta(meta.clone());
            assert_eq!(
                dispatch::stale(&cmd, &fr, Some(&latest), st[1].as_f64().unwrap()),
                st[2].as_bool().unwrap(),
                "{} on {name} vs {other}",
                c["line"]
            );
        }
        assert_eq!(
            dispatch::stale(&cmd, &fr, Some(&fr), 9.0),
            c["stale_same"].as_bool().unwrap()
        );
        let mut other_display = Map::new();
        other_display.insert("display".into(), json!(9));
        let moved = Frame::new(jpeg(name), w, hh, 2.5).with_seq(4).with_meta(other_display);
        assert_eq!(
            dispatch::stale(&cmd, &fr, Some(&moved), 9.0),
            c["stale_display"].as_bool().unwrap()
        );
    }
}

#[test]
fn routine_catalog_match_and_handoff() {
    let f = fixture();
    let r = &f["routines"];
    for c in r["catalog"].as_array().unwrap() {
        let got = match routines::catalog(c[0].as_object().unwrap()) {
            Ok(cat) => Value::Object(cat.iter().map(|(k, v)| (k.clone(), v.payload())).collect()),
            Err(e) => json!({"error": "ValueError", "message": e}),
        };
        assert_eq!(got, c[1], "{}", c[0]);
    }
    let plan = &r["plan"];
    let cat = routines::catalog(
        json!({"routines": [{"name": "Morning Mail", "plan": plan}, {"name": "go.", "plan": plan}]})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    for c in r["match"].as_array().unwrap() {
        let got = routines::match_(&cat, s(&c[0]), c[1].as_bool().unwrap()).map(|r| r.payload());
        assert_eq!(got.unwrap_or(Value::Null), c[2], "{c}");
    }
    let routine = starling_brain::tasks::routines::Routine::read(plan).unwrap();
    for c in r["handoff"].as_array().unwrap() {
        let extras: Vec<Map<String, Value>> = c[0]
            .as_array()
            .unwrap()
            .iter()
            .map(|e| {
                let mut m = Map::new();
                if !e.is_null() {
                    m.insert("error".into(), e.clone());
                }
                m
            })
            .collect();
        assert_eq!(routines::handoff(&extras, &routine), s(&c[1]), "{c}");
    }
}

fn config() -> Config {
    Config {
        provider: "fake".into(),
        decider: "fake".into(),
        stt: "fake:search".into(),
        data_dir: String::new(),
        runs_dir: "/nonexistent".into(),
        ..Config::default()
    }
}

fn snapshot(sess: &Session) -> Value {
    let frames: Vec<Value> = sess
        .ring()
        .latest(16)
        .iter()
        .map(|f| json!([f.seq, f.width, f.height, f.changed, Value::Object(f.meta.snapshot())]))
        .collect();
    let tasks: Vec<Value> = sess
        .tasks()
        .list(None)
        .iter()
        .map(|t| json!([t.id, t.title, t.status]))
        .collect();
    let received = sess.elements().received();
    sess.with_state(|st| {
        json!({
            "mode": st.mode,
            "modes": st.modes.iter().collect::<Vec<_>>(),
            "consent": st.consent,
            "status": st.status,
            "display": st.display,
            "displays": st.displays.keys().collect::<Vec<_>>(),
            "target_app": st.target_app,
            "capture_mode": st.capture_mode,
            "platform": st.platform,
            "confirmations": st.confirmations,
            "app_notes": st.app_notes,
            "capabilities": st.capabilities.iter().collect::<Vec<_>>(),
            "memory": st.memory,
            "routines": st.routines.keys().collect::<Vec<_>>(),
            "state": st.state.0.iter().map(|(k, v)| json!([k, v])).collect::<Vec<_>>(),
            "draw_notes": st.draw_notes,
            "stopped": st.stopped.iter().collect::<Vec<_>>(),
            "frames": frames,
            "tasks": tasks,
            "audio": st.audio.len(),
            "audio_overflow": st.audio_overflow,
            "request_pointer": st.request_pointer.map(|(x, y)| json!({"x": x, "y": y})),
            "elements": received,
        })
    })
}

/// The events a step sent, without their per-session ids.
fn drain(rx: &mut mpsc::UnboundedReceiver<Outgoing>) -> Vec<Value> {
    let mut out = vec![];
    while let Ok(m) = rx.try_recv() {
        if let Outgoing::Text(t) = m {
            let e: Value = serde_json::from_str(&t).unwrap();
            assert!(s(&e["id"]).starts_with("evt_") && e["ts"].as_f64().unwrap() >= 0.0);
            let mut data = e["data"].clone();
            if let Some(o) = data.as_object_mut() {
                o.remove("session");
            }
            out.push(json!([e["type"], data]));
        }
    }
    out
}

fn without_session(sent: &Value) -> Vec<Value> {
    sent.as_array()
        .unwrap()
        .iter()
        .map(|e| {
            let mut e = e.clone();
            if let Some(o) = e[1].as_object_mut() {
                o.remove("session");
            }
            e
        })
        .collect()
}

async fn run_steps(steps: &[Value]) {
    let (tx, mut rx) = mpsc::unbounded_channel();
    let sess = Session::new(config(), Some(tx), SessionEnv::default());
    for (i, step) in steps.iter().enumerate() {
        let msg = &step["msg"];
        let outcome = if msg.get("__create__").is_some() {
            sess.create(msg["data"].as_object().unwrap())
                .await
                .map(|()| Value::Null)
        } else if msg.get("__call__").is_some() {
            let args = msg["args"].as_object().cloned().unwrap_or_default();
            sess.call(s(&msg["op"]), &args).await
        } else if let Some(h) = msg.get("hex") {
            sess.receive(Incoming::Binary(unhex(s(h)))).await.map(|()| Value::Null)
        } else if let Some(head) = msg.get("head") {
            let mut b = unhex(s(head));
            b.resize(b.len() + msg["zeros"].as_u64().unwrap() as usize, 0);
            sess.receive(Incoming::Binary(b)).await.map(|()| Value::Null)
        } else {
            sess.receive(Incoming::Text(s(msg).to_string()))
                .await
                .map(|()| Value::Null)
        };
        tokio::task::yield_now().await;
        let want = &step["outcome"];
        match (&outcome, want.get("error")) {
            (Ok(v), None) => assert_eq!(*v, want["result"], "step {i}: {msg}"),
            (Err(e), Some(name)) => {
                // Pillow's and the struct module's own texts are not the port's; the Hub answers all of these with
                // bad_event.
                if ["ValueError", "KeyError", "JSONDecodeError"].contains(&s(name)) {
                    assert_eq!(
                        (e.name.as_str(), e.message.as_str()),
                        (s(name), s(&want["message"])),
                        "step {i}: {msg}"
                    );
                }
            }
            (got, _) => panic!("step {i}: {msg}: {got:?} vs {want}"),
        }
        assert_eq!(drain(&mut rx), without_session(&step["sent"]), "step {i}: {msg}");
        assert_eq!(snapshot(&sess), step["state"], "step {i}: {msg}");
    }
    sess.close().await;
}

#[tokio::test]
async fn sessions_without_a_planner() {
    let f = fixture();
    for steps in f["sessions"]["create"].as_array().unwrap() {
        run_steps(steps.as_array().unwrap()).await;
    }
    for name in ["frames", "audio", "events"] {
        run_steps(f["sessions"][name].as_array().unwrap()).await;
    }
}

#[test]
fn header_size_is_python_struct() {
    assert_eq!(session::HEADER_SIZE, 13);
}
