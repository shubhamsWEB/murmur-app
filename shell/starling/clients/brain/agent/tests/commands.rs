//! The port of starling/commands.py (Starling @ e369e3e, MIT) held to the Python.
//!
//! - tests/fixtures/commands.json (docs/starling-port/recorders/commands.py): the constants, quote and unquote, the
//!   element helpers, describe_command, the grid, format_command, grid_to_frame, parse_all, coordinate_space and
//!   model_space, as the Python gives them;
//! - Starling's line fixture (brain/lines/tests/fixtures/lines_cases.json), run through this crate's parse_line and
//!   LineParser, which read key names as the brain's host does (pinned per case as the Python's brain_host does);
//! - repo/tests/test_commands.py and the parsing half of test_coordinates.py, ported.

use std::collections::BTreeMap;
use std::path::PathBuf;

use starling_brain::commands::*;
use starling_brain::elements::ElementTable;
use starling_brain::platforms::as_brain_host;
use serde_json::{Value, json};

fn read(path: PathBuf) -> Value {
    serde_json::from_str(&std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{path:?}: {e}"))).unwrap()
}

fn fixture() -> Value {
    read(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/commands.json"))
}

fn lines_fixture() -> Value {
    read(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../lines/tests/fixtures/lines_cases.json"))
}

fn out(p: Option<Parsed>) -> Value {
    p.map_or(Value::Null, |p| p.to_json())
}

fn opt(v: &Value) -> Option<i64> {
    v.as_i64()
}

fn sorted(v: &[&str]) -> Value {
    let mut v: Vec<&str> = v.to_vec();
    v.sort();
    v.dedup();
    json!(v)
}

/// The fixture's tables: an ElementTable when it has an id, else a plain map (Python's dict, no `.table`).
fn tables(f: &Value) -> Vec<Elements> {
    f["tables"]
        .as_array()
        .unwrap()
        .iter()
        .map(|t| {
            let items: Vec<(i64, Value)> =
                t["items"].as_object().unwrap().iter().map(|(k, v)| (k.parse().unwrap(), v.clone())).collect();
            match t["table"].as_str() {
                Some(id) => ElementTable::new(id, 0, 0, 0, items, false).as_elements().clone(),
                None => Elements {
                    table: Value::Null,
                    items: items.into_iter().collect(),
                },
            }
        })
        .collect()
}

fn cmd(line: &str) -> Command {
    match parse_line(line, None, None, 0, None) {
        Some(Parsed::Command(c)) => c,
        other => panic!("{line:?}: {other:?}"),
    }
}

fn cmd_sized(line: &str, w: i64, h: i64) -> Command {
    match parse_line(line, Some(w), Some(h), 0, None) {
        Some(Parsed::Command(c)) => c,
        other => panic!("{line:?}: {other:?}"),
    }
}

fn rejected(p: Option<Parsed>) -> Rejected {
    match p {
        Some(Parsed::Rejected(r)) => r,
        other => panic!("not rejected: {other:?}"),
    }
}

fn args(c: &Command) -> Value {
    Value::Object(c.args.clone())
}

// ---------------------------------------------------------------- fixture

#[test]
fn constants_match_python() {
    let f = fixture();
    let k = &f["constants"];
    for (name, set) in [
        ("INK_VERBS", INK_VERBS),
        ("VERBS", VERBS),
        ("ELEMENT_VERBS", ELEMENT_VERBS),
        ("MUTATING", MUTATING),
        ("POINTER", POINTER),
        ("RECT_VERBS", RECT_VERBS),
        ("SHOW_VERBS", SHOW_VERBS),
        ("ELEMENT_REF_VERBS", ELEMENT_REF_VERBS),
        ("COORD_VERBS", COORD_VERBS),
        ("GUIDE_VERBS", GUIDE_VERBS),
        ("STRING_VERBS", STRING_VERBS),
    ] {
        assert_eq!(sorted(set), k[name], "{name}");
        assert_eq!(set.len(), k[name].as_array().unwrap().len(), "{name} has no duplicates");
    }
    let aliases: BTreeMap<&str, &str> = VERB_ALIASES.iter().copied().collect();
    assert_eq!(json!(aliases), k["VERB_ALIASES"]);
    assert_eq!(json!(MAX_STROKES_PER_TURN), k["MAX_STROKES_PER_TURN"]);
    assert_eq!(json!(MAX_STROKE_POINTS), k["MAX_STROKE_POINTS"]);
    assert_eq!(json!(MAX_WAIT_MS), k["MAX_WAIT_MS"]);
    assert_eq!(json!(MIN_COPY_PX), k["MIN_COPY_PX"]);
    assert_eq!(json!(MAX_TYPE_CHARS), k["MAX_TYPE_CHARS"]);
    assert_eq!(json!(MAX_POINT_CHARS), k["MAX_POINT_CHARS"]);
    assert_eq!(json!(MAX_OPEN_CHARS), k["MAX_OPEN_CHARS"]);
    assert_eq!(json!(MAX_LABEL_CHARS), k["MAX_LABEL_CHARS"]);
    assert_eq!(json!(MAX_ELEMENT_ID), k["MAX_ELEMENT_ID"]);
    assert_eq!(json!(PIXELS), k["PIXELS"]);
    assert_eq!(json!(NORM1000), k["NORM1000"]);
    assert_eq!(json!(GRID), k["GRID"]);
    assert_eq!(json!(NAME_KEYS), k["NAME_KEYS"]);
    assert_eq!(json!(COORDINATE_SPACES), k["COORDINATE_SPACES"]);
    assert_eq!(sorted(starling_brain::draw::ALL_DRAW_VERBS), f["draw_verbs"]);
}

#[test]
fn quote_and_unquote_match_python() {
    let f = fixture();
    for c in f["quote"].as_array().unwrap() {
        assert_eq!(quote(c[0].as_str().unwrap()), c[1].as_str().unwrap(), "{c}");
    }
    for c in f["unquote"].as_array().unwrap() {
        assert_eq!(unquote(c[0].as_str().unwrap()), c[1].as_str().unwrap(), "{c}");
    }
}

#[test]
fn element_helpers_match_python() {
    let f = fixture();
    let cases = f["elements"].as_array().unwrap();
    for c in cases {
        let el = &c["el"];
        assert_eq!(element_name(el), c["name"].as_str().unwrap(), "name {el}");
        assert_eq!(element_role(el), c["role"].as_str().unwrap(), "role {el}");
        assert_eq!(element_describe(el), c["describe"].as_str().unwrap(), "describe {el}");
        assert_eq!(json!(element_names(el)), c["names"], "names {el}");
        assert_eq!(element_dialog(el), c["dialog"].as_str().unwrap(), "dialog {el}");
    }
    assert!(cases.len() > 30);
}

#[test]
fn element_commands_describe_themselves_as_in_python() {
    let f = fixture();
    let t = tables(&f);
    let _host = as_brain_host("macos");
    for c in f["commands"].as_array().unwrap() {
        let e = &t[c["t"].as_u64().unwrap() as usize];
        let p = parse_line(c["line"].as_str().unwrap(), Some(100), Some(90), 0, Some(e));
        assert_eq!(out(p.clone()), c["o"], "{}", c["line"]);
        if let Some(Parsed::Command(cmd)) = p {
            assert_eq!(command_element(&cmd).cloned().unwrap_or(Value::Null), c["element"], "{}", c["line"]);
            assert_eq!(element_text(&cmd), c["element_text"].as_str().unwrap());
            assert_eq!(describe_command(&cmd), c["describe"].as_str().unwrap());
            assert_eq!(cmd.summary(), c["summary"].as_str().unwrap());
            assert_eq!(cmd.as_written(), c["as_written"].as_str().unwrap());
        }
    }
}

#[test]
fn grid_conversion_matches_python() {
    let f = fixture();
    for c in f["grid"]["to_px"].as_array().unwrap() {
        assert_eq!(grid_to_px(c[0].as_i64().unwrap(), c[1].as_i64().unwrap()), c[2].as_i64().unwrap(), "{c}");
    }
    for c in f["grid"]["len_to_px"].as_array().unwrap() {
        assert_eq!(grid_len_to_px(c[0].as_i64().unwrap(), c[1].as_i64().unwrap()), c[2].as_i64().unwrap(), "{c}");
    }
    let _host = as_brain_host("macos");
    for c in f["format_command"].as_array().unwrap() {
        let p = parse_line(c["line"].as_str().unwrap(), Some(1001), Some(1001), 0, None);
        assert_eq!(out(p.clone()), c["o"]);
        let Some(Parsed::Command(cmd)) = p else { panic!() };
        assert_eq!(format_command(&cmd), c["formatted"].as_str().unwrap(), "{}", c["line"]);
    }
    let rows = f["grid_to_frame"].as_array().unwrap();
    for c in rows {
        let Some(Parsed::Command(cmd)) = parse_line(c["line"].as_str().unwrap(), Some(GRID + 1), Some(GRID + 1), 0, None)
        else {
            panic!("{}", c["line"])
        };
        let got = grid_to_frame(cmd, c["w"].as_i64().unwrap(), c["h"].as_i64().unwrap());
        assert_eq!(got.to_json(), c["o"], "{} at {}x{}", c["line"], c["w"], c["h"]);
    }
    assert!(rows.len() > 500);
}

#[test]
fn parse_all_and_its_refusals_match_python() {
    let f = fixture();
    let t = tables(&f);
    let _host = as_brain_host("macos");
    for c in f["parse_all"].as_array().unwrap() {
        let e = c["t"].as_u64().map(|i| t[i as usize].clone());
        let got = match parse_all(c["text"].as_str().unwrap(), opt(&c["w"]), opt(&c["h"]), c["space"].as_str().unwrap(), e) {
            Ok(v) => json!(v.iter().map(Parsed::to_json).collect::<Vec<_>>()),
            Err(msg) => json!({"error": "ValueError", "message": msg}),
        };
        assert_eq!(got, c["o"], "{c}");
    }
}

#[test]
fn coordinate_space_and_model_space_match_python() {
    let f = fixture();
    for c in f["coordinate_space"].as_array().unwrap() {
        let attr = match &c["attr"] {
            Value::String(s) if s != "<missing>" => Some(s.as_str()),
            _ => None,
        };
        let got = match coordinate_space(attr, c["override"].as_str()) {
            Ok(s) => json!({"ok": s}),
            Err(m) => json!({"error": "ValueError", "message": m}),
        };
        assert_eq!(got, c["o"], "{c}");
    }
    for c in f["model_space"].as_array().unwrap() {
        assert_eq!(model_space(c[0].as_str().unwrap()), c[1].as_str().unwrap(), "{c}");
    }
}

fn lines_elements(f: &Value, i: &Value) -> Option<Elements> {
    i.as_u64().map(|i| {
        let e = &f["tables"][i as usize];
        let items: Vec<(i64, Value)> =
            e["items"].as_object().unwrap().iter().map(|(k, v)| (k.parse().unwrap(), v.clone())).collect();
        Elements {
            table: e["table"].clone(),
            items: items.into_iter().collect(),
        }
    })
}

/// lines_cases.json replaces an element command's element and table with markers.
fn project(p: Option<Parsed>) -> Value {
    let mut v = out(p);
    if let Some(a) = v.get_mut("args").and_then(Value::as_object_mut)
        && a.contains_key("element")
    {
        a.insert("element".into(), json!("<el>"));
        a.insert("table".into(), json!("<table>"));
    }
    v
}

#[test]
fn every_line_of_starlings_fixture_parses_alike_on_the_brains_host() {
    let f = lines_fixture();
    let lines = f["lines"].as_array().unwrap();
    let mut diffs = vec![];
    for c in lines {
        let _host = as_brain_host(if c["k"].as_bool().unwrap() { "windows" } else { "macos" });
        let e = lines_elements(&f, &c["e"]);
        let got = project(parse_line(c["l"].as_str().unwrap(), opt(&c["w"]), opt(&c["h"]), c["i"].as_i64().unwrap(), e.as_ref()));
        if got != c["o"] {
            diffs.push(format!("{}: {got} != {}", c["l"], c["o"]));
        }
    }
    assert!(diffs.is_empty(), "{} differences: {:?}", diffs.len(), &diffs[..diffs.len().min(10)]);
    assert!(lines.len() > 5_000);
    let sessions = f["sessions"].as_array().unwrap();
    for s in sessions {
        let _host = as_brain_host(if s["k"].as_bool().unwrap() { "windows" } else { "macos" });
        let e = lines_elements(&f, &s["e"]);
        let mut p = LineParser::new(opt(&s["w"]), opt(&s["h"]), s["space"].as_str().unwrap(), e).unwrap();
        for (op, want) in s["ops"].as_array().unwrap().iter().zip(s["results"].as_array().unwrap()) {
            let got = if op[0] == "feed" { p.feed(op[1].as_str().unwrap()) } else { p.flush() };
            let got: Vec<Value> = got.into_iter().map(|x| project(Some(x))).collect();
            assert_eq!(json!(got), *want, "{op}");
        }
        assert_eq!(json!(p.prose), s["prose"]);
        assert_eq!(json!(p.count), s["count"]);
    }
}

// ------------------------------------------------- tests/test_commands.py

#[test]
fn numeric_bounds() {
    for prefix in ["wait ", "click 0 0 x", "task activate ", "scroll 0 0 0 "] {
        let line = format!("{prefix}{}", "9".repeat(5000));
        assert!(matches!(parse_line(&line, None, None, 0, None), Some(Parsed::Rejected(_))), "{prefix}");
    }
    assert_eq!(args(&cmd("move 2.5 3.5")), json!({"x": 2, "y": 4}));
}

#[test]
fn cut_off_quoted_text_is_rejected() {
    for line in ["type \"rm -rf ~/Doc", "say \"half", "type 'x", "type \"", "done \"all good", "task add \"x"] {
        let r = rejected(parse_line(line, None, None, 0, None));
        assert!(r.reason.contains("unterminated"), "{line}");
    }
    assert_eq!(args(&cmd(r#"type "say \"hi\"""#)), json!({"text": "say \"hi\""}));
    assert_eq!(args(&cmd("say 'it's fine'")), json!({"text": "it's fine"}));
    assert_eq!(args(&cmd("say don't stop")), json!({"text": "don't stop"}));
}

#[test]
fn basic_verbs() {
    let _host = as_brain_host("macos");
    assert_eq!(args(&cmd("move 10 20")), json!({"x": 10, "y": 20}));
    assert_eq!(args(&cmd("click 5 6")), json!({"x": 5, "y": 6, "button": "left", "count": 1}));
    assert_eq!(args(&cmd("click 5 6 right x2")), json!({"x": 5, "y": 6, "button": "right", "count": 2}));
    assert_eq!(cmd("double 1 2").verb, "double");
    assert_eq!(args(&cmd("drag 1 2 3 4")), json!({"x1": 1, "y1": 2, "x2": 3, "y2": 4}));
    assert_eq!(args(&cmd("scroll 100 200 0 300")), json!({"x": 100, "y": 200, "dx": 0, "dy": 300}));
    assert_eq!(args(&cmd("type \"hello world\"")), json!({"text": "hello world"}));
    assert_eq!(args(&cmd("press cmd+shift+t")), json!({"keys": ["cmd", "shift", "t"]}));
    assert_eq!(args(&cmd("press Enter")), json!({"keys": ["return"]}));
    assert_eq!(args(&cmd("hold shift")), json!({"key": "shift", "modifier": true}));
    assert_eq!(cmd("release shift").args["key"], "shift");
    assert_eq!(args(&cmd("wait 250")), json!({"ms": 250}));
    assert_eq!(args(&cmd("inspect 1 2 30 40")), json!({"x": 1, "y": 2, "w": 30, "h": 40}));
    assert_eq!(args(&cmd("say \"on it\"")), json!({"text": "on it"}));
    assert_eq!(args(&cmd("done \"searched\"")), json!({"text": "searched"}));
    assert_eq!(args(&cmd("note \"remember\"")), json!({"text": "remember"}));
    assert_eq!(args(&cmd("task add \"buy milk\"")), json!({"op": "add", "text": "buy milk"}));
    assert_eq!(args(&cmd("task activate 3")), json!({"op": "activate", "id": 3}));
    assert_eq!(args(&cmd("task done 3")), json!({"op": "done", "id": 3}));
}

#[test]
fn lenient_forms() {
    assert_eq!(cmd("- click 10, 20").args["x"], 10);
    assert_eq!(cmd("1. click(10, 20)").args["y"], 20);
    assert_eq!(cmd("`press cmd+l`").args["keys"], json!(["cmd", "l"]));
    assert_eq!(args(&cmd("click 10.6 20.2")), json!({"x": 11, "y": 20, "button": "left", "count": 1}));
    assert_eq!(cmd("type “smart quotes”").args["text"], "smart quotes");
    assert_eq!(cmd(r#"type "line\nbreak \"q\"""#).args["text"], "line\nbreak \"q\"");
    assert_eq!(cmd("press cmd + l").args["keys"], json!(["cmd", "l"]));
    assert_eq!(cmd("hotkey cmd+t").verb, "press");
    assert_eq!(cmd("doubleclick 3 4").verb, "double");
}

#[test]
fn prose_is_ignored() {
    for line in [
        "I will open the browser now.",
        "Move the mouse to the search box",
        "Type the query into the box",
        "",
        "# comment",
    ] {
        assert_eq!(parse_line(line, None, None, 0, None), None, "{line}");
    }
}

#[test]
fn rejections() {
    for (line, w, h) in [
        ("click 10", None, None),
        ("press cmd+notakey", None, None),
        ("wait 999999", None, None),
        ("click 2000 10", Some(1280), Some(800)),
        ("click 1 2 sideways", None, None),
        ("task activate abc", None, None),
        ("type \"\"", None, None),
    ] {
        rejected(parse_line(line, w, h, 0, None));
    }
}

#[test]
fn incremental_parser_emits_only_complete_lines() {
    let mut p = LineParser::new(Some(1280), Some(800), PIXELS, None).unwrap();
    assert!(p.feed("click 1").is_empty());
    assert!(!p.feed("0 20\npre").is_empty() && p.buffer == "pre");
    let out = p.feed("ss return\ntype \"a");
    let verbs: Vec<String> = out
        .iter()
        .map(|c| match c {
            Parsed::Command(c) => c.verb.clone(),
            Parsed::Rejected(r) => panic!("{r:?}"),
        })
        .collect();
    assert_eq!(verbs, ["press"]);
    let out = p.feed("b\"\n");
    let Parsed::Command(c) = &out[0] else { panic!() };
    assert_eq!(c.args["text"], "ab");
    assert!(p.flush().is_empty());
}

#[test]
fn code_fences_and_flush() {
    let out = parse_all("```\nclick 1 2\npress return\n```\ndone \"ok\"", None, None, PIXELS, None).unwrap();
    let got: Vec<(String, i64)> = out
        .iter()
        .map(|c| match c {
            Parsed::Command(c) => (c.verb.clone(), c.index),
            Parsed::Rejected(r) => panic!("{r:?}"),
        })
        .collect();
    assert_eq!(got, [("click".to_string(), 0), ("press".to_string(), 1), ("done".to_string(), 2)]);
}

// ---------------------------------------------- tests/test_coordinates.py

fn one(text: &str, w: i64, h: i64, space: &str) -> Command {
    let out = parse_all(text, Some(w), Some(h), space, None).unwrap();
    assert_eq!(out.len(), 1);
    match out.into_iter().next().unwrap() {
        Parsed::Command(c) => c,
        Parsed::Rejected(r) => panic!("{r:?}"),
    }
}

#[test]
fn grid_points_land_on_the_fixture() {
    let field = one("click 414 384 left\n", 872, 576, NORM1000);
    assert_eq!((field.args["x"].clone(), field.args["y"].clone()), (json!(361), json!(221)));
    assert_eq!(field.raw, "click 361 221 left");
    assert_eq!(field.source.as_deref(), Some("click 414 384 left"));
    let button = one("click 858 384 left\n", 872, 576, NORM1000);
    assert_eq!((button.args["x"].clone(), button.args["y"].clone()), (json!(748), json!(221)));
    let full = one("click 809 786 left\n", 1280, 831, NORM1000);
    assert_eq!(full.raw, "click 1035 653 left");
    let p = one("click 414 384 left\n", 872, 576, PIXELS);
    assert_eq!(p.source, None);
    assert_eq!(p.as_written(), p.raw);
}

#[test]
fn grid_bounds_edges_and_conversions() {
    let edge = one("click 1000 1000\n", 872, 576, NORM1000);
    assert_eq!((edge.int("x"), edge.int("y")), (871, 575));
    let origin = one("move 0 0\n", 872, 576, NORM1000);
    assert_eq!((origin.int("x"), origin.int("y")), (0, 0));
    let bad = parse_all("click 1200 5\n", Some(1280), Some(831), NORM1000, None).unwrap();
    assert!(matches!(bad[0], Parsed::Rejected(_)));
    let d = one("drag 0 500 1000 500\n", 872, 576, NORM1000);
    assert_eq!(args(&d), json!({"x1": 0, "y1": 288, "x2": 871, "y2": 288}));
    assert_eq!(d.raw, "drag 0 288 871 288");
    let i = one("inspect 500 500 100 50\n", 872, 576, NORM1000);
    assert_eq!(args(&i), json!({"x": 436, "y": 288, "w": 87, "h": 29}));
    let s = one("scroll 500 500 0 300\n", 872, 576, NORM1000);
    assert_eq!((s.int("x"), s.int("y"), s.int("dx"), s.int("dy")), (436, 288, 0, 300));
    assert_eq!(one("click 500 500 right x2\n", 872, 576, NORM1000).raw, "click 436 288 right x2");
    let t = one("type \"Jev\"\n", 872, 576, NORM1000);
    assert_eq!((t.raw.as_str(), t.source.as_deref()), ("type \"Jev\"", None));
}

#[test]
fn unknown_or_unsized_spaces_are_refused() {
    assert!(LineParser::new(Some(10), Some(10), "percent", None).is_err());
    for (w, h) in [(None, Some(576)), (Some(872), None), (None, None), (Some(0), Some(576)), (Some(872), Some(0))] {
        let e = LineParser::new(w, h, NORM1000, None).unwrap_err();
        assert!(e.contains("width and height"), "{e}");
        let e = parse_all("click 414 384\n", w, h, NORM1000, None).unwrap_err();
        assert!(e.contains("width and height"), "{e}");
    }
    let p = parse_all("click 414 384\n", None, None, PIXELS, None).unwrap();
    let Parsed::Command(c) = &p[0] else { panic!() };
    assert_eq!(c.args["x"], 414);
}

#[test]
fn provider_conventions() {
    assert_eq!(coordinate_space(Some(NORM1000), None).unwrap(), NORM1000);
    assert_eq!(coordinate_space(None, None).unwrap(), PIXELS);
    assert_eq!(coordinate_space(Some(NORM1000), Some("pixels")).unwrap(), PIXELS);
    assert_eq!(coordinate_space(Some(NORM1000), Some("auto")).unwrap(), NORM1000);
    assert!(coordinate_space(Some(NORM1000), Some("percent")).is_err());
    for (model, space) in [
        ("qwen3-vl:4b-instruct", NORM1000),
        ("Qwen/Qwen3-VL-8B-Instruct-GGUF", NORM1000),
        ("qwen/qwen3-vl-32b-instruct", NORM1000),
        ("qwen2.5vl:7b", PIXELS),
        ("qwen3:4b", PIXELS),
        ("Qwen3-VL/custom-pixel-model", PIXELS),
        ("google/gemini-3.1-flash-lite", NORM1000),
    ] {
        assert_eq!(model_space(model), space, "{model}");
    }
}

#[test]
fn menus_by_keyboard_parse() {
    let _host = as_brain_host("macos");
    for line in ["press cmd+shift+/", "press cmd+,", "press down", "press return"] {
        cmd(line);
    }
    let _ = cmd_sized("click 1 1", 2, 2);
}

#[test]
fn windows_brain_reads_delete_as_forward_delete() {
    {
        let _host = as_brain_host("windows");
        assert_eq!(cmd("press delete").args["keys"], json!(["forwarddelete"]));
        let mut p = LineParser::new(None, None, PIXELS, None).unwrap();
        let out = p.feed("hold delete\n");
        let Parsed::Command(c) = &out[0] else { panic!() };
        assert_eq!(c.args["key"], "forwarddelete");
    }
    let _host = as_brain_host("macos");
    assert_eq!(cmd("press delete").args["keys"], json!(["delete"]));
}
