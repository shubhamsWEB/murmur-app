//! act/keys.rs held to tests/fixtures/act_keys.json, recorded from Starling's starling/act/keys.py
//! (docs/starling-port/recorders/act_keys.py).

use starling_brain::act::keys::{
    ALIASES, KEY_CODES, MODIFIER_FLAGS, MODIFIERS, flags_for, normalize_key, normalize_key_as, parse_combo,
    parse_combo_as,
};
use starling_brain::platforms::as_brain_host;
use serde_json::{Value, json};

fn fixture() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/act_keys.json");
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

#[test]
fn tables_match_the_python_in_order() {
    let f = fixture();
    let codes: Vec<Value> = KEY_CODES.iter().map(|(k, v)| json!([k, v])).collect();
    assert_eq!(Value::Array(codes), f["key_codes"]);
    let aliases: Vec<Value> = ALIASES.iter().map(|(k, v)| json!([k, v])).collect();
    assert_eq!(Value::Array(aliases), f["aliases"]);
    let flags: Vec<Value> = MODIFIER_FLAGS.iter().map(|(k, v)| json!([k, v])).collect();
    assert_eq!(Value::Array(flags), f["modifier_flags"]);
    let mut mods: Vec<&str> = MODIFIERS.to_vec();
    mods.sort();
    assert_eq!(json!(mods), f["modifiers"]);
}

#[test]
fn normalize_and_parse_combo_match_for_both_hosts() {
    let f = fixture();
    let cases = f["cases"].as_array().unwrap();
    for c in cases {
        let windows = c["windows"].as_bool().unwrap();
        let arg = c["arg"].as_str().unwrap();
        let got = match c["fn"].as_str().unwrap() {
            "normalize_key" => json!(normalize_key_as(arg, windows)),
            "parse_combo" => json!(parse_combo_as(arg, windows)),
            other => panic!("{other}"),
        };
        assert_eq!(got, c["out"], "{} {arg:?} windows={windows}", c["fn"]);
    }
    // The host-reading forms agree with the explicit ones.
    for (host, windows) in [("macos", false), ("windows", true), ("linux", false)] {
        let _g = as_brain_host(host);
        for c in cases.iter().filter(|c| c["windows"] == windows) {
            let arg = c["arg"].as_str().unwrap();
            let got = match c["fn"].as_str().unwrap() {
                "normalize_key" => json!(normalize_key(arg)),
                _ => json!(parse_combo(arg)),
            };
            assert_eq!(got, c["out"], "{host} {arg:?}");
        }
    }
    assert!(cases.len() > 700);
}

#[test]
fn flags_for_matches() {
    for c in fixture()["flags_for"].as_array().unwrap() {
        let keys: Vec<&str> = c["keys"]
            .as_array()
            .unwrap()
            .iter()
            .map(|k| k.as_str().unwrap())
            .collect();
        assert_eq!(json!(flags_for(&keys)), c["out"], "{keys:?}");
    }
}

// tests/test_act.py
#[test]
fn test_parse_combo_plus_and_aliases() {
    let _g = as_brain_host("macos");
    assert_eq!(parse_combo("+"), None);
    assert_eq!(parse_combo("plus").unwrap(), ["+"]);
    assert_eq!(parse_combo("cmd++").unwrap(), ["cmd", "+"]);
    assert_eq!(parse_combo("cmd+plus").unwrap(), ["cmd", "+"]);
    assert_eq!(
        parse_combo("ctrl+alt+del").unwrap(),
        ["control", "option", "forwarddelete"]
    );
    assert_eq!(parse_combo("cmd+nope"), None);
}
