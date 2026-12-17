//! safety/killswitch.rs held to tests/fixtures/safety_killswitch.json (docs/starling-port/recorders/
//! safety_killswitch.py, from Starling's starling/safety/killswitch.py), plus tests/test_safety_tasks_capture.py.

use starling_brain::safety::killswitch::KillSwitch;
use serde_json::{Value, json};

#[test]
fn recorded_sequences_match() {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/safety_killswitch.json");
    let f: Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    assert_eq!(f["default_window_s"], json!(KillSwitch::default().window_s));
    for c in f["cases"].as_array().unwrap() {
        let ks = KillSwitch::new(c["window_s"].as_f64().unwrap());
        for s in c["steps"].as_array().unwrap() {
            if let Some(reason) = s["trigger"].as_str() {
                ks.trigger(reason);
            } else {
                assert_eq!(json!(ks.on_escape(s["esc"].as_f64().unwrap())), s["out"], "{c}");
            }
            assert_eq!(json!(ks.stopped()), s["stopped"], "{c}");
            assert_eq!(json!(ks.reason()), s["reason"], "{c}");
        }
    }
}

#[test]
fn test_killswitch_window() {
    let ks = KillSwitch::default();
    assert!(!ks.on_escape(10.0));
    assert!(ks.on_escape(10.9));
    assert!(ks.stopped() && ks.reason().is_some());
}
