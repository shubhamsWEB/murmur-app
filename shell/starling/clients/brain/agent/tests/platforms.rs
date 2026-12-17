//! platforms.rs held to tests/fixtures/platforms.json (docs/starling-port/recorders/platforms.py, from Starling's
//! starling/platforms.py).

use starling_brain::platforms::{PLATFORM_NAMES, PLATFORMS, as_brain_host, local_platform, resolve_platform};
use serde_json::{Value, json};

#[test]
fn recorded_cases_match() {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/platforms.json");
    let f: Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    assert_eq!(f["platforms"], json!(PLATFORMS));
    let names: Vec<Value> = PLATFORM_NAMES.iter().map(|(k, v)| json!([k, v])).collect();
    assert_eq!(f["platform_names"], Value::Array(names));
    for c in f["cases"].as_array().unwrap() {
        let host = match c["host"].as_str().unwrap() {
            "darwin" => "macos",
            "win32" => "windows",
            _ => "linux",
        };
        let _g = as_brain_host(host);
        if let Some(want) = c.get("local_platform") {
            assert_eq!(json!(local_platform()), *want, "{host}");
            continue;
        }
        match resolve_platform(c["arg"].as_str()) {
            Ok(p) => assert_eq!(json!(p), c["out"], "{c}"),
            Err(e) => assert_eq!(json!(e), c["error"], "{c}"),
        }
    }
}
