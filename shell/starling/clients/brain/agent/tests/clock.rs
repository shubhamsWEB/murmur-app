//! clock.rs and types.rs held to tests/fixtures/clock.json and types.json (foundations-swift's recorder of
//! Starling's starling/clock.py and starling/types.py, docs/starling-port/recorders/clock.py).

use starling_brain::clock::{ActionTiming, CLOCKS, SessionClock, ms};
use starling_brain::types::{DisplayGeometry, Frame, Message, ToolSpec};
use serde_json::{Value, json};

fn fixture(name: &str) -> Value {
    let path = format!("{}/tests/fixtures/{name}", env!("CARGO_MANIFEST_DIR"));
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

#[test]
fn ms_and_action_timing_match() {
    let f = fixture("clock.json");
    assert_eq!(f["clocks"], json!(CLOCKS));
    for c in f["ms"].as_array().unwrap() {
        assert_eq!(json!(ms(c["a"].as_f64(), c["b"].as_f64())), c["out"], "{c}");
    }
    for c in f["timings"].as_array().unwrap() {
        let m = &c["marks"];
        let mut t = ActionTiming::new(3, 1, "click 10 10");
        t.frame_t = m["frame_t"].as_f64();
        t.request_t = m["request_t"].as_f64();
        t.headers_t = m["headers_t"].as_f64();
        t.line_start_t = m["line_start_t"].as_f64();
        t.line_done_t = m["line_done_t"].as_f64();
        t.dispatched_t = m["dispatched_t"].as_f64();
        t.app_response_t = m["app_response_t"].as_f64();
        t.feedback_t = m["feedback_t"].as_f64();
        t.extra.insert("verdict".into(), json!("allow"));
        t.extra.insert("n".into(), json!(2));
        assert_eq!(t.clocks().to_json(), c["clocks"], "{m}");
        assert_eq!(json!(t.format()), c["format"], "{m}");
        assert_eq!(t.to_dict(), c["to_dict"], "{m}");
    }
}

#[test]
fn types_match() {
    let f = fixture("types.json");
    assert_eq!(
        DisplayGeometry::new(0, 0.0, 0.0, 10.0, 10.0).to_json(),
        f["display_defaults"]
    );
    let fr = Frame::new(Vec::new(), 1, 1, 0.0);
    let d = &f["frame_defaults"];
    assert_eq!(json!(fr.seq), d["seq"]);
    assert_eq!(d["display"], Value::Null);
    assert!(fr.display.is_none());
    assert_eq!(json!(fr.changed), d["changed"]);
    assert_eq!(json!(fr.diff), d["diff"]);
    assert_eq!(json!(fr.label), d["label"]);
    assert_eq!(Value::Object(fr.meta.snapshot()), d["meta"]);
    assert_eq!(Message::user("hi").to_json(), f["message"]);
    assert_eq!(ToolSpec::new("n", "d").to_json(), f["tool_spec"]);
    for c in f["frames"].as_array().unwrap() {
        let hex = c["jpeg_hex"].as_str().unwrap();
        let bytes: Vec<u8> = (0..hex.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap())
            .collect();
        let fr = Frame::new(bytes, 4, 2, 0.0);
        assert_eq!(json!(fr.b64()), c["b64"]);
        assert_eq!(json!(fr.data_url()), c["data_url"]);
        assert_eq!(json!(fr.mime()), c["mime"]);
    }
}

#[tokio::test(start_paused = true)]
async fn session_clock_follows_the_monotonic_clock() {
    let c = SessionClock::new();
    let a = c.now();
    tokio::time::sleep(std::time::Duration::from_millis(250)).await;
    let b = c.now();
    assert!((b - a - 0.25).abs() < 1e-9, "{a} {b}");
    // tests/test_routines.py moves the session start back.
    c.set_t0_mono(c.t0_mono() - 0.05);
    assert!((c.now() - b - 0.05).abs() < 1e-9);
}
