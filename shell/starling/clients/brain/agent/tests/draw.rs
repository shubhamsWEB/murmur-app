//! The port of starling/draw.py (Starling @ e369e3e, MIT) held to the Python.
//!
//! - tests/fixtures/draw.json (docs/starling-port/recorders/draw.py): the constants, tokens, unquote, asks_for_secret,
//!   strip_links, tens of thousands of draw lines through parse_line with format_line / base_verb / is_legacy /
//!   text_of, to_frame on the grid at many frame sizes, DrawBudget scripts and feedback_line, as the Python gives them;
//! - repo/tests/test_draw.py (the grammar, limits, legacy, feedback, links, secrets and colours tests; the server and
//!   prompt ones belong to their modules) and the draw half of test_coordinates.py, ported.

use std::collections::BTreeMap;
use std::path::PathBuf;

use starling_brain::commands::{
    Command, ELEMENT_REF_VERBS, Elements, GRID, GUIDE_VERBS, LineParser, MUTATING, NORM1000, Parsed, Rejected,
    parse_all, parse_line,
};
use starling_brain::draw::*;
use starling_brain::elements::ElementTable;
use starling_brain::platforms::as_brain_host;
use serde_json::{Value, json};

fn fixture() -> Value {
    let p = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/draw.json");
    serde_json::from_str(&std::fs::read_to_string(p).unwrap()).unwrap()
}

const W: i64 = 128;
const H: i64 = 96;

fn fixture_table(f: &Value) -> Elements {
    let t = &f["table"];
    let items: Vec<(i64, Value)> =
        t["items"].as_object().unwrap().iter().map(|(k, v)| (k.parse().unwrap(), v.clone())).collect();
    ElementTable::new(t["table"].as_str().unwrap(), 0, W, H, items, false).as_elements().clone()
}

fn sorted(v: &[&str]) -> Value {
    let mut v: Vec<&str> = v.to_vec();
    v.sort();
    json!(v)
}

fn out(p: &Option<Parsed>) -> Value {
    p.as_ref().map_or(Value::Null, Parsed::to_json)
}

// ---------------------------------------------------------------- fixture

#[test]
fn constants_match_python() {
    let f = fixture();
    let k = &f["constants"];
    assert_eq!(json!(SHAPES), k["SHAPES"]);
    assert_eq!(sorted(DRAW_VERBS), k["DRAW_VERBS"]);
    let aliases: BTreeMap<&str, &str> = DRAW_ALIASES.iter().copied().collect();
    assert_eq!(json!(aliases), k["DRAW_ALIASES"]);
    assert_eq!(sorted(ELEMENT_SHAPES), k["ELEMENT_SHAPES"]);
    assert_eq!(sorted(ELEMENT_DRAW_VERBS), k["ELEMENT_DRAW_VERBS"]);
    assert_eq!(sorted(ALL_DRAW_VERBS), k["ALL_DRAW_VERBS"]);
    let legacy: BTreeMap<&str, Value> = LEGACY_KEYS.iter().map(|(v, keys)| (*v, sorted(keys))).collect();
    assert_eq!(json!(legacy), k["LEGACY_KEYS"]);
    assert_eq!(json!(COLORS), k["COLORS"]);
    assert_eq!(json!(REFUSED_ICONS), k["REFUSED_ICONS"]);
    let speeds: BTreeMap<&str, i64> = SPEED_PRESETS.iter().copied().collect();
    assert_eq!(json!(speeds), k["SPEED_PRESETS"]);
    assert_eq!(json!(EVENT_KINDS), k["EVENT_KINDS"]);
    for (name, set) in [("LABELED", LABELED), ("NEEDS_TEXT", NEEDS_TEXT), ("WIDTHS", WIDTHS), ("ICONS", ICONS), ("PACED", PACED)] {
        assert_eq!(sorted(set), k[name], "{name}");
    }
    for (name, v) in [
        ("MAX_LABEL", json!(MAX_LABEL)),
        ("MAX_TEXT", json!(MAX_TEXT)),
        ("MAX_CARD", json!(MAX_CARD)),
        ("MAX_ANSWER", json!(MAX_ANSWER)),
        ("MAX_STROKE_POINTS", json!(MAX_STROKE_POINTS)),
        ("MAX_INK_MOVES", json!(MAX_INK_MOVES)),
        ("MAX_STEP", json!(MAX_STEP)),
        ("MAX_WIDTH", json!(MAX_WIDTH)),
        ("MIN_SPEED", json!(MIN_SPEED)),
        ("MAX_SPEED", json!(MAX_SPEED)),
        ("MIN_ALPHA", json!(MIN_ALPHA)),
    ] {
        assert_eq!(v, k[name], "{name}");
    }
}

#[test]
fn tokens_unquote_secrets_and_links_match_python() {
    let f = fixture();
    for c in f["tokens"].as_array().unwrap() {
        let got = match tokens(c[0].as_str().unwrap()) {
            Ok(t) => json!(t),
            Err(reason) => json!({"bad": Bad { reason: reason.into() }.reason}),
        };
        assert_eq!(got, c[1], "{}", c[0]);
    }
    for c in f["unquote"].as_array().unwrap() {
        assert_eq!(unquote(c[0].as_str().unwrap()), c[1].as_str().unwrap());
    }
    for c in f["asks_for_secret"].as_array().unwrap() {
        assert_eq!(asks_for_secret(c[0].as_str().unwrap()), c[1].as_bool().unwrap(), "{}", c[0]);
    }
    for c in f["strip_links"].as_array().unwrap() {
        assert_eq!(strip_links(c[0].as_str().unwrap()), c[1].as_str().unwrap(), "{}", c[0]);
    }
}

#[test]
fn every_draw_line_parses_as_in_python() {
    let _host = as_brain_host("macos");
    let f = fixture();
    let t = fixture_table(&f);
    let rows = f["lines"].as_array().unwrap();
    let mut diffs = vec![];
    for r in rows {
        let line = r["l"].as_str().unwrap();
        let p = if r["sized"].as_bool().unwrap() {
            parse_line(line, Some(W), Some(H), 0, Some(&t))
        } else {
            parse_line(line, None, None, 0, None)
        };
        if out(&p) != r["o"] {
            diffs.push(format!("{line}: {} != {}", out(&p), r["o"]));
            continue;
        }
        if let Some(Parsed::Command(c)) = &p
            && ALL_DRAW_VERBS.contains(&c.verb.as_str())
        {
            assert_eq!(format_line(c), r["format"].as_str().unwrap(), "{line}");
            assert_eq!(base_verb(&c.verb), r["base"].as_str().unwrap(), "{line}");
            assert_eq!(is_legacy(c), r["legacy"].as_bool().unwrap(), "{line}");
            assert_eq!(text_of(c), r["text_of"].as_str().unwrap(), "{line}");
        }
    }
    assert!(diffs.is_empty(), "{} differences: {:?}", diffs.len(), &diffs[..diffs.len().min(10)]);
    assert!(rows.len() > 30_000);
}

#[test]
fn grid_drawings_come_to_frame_pixels_as_in_python() {
    let f = fixture();
    let t = fixture_table(&f);
    for r in f["grid"].as_array().unwrap() {
        let line = r["line"].as_str().unwrap();
        let p = parse_line(line, Some(GRID + 1), Some(GRID + 1), 0, Some(&t));
        if let Some(parsed) = r.get("parsed") {
            assert_eq!(out(&p), *parsed, "{line}");
            continue;
        }
        let Some(Parsed::Command(c)) = p else { panic!("{line}") };
        let got = to_frame(c, r["w"].as_i64().unwrap(), r["h"].as_i64().unwrap());
        assert_eq!(got.to_json(), r["o"], "{line} at {}x{}", r["w"], r["h"]);
    }
}

#[test]
fn draw_budgets_follow_python_scripts() {
    let f = fixture();
    let t = fixture_table(&f);
    let p = |line: &str| match parse_line(line, Some(W), Some(H), 0, Some(&t)) {
        Some(Parsed::Command(c)) => c,
        other => panic!("{line}: {other:?}"),
    };
    for script in f["budget"].as_array().unwrap() {
        let d = &script["defaults"];
        let mut b = DrawBudget {
            per_turn: d["per_turn"].as_u64().unwrap() as usize,
            per_window: d["per_window"].as_u64().unwrap() as usize,
            window_s: d["window_s"].as_f64().unwrap(),
            max_kept: d["max_kept"].as_u64().unwrap() as usize,
            answers_per_turn: d["answers_per_turn"].as_u64().unwrap() as usize,
            ..DrawBudget::default()
        };
        for step in script["steps"].as_array().unwrap() {
            let op = step["op"].as_array().unwrap();
            let got = match op[0].as_str().unwrap() {
                "check" => json!(b.check(&p(op[1].as_str().unwrap()), op[2].as_f64().unwrap())),
                "new_turn" => {
                    b.new_turn();
                    Value::Null
                }
                "cleared" => {
                    b.cleared();
                    Value::Null
                }
                "release" => {
                    b.release(&p(op[1].as_str().unwrap()));
                    Value::Null
                }
                "dismissed" => {
                    let ids: Vec<String> = op[1].as_array().unwrap().iter().map(|v| v.as_str().unwrap().into()).collect();
                    b.dismissed(&ids);
                    Value::Null
                }
                other => panic!("{other}"),
            };
            assert_eq!(got, step["o"], "{}", step["op"]);
            let times: Vec<f64> = step["times"].as_array().unwrap().iter().map(|v| v.as_f64().unwrap()).collect();
            assert_eq!(b.times, times, "{}", step["op"]);
            assert_eq!(json!(b.turn_count), step["turn_count"]);
            assert_eq!(json!(b.turn_answers), step["turn_answers"]);
            assert_eq!(json!(b.kept), step["kept"]);
            assert_eq!(json!(b.kept_anonymous), step["kept_anonymous"]);
        }
    }
    assert_eq!(DrawBudget::default(), DrawBudget { per_turn: 12, per_window: 24, window_s: 10.0, max_kept: 8, answers_per_turn: 2, ..DrawBudget::default() });
}

#[test]
fn feedback_lines_match_python() {
    let f = fixture();
    for c in f["feedback"].as_array().unwrap() {
        let ids: Option<Vec<String>> = c[1].as_array().map(|a| a.iter().map(|v| v.as_str().unwrap().into()).collect());
        let by = c[2].as_str().unwrap_or("user");
        assert_eq!(feedback_line(c[0].as_str().unwrap(), ids.as_deref(), by), c[3].as_str().unwrap(), "{c}");
    }
}

// -------------------------------------------------- tests/test_draw.py

fn cmd(line: &str) -> Option<Parsed> {
    parse_line(line, Some(W), Some(H), 0, None)
}

fn command(line: &str) -> Command {
    match cmd(line) {
        Some(Parsed::Command(c)) => c,
        other => panic!("{line}: {other:?}"),
    }
}

fn rejected(p: Option<Parsed>) -> Rejected {
    match p {
        Some(Parsed::Rejected(r)) => r,
        other => panic!("{other:?}"),
    }
}

#[test]
fn every_shape_parses_to_a_canonical_line() {
    let cases = [
        (r#"box 10 10 50 20 "Save" @s color=red keep"#, "box", json!({"x": 10, "y": 10, "w": 50, "h": 20, "label": "Save", "id": "s", "color": "red", "keep": true})),
        ("rect 1 1 5 5", "box", json!({"x": 1, "y": 1, "w": 5, "h": 5})),
        ("ellipse 10 10 30 20", "ellipse", json!({"x": 10, "y": 10, "w": 30, "h": 20})),
        ("line 0 0 50 50 width=6", "line", json!({"x1": 0, "y1": 0, "x2": 50, "y2": 50, "width": 6})),
        (r#"arrow 10 80 40 18 "Go" straight"#, "arrow", json!({"x1": 10, "y1": 80, "x2": 40, "y2": 18, "label": "Go", "straight": true})),
        ("stroke 1 1 20 20 40 5 speed=slow", "stroke", json!({"pts": [[1, 1], [20, 20], [40, 5]], "speed": 300})),
        (r#"step 2 40 40 "Then this""#, "step", json!({"n": 2, "x": 40, "y": 40, "label": "Then this"})),
        (r#"label 30 30 "Here" icon=star.fill"#, "label", json!({"x": 30, "y": 30, "text": "Here", "icon": "star.fill"})),
        (r#"text 10 10 "hi" blue"#, "text", json!({"x": 10, "y": 10, "text": "hi", "color": "blue"})),
        ("pen 10 10 20 0 0 20 speed=fast width=3", "pen", json!({"x": 10, "y": 10, "moves": [[20, 0], [0, 20]], "speed": 1600, "width": 3})),
        ("highlighter 5 5 40 0", "marker", json!({"x": 5, "y": 5, "moves": [[40, 0]]})),
        ("erase @s", "erase", json!({"id": "s"})),
        ("erase 0 0 10 10", "erase", json!({"x": 0, "y": 0, "w": 10, "h": 10})),
        (r###"answer "## Steps\n1. Open\n2. Click""###, "answer", json!({"text": "## Steps\n1. Open\n2. Click"})),
        ("answer the search is at the top", "answer", json!({"text": "the search is at the top"})),
        ("ink box 1 1 5 5", "box", json!({"x": 1, "y": 1, "w": 5, "h": 5})),
    ];
    for (line, verb, args) in cases {
        let p = command(line);
        assert_eq!((p.verb.as_str(), Value::Object(p.args.clone())), (verb, args), "{line}");
        let again = command(&p.raw);
        assert_eq!((&again.verb, &again.args, &again.raw), (&p.verb, &p.args, &p.raw), "{line}");
    }
    assert_eq!(command("pen 10 10 20 0 0 20 speed=fast width=3").raw, "pen 10 10 20 0 0 20 width=3 speed=1600");
    assert_eq!(command(r#"card 30 30 "Line one\nLine two""#).args["text"], "Line one\nLine two");
}

#[test]
fn element_shapes_need_the_turn_table() {
    let t = ElementTable::new(
        "t1",
        17,
        W,
        H,
        vec![
            (1, json!({"role": "AXTextField", "placeholder": "Search", "x": 4, "y": 10, "w": 80, "h": 16})),
            (2, json!({"role": "AXButton", "title": "Search", "x": 90, "y": 10, "w": 30, "h": 16})),
            (3, json!({"role": "AXButton", "title": "Send", "enabled": false, "x": 4, "y": 60, "w": 30, "h": 16})),
        ],
        false,
    );
    let e = Some(t.as_elements());
    let p = |line: &str| parse_line(line, None, None, 0, e);
    let Some(Parsed::Command(b)) = p(r#"box #2 "Search" color=#ff3b30cc"#) else { panic!() };
    assert_eq!((b.verb.as_str(), &b.args["el"], &b.args["table"], b.raw.as_str()), ("el_box", &json!(2), &json!("t1"), r#"box #2 "Search" color=#ff3b30cc"#));
    let Some(Parsed::Command(s)) = p(r#"step 3 #1 "Type""#) else { panic!() };
    assert_eq!(s.args["n"], 3);
    let Some(Parsed::Command(a)) = p(r#"answer #1 "That one""#) else { panic!() };
    assert_eq!(a.verb, "el_answer");
    let Some(Parsed::Command(d)) = p("box #3") else { panic!() };
    assert_eq!(d.verb, "el_box"); // a disabled element may be shown
    for v in ["el_box", "el_step", "el_answer"] {
        assert!(ELEMENT_REF_VERBS.contains(&v));
    }
    for (line, why) in [("box #9", "no element #9"), ("line #1", "not #N")] {
        assert!(rejected(p(line)).reason.contains(why), "{line}");
    }
    assert!(rejected(parse_line("box #1", None, None, 0, None)).reason.contains("no element table"));
}

#[test]
fn lines_are_checked() {
    let long = |n: usize| "x".repeat(n);
    let cases = [
        ("box 100 90 50 20".to_string(), "runs outside screenshot"),
        ("box 1 1 0 5".into(), "positive W H"),
        ("pen 120 10 50 0".into(), "runs outside screenshot at 170,10"),
        ("stroke 1 1".into(), "2-48 points"),
        ("stroke 1 1 200 1".into(), "outside screenshot"),
        ("box 1 1 5 5 frobnicate".into(), "unknown box option"),
        ("box 1 1 5 5 color=chartreuse".into(), "unknown color"),
        ("box 1 1 5 5 @no!".into(), "bad id"),
        ("step 0 5 5".into(), "1-99"),
        ("step 100 5 5".into(), "1-99"),
        ("line 1 1 1 1".into(), "two different points"),
        ("label 5 5".into(), "label needs"),
        (format!("label 5 5 \"{}\"", long(121)), "1-120 printable"),
        (format!("answer \"{}\"", long(4001)), "4000"),
        (format!("card 5 5 \"{}\"", long(601)), "600"),
        ("erase 1 1 5 5 @x".into(), "erase needs"),
        ("line 0 0 5 5 width=30".into(), "width must be"),
        ("pen 1 1 2 2 speed=9".into(), "speed must be"),
        ("box 1 1 5 5 speed=fast".into(), "unknown box option"),
        ("label 5 5 \"open".into(), "unterminated"),
        (format!("pen 1 1 {}", "1 0 ".repeat(65)), "1-64 moves"),
        ("circle 64 48 200".into(), "larger than the screenshot"),
    ];
    for (line, why) in cases {
        let r = rejected(cmd(&line));
        assert!(r.reason.contains(why), "{line}: {}", r.reason);
    }
    for prose in [
        "Step 1: open settings",
        "Label the field",
        "Line 3 of the file",
        "Text me later",
        "Answer the question",
        "Erase the field",
        "Box it up",
        "Pen the note",
        "clear the field first",
    ] {
        assert_eq!(cmd(prose), None, "{prose}");
    }
}

#[test]
fn draw_lines_show_and_never_act() {
    for line in ["box 1 1 5 5", "pen 1 1 2 2", "answer \"x\"", "erase @a", "step 1 5 5 \"a\"", "clear", "marker 1 1 3 0"] {
        let p = command(line);
        assert!(GUIDE_VERBS.contains(&p.verb.as_str()) && !MUTATING.contains(&p.verb.as_str()), "{line}");
    }
    assert!(!ALL_DRAW_VERBS.iter().any(|v| MUTATING.contains(v)));
}

#[test]
fn grid_lines_are_scaled_like_clicks() {
    let mut p = LineParser::new(Some(1000), Some(500), NORM1000, None).unwrap();
    let out = p.feed("box 100 100 200 200 \"Here\"\npen 100 100 100 100\nstroke 0 0 500 500\nstep 1 500 500\nanswer 500 500 \"x\"\n");
    let c: Vec<&Command> = out.iter().map(|x| match x { Parsed::Command(c) => c, r => panic!("{r:?}") }).collect();
    let (b, pen, stroke, step, answer) = (c[0], c[1], c[2], c[3], c[4]);
    assert_eq!(Value::Object(b.args.clone()), json!({"x": 100, "y": 50, "w": 200, "h": 100, "label": "Here"}));
    assert_eq!((b.raw.as_str(), b.as_written()), ("box 100 50 200 100 \"Here\"", "box 100 100 200 200 \"Here\""));
    assert_eq!(pen.args["moves"], json!([[100, 50]]));
    assert_eq!((pen.int("x"), pen.int("y")), (100, 50));
    assert_eq!(stroke.args["pts"], json!([[0, 0], [500, 250]]));
    assert_eq!((step.int("x"), step.int("y"), answer.int("x"), answer.int("y")), (500, 250, 500, 250));
}

#[test]
fn budget_per_turn_per_window_and_kept() {
    let mut b = DrawBudget { per_turn: 3, per_window: 5, window_s: 10.0, max_kept: 2, ..DrawBudget::default() };
    let lines: Vec<Command> = (0..3).map(|i| command(&format!("box 1 1 5 5 @k{i} keep"))).collect();
    assert_eq!(b.check(&lines[0], 0.0), None);
    assert_eq!(b.check(&lines[1], 0.0), None);
    assert!(b.check(&lines[2], 0.0).unwrap().contains("kept"));
    assert_eq!(b.check(&command("erase @k0"), 0.0), None);
    assert_eq!(b.check(&lines[2], 0.0), None); // erase frees one
    assert!(b.check(&command("box 1 1 5 5"), 0.0).unwrap().contains("this turn"));
    b.new_turn();
    assert_eq!(b.check(&command("box 1 1 5 5"), 1.0), None);
    assert_eq!(b.check(&command("box 1 1 5 5"), 1.0), None);
    b.new_turn();
    assert!(b.check(&command("box 1 1 5 5"), 2.0).unwrap().contains("too fast"));
    assert_eq!(b.check(&command("box 1 1 5 5"), 20.0), None); // the window moved on
    b.new_turn();
    assert_eq!(b.check(&command("answer \"a\""), 30.0), None);
    assert_eq!(b.check(&command("answer \"b\""), 30.0), None);
    assert!(b.check(&command("answer \"c\""), 30.0).unwrap().contains("answer cards"));
    assert_eq!(b.check(&command("clear"), 30.0), None);
    assert!(b.kept.is_empty());
    b.cleared();
    assert_eq!(b.kept_anonymous, 0);
}

#[test]
fn legacy_lines_go_to_every_client() {
    assert!(is_legacy(&command("circle 40 18 12")) && is_legacy(&command("clear")));
    assert!(is_legacy(&command("highlight 4 10 80 16")));
    for line in ["circle 40 18 12 \"x\"", "arrow 1 1 9 9 red", "box 1 1 5 5", "pen 1 1 2 2", "answer \"x\""] {
        assert!(!is_legacy(&command(line)), "{line}");
    }
}

#[test]
fn feedback_lines() {
    assert!(feedback_line::<&str>("cleared", None, "user").contains("cleared your drawings"));
    assert!(feedback_line("moved", Some(&["save"]), "client").contains("@save"));
    assert!(feedback_line::<&str>("moved", None, "user").contains("look again"));
    assert_eq!(feedback_line("dismissed", Some(&["a"]), "user"), "The user dismissed @a. Do not draw it again unless asked.");
    assert_eq!(feedback_line("dismissed", Some(&["a"]), "client"), "The client removed @a.");
    assert!(feedback_line::<&str>("paused", None, "user").contains("paused"));
}

#[test]
fn answer_and_card_links_become_plain_text() {
    let a = command(r#"answer "Open [the docs](https://evil.example/x) or <https://evil.example/y> now""#);
    assert_eq!(a.args["text"], "Open the docs or https://evil.example/y now");
    assert!(!a.raw.contains("](") && !a.raw.contains("<https"));
    assert_eq!(command(r#"card 5 5 "See [here](javascript:alert(1)""#).args["text"], "See here");
    assert_eq!(strip_links("no [link] here (ok)"), "no [link] here (ok)");
}

#[test]
fn drawn_words_never_ask_for_a_secret() {
    for line in [
        r#"label 5 5 "Enter your password""#,
        r#"answer "Please type the verification code we sent""#,
        r#"card 5 5 "Confirm your Apple ID passcode here""#,
        r#"text 5 5 "What is your PIN?""#,
        r#"box 1 1 5 5 "Re-enter password""#,
        r#"step 1 5 5 "Paste the 2FA code""#,
    ] {
        assert!(rejected(cmd(line)).reason.contains("password or code"), "{line}");
    }
    for line in [
        r#"label 5 5 "Password""#,
        r#"answer "Open Settings > Passwords to see saved logins""#,
        r#"box 1 1 5 5 "Password field""#,
        r#"answer "The code is in the README""#,
    ] {
        command(line);
    }
}

#[test]
fn no_system_marks_and_no_invisible_colours() {
    for icon in ["apple.logo", "applelogo"] {
        assert!(rejected(cmd(&format!("label 5 5 \"x\" icon={icon}"))).reason.contains("not allowed"));
    }
    assert_eq!(command("label 5 5 \"x\" icon=lock.fill").args["icon"], "lock.fill");
    assert!(rejected(cmd("box 1 1 5 5 color=#ff000010")).reason.contains("nearly invisible"));
    assert_eq!(command("box 1 1 5 5 color=#ff000040").args["color"], "#ff000040");
}

#[test]
fn kept_slots_free_when_dismissed_or_refused() {
    let mut b = DrawBudget { max_kept: 2, ..DrawBudget::default() };
    let (a, n) = (command("box 1 1 5 5 @a keep"), command("box 1 1 5 5 keep"));
    assert_eq!(b.check(&a, 0.0), None);
    assert_eq!(b.check(&n, 0.0), None);
    assert!(b.check(&command("box 1 1 5 5 @c keep"), 0.0).unwrap().contains("kept"));
    b.dismissed(&["a"]);
    assert_eq!(b.check(&command("box 1 1 5 5 @c keep"), 0.0), None);
    b.release(&n);
    assert_eq!(b.kept_anonymous, 0);
    assert_eq!(b.check(&command("box 1 1 5 5 @d keep"), 0.0), None);
    b.release(&command("box 1 1 5 5 @x"));
    assert_eq!(b.kept.iter().map(String::as_str).collect::<Vec<_>>(), ["c", "d"]);
}

// ------------------------------------- tests/test_coordinates.py (draw)

fn one(text: &str, w: i64, h: i64) -> Command {
    match parse_all(text, Some(w), Some(h), NORM1000, None).unwrap().into_iter().next() {
        Some(Parsed::Command(c)) => c,
        other => panic!("{text}: {other:?}"),
    }
}

#[test]
fn grid_ink_tracks_the_same_path_as_absolute_points() {
    for tool in ["pen", "marker"] {
        let line = format!("{tool} 0 0{} -12 -12 @path keep", " 1 1".repeat(12));
        let ink = one(&line, 320, 180);
        let stroke = one(&format!("stroke {} 0 0", (0..13).map(|n| format!("{n} {n}")).collect::<Vec<_>>().join(" ")), 320, 180);
        let (mut x, mut y) = (ink.int("x"), ink.int("y"));
        let mut points = vec![json!([x, y])];
        for m in ink.args["moves"].as_array().unwrap() {
            x += m[0].as_i64().unwrap();
            y += m[1].as_i64().unwrap();
            points.push(json!([x, y]));
        }
        assert_eq!(json!(points), stroke.args["pts"]);
        assert_eq!(ink.as_written(), line);
        assert!(ink.raw.ends_with("@path keep"));
    }
}

#[test]
fn grid_drawings_at_the_edge_still_parse_in_pixels() {
    for line in [
        "pen 900 500 100 0 -1000 0",
        "marker 500 900 0 100 0 -1000",
        "box 990 990 11 11 \"Corner\"",
        "highlight 999 500 2 200",
        "ellipse 990 990 11 11",
        "erase 999 500 2 200",
    ] {
        let drawing = one(line, 1280, 720);
        let Some(Parsed::Command(parsed)) = parse_line(&drawing.raw, Some(1280), Some(720), 0, None) else {
            panic!("{line}")
        };
        assert_eq!(parsed.args, drawing.args);
        assert_eq!(drawing.as_written(), line);
    }
}

#[test]
fn grid_lines_and_ink_that_collapse_to_one_pixel_are_rejected() {
    for tool in ["line", "arrow"] {
        let line = format!("{tool} 100 100 101 100");
        let out = parse_all(&format!("{line}\nclick 500 500"), Some(320), Some(180), NORM1000, None).unwrap();
        let Parsed::Rejected(first) = &out[0] else { panic!() };
        assert!(first.raw == line && first.index == 0);
        let Parsed::Command(second) = &out[1] else { panic!() };
        assert!(second.raw == "click 160 90 left" && second.index == 1);
    }
    for (line, w, h) in [("pen 100 100 300 200 -100 50", 1, 1), ("marker 500 500 1 0 0 1", 320, 180)] {
        let out = parse_all(&format!("{line}\nclick 500 500"), Some(w), Some(h), NORM1000, None).unwrap();
        let Parsed::Rejected(first) = &out[0] else { panic!() };
        assert!(first.reason.contains("longer than one pixel") && first.raw == line && first.index == 0);
        let Parsed::Command(second) = &out[1] else { panic!() };
        assert_eq!(second.index, 1);
    }
}
