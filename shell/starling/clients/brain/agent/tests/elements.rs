//! The port of starling/elements.py (Starling @ e369e3e, MIT) held to the Python.
//!
//! - tests/fixtures/elements.json (docs/starling-port/recorders/elements.py): _clean_text over the test's texts and
//!   every code point, parse_table over valid and malformed payloads, ElementTable.lines / state_text / fits and the
//!   store's operations, as the Python gives them;
//! - repo/tests/test_elements.py (the grammar, table and store tests; the server and gate ones belong to their
//!   modules) and test_element_text.py, ported.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use starling_brain::commands::{Command, LineParser, NORM1000, Parsed, describe_command, parse_line};
use starling_brain::elements::*;
use starling_brain::platforms::as_brain_host;
use serde_json::{Value, json};

fn fixture() -> Value {
    let p = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/elements.json");
    serde_json::from_str(&std::fs::read_to_string(p).unwrap()).unwrap()
}

fn table_json(t: &ElementTable) -> Value {
    json!({
        "table": t.table,
        "frame_seq": t.frame_seq(),
        "width": t.width,
        "height": t.height,
        "elements": t.elements().map(|(n, el)| json!([n, el])).collect::<Vec<_>>(),
        "truncated": t.truncated,
    })
}

fn result(r: Result<ElementTable, String>) -> Value {
    match r {
        Ok(t) => json!({"ok": table_json(&t)}),
        Err(m) => json!({"error": "ValueError", "message": m}),
    }
}

/// JSON ints as Python reads a bool where an int is asked (True is 1).
fn int(v: &Value) -> i64 {
    match v {
        Value::Bool(b) => i64::from(*b),
        v => v.as_i64().unwrap(),
    }
}

// ---------------------------------------------------------------- fixture

#[test]
fn constants_match_python() {
    let f = fixture();
    let k = &f["constants"];
    assert_eq!(json!(MAX_ELEMENTS), k["MAX_ELEMENTS"]);
    assert_eq!(json!(MAX_WIRE_ELEMENTS), k["MAX_WIRE_ELEMENTS"]);
    assert_eq!(json!(MAX_TEXT), k["MAX_TEXT"]);
    assert_eq!(json!(PROMPT_VALUE_CHARS), k["PROMPT_VALUE_CHARS"]);
    assert_eq!(json!(TEXT_KEYS), k["TEXT_KEYS"]);
    assert_eq!(json!(LAYERS), k["LAYERS"]);
    let mut a = ACTIONABLE.to_vec();
    a.sort();
    assert_eq!(json!(a), k["ACTIONABLE"]);
}

#[test]
fn clean_text_matches_python() {
    let f = fixture();
    for c in f["clean_text"].as_array().unwrap() {
        assert_eq!(json!(clean_text(Some(&c[0]))), c[1], "{}", c[0]);
    }
    assert_eq!(clean_text(None), None);
}

#[test]
fn clean_text_reads_every_code_point_as_python() {
    let f = fixture();
    let mut n = 0;
    for run in f["clean_sweep"].as_array().unwrap() {
        let (a, b, code) = (run[0].as_u64().unwrap() as u32, run[1].as_u64().unwrap() as u32, run[2].as_str().unwrap());
        if code == "-" {
            continue; // surrogates: not a char
        }
        for cp in a..=b {
            let ch = char::from_u32(cp).unwrap();
            let got = clean_text(Some(&Value::String(format!("a{ch}b")))).unwrap();
            let want = match code {
                "d" => "ab".to_string(),
                "s" => "a b".to_string(),
                _ => format!("a{ch}b"),
            };
            assert_eq!(got, want, "U+{cp:04X}");
            n += 1;
        }
    }
    assert_eq!(n, 0x110000 - 0x800);
}

#[test]
fn parse_table_matches_python() {
    let f = fixture();
    let cases = f["parse_table"].as_array().unwrap();
    for c in cases {
        assert_eq!(result(parse_table(&c["payload"])), c["o"], "{}", c["payload"].to_string().chars().take(300).collect::<String>());
    }
    assert!(cases.len() > 80);
}

#[test]
fn prompt_lines_state_text_and_fits_match_python() {
    let f = fixture();
    for row in f["tables"].as_array().unwrap() {
        let t = &row["table"];
        let items: Vec<(i64, Value)> =
            t["elements"].as_array().unwrap().iter().map(|p| (p[0].as_i64().unwrap(), p[1].clone())).collect();
        let tb = ElementTable::new(
            t["table"].as_str().unwrap(),
            t["frame_seq"].as_i64().unwrap(),
            t["width"].as_i64().unwrap(),
            t["height"].as_i64().unwrap(),
            items,
            t["truncated"].as_bool().unwrap(),
        );
        for (key, want) in row["lines"].as_object().unwrap() {
            let (space, limit) = key.split_once(':').unwrap();
            let limit = if limit == "None" { MAX_ELEMENTS } else { limit.parse().unwrap() };
            assert_eq!(json!(tb.lines(space, limit)), *want, "{} {key}", row["name"]);
        }
        for (key, want) in row["state_text"].as_object().unwrap() {
            let limit = if key == "None" { 40 } else { key.parse().unwrap() };
            assert_eq!(tb.state_text(limit), want.as_str().unwrap(), "{} {key}", row["name"]);
        }
        for c in row["fits"].as_array().unwrap() {
            assert_eq!(tb.fits(c[0].as_i64().unwrap(), c[1].as_i64().unwrap()), c[2].as_bool().unwrap());
        }
    }
}

#[test]
fn store_operations_match_python() {
    let f = fixture();
    for script in f["store"].as_array().unwrap() {
        let s = ElementStore::new();
        for step in script.as_array().unwrap() {
            let op = step["op"].as_array().unwrap();
            let got = match op[0].as_str().unwrap() {
                "for_frame" => json!(s.for_frame(int(&op[1]), int(&op[2])).map(|t| t.table.clone())),
                "receive" => match s.receive(&op[1]) {
                    Ok(()) => Value::Null,
                    Err(m) => json!({"error": "ValueError", "message": m}),
                },
                "put" => {
                    s.put(parse_table(&op[1]).unwrap());
                    Value::Null
                }
                "clear" => {
                    s.clear();
                    Value::Null
                }
                other => panic!("{other}"),
            };
            assert_eq!(got, step["o"], "{}", step["op"]);
            assert_eq!(json!(s.latest().map(|t| json!([t.table, t.frame_seq()]))), step["latest"], "{}", step["op"]);
            assert_eq!(json!(s.received()), step["received"], "{}", step["op"]);
        }
    }
}

// --------------------------------------------- tests/test_elements.py

const W: i64 = 128;
const H: i64 = 96;

fn field() -> Value {
    json!({"n": 1, "role": "AXTextField", "placeholder": "Search", "id": "search-field", "x": 4, "y": 10, "w": 80, "h": 16})
}
fn search() -> Value {
    json!({"n": 2, "role": "AXButton", "title": "Search", "id": "search-button", "x": 90, "y": 10, "w": 30, "h": 16})
}
fn send() -> Value {
    json!({"n": 3, "role": "AXButton", "title": "Send", "id": "send-button", "x": 4, "y": 60, "w": 30, "h": 16})
}
fn result_label() -> Value {
    json!({"n": 4, "role": "AXStaticText", "value": "No search yet", "id": "result-label", "x": 4, "y": 34, "w": 80, "h": 14})
}

fn with(mut el: Value, k: &str, v: Value) -> Value {
    el[k] = v;
    el
}

fn payload(els: &[Value], table: &str, seq: i64) -> Value {
    json!({"table": table, "frame_seq": seq, "frame": [W, H], "elements": els})
}

fn table(els: &[Value]) -> ElementTable {
    parse_table(&payload(els, "t1", 17)).unwrap()
}

fn cmd(p: Option<Parsed>) -> Command {
    match p {
        Some(Parsed::Command(c)) => c,
        other => panic!("{other:?}"),
    }
}

#[test]
fn live_and_planner_wait_on_the_same_store() {
    let rt = tokio::runtime::Builder::new_multi_thread().enable_all().build().unwrap();
    rt.block_on(async {
        let store = Arc::new(ElementStore::new());
        let initial = store.put(parse_table(&payload(&[field()], "t1", 1)).unwrap());
        let live: Vec<_> = (0..2)
            .map(|_| {
                let (s, i) = (store.clone(), initial.clone());
                tokio::spawn(async move { s.next_table(Some(&i)).await })
            })
            .collect();
        let planner = {
            let s = store.clone();
            tokio::spawn(async move { s.wait_for(2, W, H, 5.0).await })
        };
        tokio::time::sleep(Duration::from_millis(20)).await;
        store.receive(&json!({"table": "t1", "frame_seq": 2, "frame": [W, H], "unchanged": true})).unwrap();
        let got = tokio::time::timeout(Duration::from_secs(2), planner).await.unwrap().unwrap().unwrap();
        assert!(Arc::ptr_eq(&got, &initial), "the same table, moved on to frame 2");
        assert_eq!(initial.frame_seq(), 2);
        assert!(!live.iter().any(|t| t.is_finished()));
        let updated = store.put(parse_table(&payload(&[field(), search()], "t2", 3)).unwrap());
        for t in live {
            let got = tokio::time::timeout(Duration::from_secs(2), t).await.unwrap().unwrap();
            assert!(Arc::ptr_eq(&got, &updated));
        }
    });
}

#[test]
fn element_lines_parse_against_the_table() {
    let _host = as_brain_host("macos");
    let t = table(&[field(), search(), send()]);
    let e = Some(t.as_elements());
    let p = cmd(parse_line("press #2", None, None, 0, e));
    assert_eq!((p.verb.as_str(), &p.args["el"], &p.args["table"]), ("el_press", &json!(2), &json!("t1")));
    assert_eq!(p.args["element"]["title"], "Search");
    let c = cmd(parse_line("click #3", None, None, 0, e));
    assert_eq!((c.verb.as_str(), c.raw.as_str(), c.as_written()), ("el_press", "press #3", "click #3"));
    let ty = cmd(parse_line(r#"type #1 "Jev \"x\"\n""#, None, None, 0, e));
    assert_eq!((ty.verb.as_str(), &ty.args["text"]), ("el_type", &json!("Jev \"x\"\n")));
    assert_eq!(cmd(parse_line(&ty.raw, None, None, 0, e)).args["text"], ty.args["text"]);
    assert_eq!(cmd(parse_line("focus #1", None, None, 0, e)).verb, "el_focus");
    assert_eq!(cmd(parse_line("- press #2", None, None, 0, e)).verb, "el_press");
    assert_eq!(cmd(parse_line("`press #2`", None, None, 0, e)).verb, "el_press");
}

#[test]
fn element_lines_are_rejected_without_a_usable_table() {
    let t = table(&[field(), with(search(), "enabled", json!(false))]);
    for (line, why) in [
        ("press #2", "no element table"),
        ("press #9", "no element #9"),
        ("press #2 left", "no options"),
        ("rightclick #2", "no options"),
        ("type #1 Jev", "quoted text"),
        ("focus 3", "needs #N"),
    ] {
        let e = if why == "no element table" { None } else { Some(t.as_elements()) };
        match parse_line(line, None, None, 0, e) {
            Some(Parsed::Rejected(r)) => assert!(r.reason.contains(why), "{line}: {}", r.reason),
            other => panic!("{line}: {other:?}"),
        }
    }
    match parse_line("press #2", None, None, 0, Some(t.as_elements())) {
        Some(Parsed::Rejected(r)) => assert!(r.reason.contains("disabled")),
        other => panic!("{other:?}"),
    }
    assert_eq!(parse_line("Focus on the search field", None, None, 0, None), None);
    assert_eq!(cmd(parse_line("press return", None, None, 0, Some(t.as_elements()))).verb, "press");
    assert_eq!(cmd(parse_line("type \"#1 hello\"", None, None, 0, Some(t.as_elements()))).args["text"], "#1 hello");
}

#[test]
fn line_parser_threads_the_table_in_grid_space() {
    let t = table(&[field(), search()]);
    let mut p = LineParser::new(Some(W), Some(H), NORM1000, Some(t.as_elements().clone())).unwrap();
    let out = p.feed("press #2\nclick 500 500\n");
    let (Parsed::Command(a), Parsed::Command(b)) = (&out[0], &out[1]) else { panic!("{out:?}") };
    assert_eq!(a.verb, "el_press");
    assert_eq!((b.int("x"), b.int("y")), (64, 48));
}

#[test]
fn table_privacy_and_validation() {
    let off = json!({"n": 5, "role": "AXMenuBarItem", "title": "File", "x": 0, "y": -30, "w": 30, "h": 20});
    let t = table(&[field(), off, result_label()]);
    let mut keys = t.keys();
    keys.sort();
    assert_eq!(keys, [1, 4]);
    assert_eq!(t.get(1).unwrap()["placeholder"], "Search");
    assert!(t.get(1).unwrap().get("x").is_some());
    let noisy = with(field(), "title", json!(format!("a\nb\u{0}c{}", "z".repeat(500))));
    let title = table(&[noisy]).get(1).unwrap()["title"].as_str().unwrap().to_string();
    assert!(!title.contains('\n') && title.chars().count() == 200);
    let mut bad = vec![];
    let mut p = payload(&[field()], "t1", 17);
    p["table"] = json!("");
    bad.push(p);
    let mut p = payload(&[field()], "t1", 17);
    p["frame"] = json!([0, 10]);
    bad.push(p);
    bad.push(payload(&[with(field(), "n", json!("1"))], "t1", 17));
    bad.push(payload(&[field(), field()], "t1", 17));
    bad.push(payload(&(1..400).map(|i| with(field(), "n", json!(i))).collect::<Vec<_>>(), "t1", 17));
    for b in bad {
        assert!(parse_table(&b).is_err(), "{b}");
    }
    let many = parse_table(&payload(&(1..200).map(|i| with(field(), "n", json!(i))).collect::<Vec<_>>(), "t1", 17)).unwrap();
    assert!(many.len() == 150 && many.truncated);
}

#[test]
fn prompt_lists_elements_in_the_models_space() {
    let t = table(&[field(), search(), result_label(), with(send(), "enabled", json!(false))]);
    let lines = t.lines("pixels", MAX_ELEMENTS);
    assert_eq!(lines[0], "#1 textfield \"Search\" @44,18");
    assert_eq!(lines[2], "#4 statictext \"result-label\" = \"No search yet\" @44,41");
    assert!(lines[3].ends_with("(disabled) @19,68"));
    assert_eq!(t.lines(NORM1000, MAX_ELEMENTS)[1], "#2 button \"Search\" @820,188");
    assert!(t.state_text(40).contains("statictext \"result-label\" = \"No search yet\""));
}

#[test]
fn store_waits_for_a_table_of_the_frame() {
    let rt = tokio::runtime::Builder::new_multi_thread().enable_all().build().unwrap();
    rt.block_on(async {
        let s = Arc::new(ElementStore::new());
        assert!(s.wait_for(5, W, H, 0.05).await.is_none()); // nothing received: no wait
        s.put(parse_table(&payload(&[field()], "t1", 4)).unwrap());
        let late = {
            let s = s.clone();
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_millis(50)).await;
                s.put(parse_table(&payload(&[search()], "t2", 5)).unwrap());
            })
        };
        let got = s.wait_for(5, W, H, 1.0).await.unwrap();
        assert_eq!(got.table, "t2");
        assert!(s.wait_for(9, 999, H, 0.01).await.is_none()); // another frame size
        late.abort();
        // `unchanged`: the same table holds for a newer frame, no re-send.
        s.receive(&json!({"table": "t2", "frame_seq": 8, "frame": [W, H], "unchanged": true})).unwrap();
        let latest = s.latest().unwrap();
        assert!(latest.frame_seq() == 8 && latest.table == "t2" && latest.contains(2));
        s.receive(&json!({"table": "old", "frame_seq": 12, "frame": [W, H], "unchanged": true})).unwrap();
        assert_eq!(s.latest().unwrap().frame_seq(), 8);
        assert_eq!(s.wait_for(8, W, H, 1.0).await.unwrap().table, "t2");
    });
}

#[test]
fn wait_for_times_out_on_the_paused_clock() {
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().start_paused(true).build().unwrap();
    rt.block_on(async {
        let s = ElementStore::new();
        s.put(parse_table(&payload(&[field()], "t1", 4)).unwrap());
        let start = tokio::time::Instant::now();
        let got = s.wait_for(5, W, H, 0.3).await.unwrap();
        assert_eq!(got.frame_seq(), 4, "the newest table for this size, older than asked");
        assert_eq!(start.elapsed(), Duration::from_millis(300));
        assert!(s.wait_for(5, W, H, -1.0).await.is_some());
        assert!(s.wait_for(5, W, H, f64::NAN).await.is_some());
    });
}

#[test]
fn describe_command_names_the_element() {
    let t = table(&[field(), search(), send()]);
    let p = cmd(parse_line("press #3", None, None, 0, Some(t.as_elements())));
    assert_eq!(describe_command(&p), "press #3 (button \"Send\")");
}

#[test]
fn session_table_json_roundtrip() {
    // What the Swift client sends (AXElementInfo with n and enabled) parses.
    let raw: Value = serde_json::from_str(
        &payload(&[with(with(field(), "enabled", json!(true)), "value", json!("Je")), search()], "t1", 17).to_string(),
    )
    .unwrap();
    let t = parse_table(&raw).unwrap();
    assert_eq!(t.get(1).unwrap()["value"], "Je");
    assert!(t.get(1).unwrap().get("enabled").is_none());
}

// ----------------------------------------- tests/test_element_text.py

#[test]
fn clean_text_normalizes_before_capping() {
    let cases: Vec<(Value, Option<String>)> = vec![
        (Value::Null, None),
        (json!(42), None),
        (json!(""), None),
        (json!("    "), None),
        (json!("  Café   検索  ✅  "), Some("Café 検索 ✅".into())),
        (json!("Se\u{200b}\u{200d}nd\u{ad}"), Some("Send".into())),
        (json!("\u{2066}A\u{2069}\tB\r\nC\u{0}D\u{a0}E\u{2028}F"), Some("A B C D E F".into())),
        (json!(format!("{}{}   next", "  ".repeat(200), "x".repeat(199))), Some(format!("{} ", "x".repeat(199)))),
        (json!(format!("{}{}", "\u{200b}".repeat(200), "y".repeat(201))), Some("y".repeat(200))),
    ];
    for (v, want) in cases {
        assert_eq!(clean_text(Some(&v)), want, "{v}");
    }
}

#[test]
fn changed_tables_read_like_the_screen() {
    let control = json!({"n": 7, "role": "AXButton", "title": "  Résumé   画面 ", "x": 10, "y": 12, "w": 20, "h": 8});
    let mixed = with(with(control.clone(), "n", json!(9)), "title", json!("Se\u{200b}nd\nnow"));
    let t = parse_table(&json!({"table": "t1", "frame_seq": 2, "frame": [80, 60], "elements": [control, mixed]})).unwrap();
    assert_eq!(t.lines("pixels", MAX_ELEMENTS), ["#7 button \"Résumé 画面\" @20,16", "#9 button \"Send now\" @20,16"]);
}
