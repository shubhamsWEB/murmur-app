//! act/events.rs held to the Python's starling/act/events.py: tests/fixtures/act_events.json (foundations-swift's
//! recorder, docs/starling-port/recorders/act_events.py) and tests/fixtures/act_events_sweeps.json
//! (act_events_sweeps.py), plus the event tests of tests/test_act.py and tests/test_mouse_hold.py.

use starling_brain::act::events::{HeldState, OSEvent, plan_events, release_all};
use starling_brain::act::keys::{KEY_CODES, MODIFIER_FLAGS, key_code, modifier_flag};
use starling_brain::act::mapping::Mapping;
use starling_lines::commands::{Command, Parsed, parse_line};
use serde_json::{Map, Value, json};

fn fixture(name: &str) -> Value {
    let path = format!("{}/tests/fixtures/{name}", env!("CARGO_MANIFEST_DIR"));
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

fn held_json(h: &HeldState) -> Value {
    json!({"keys": h.keys, "button": h.button})
}

fn held_of(v: &Value) -> HeldState {
    HeldState {
        keys: v["keys"]
            .as_array()
            .unwrap()
            .iter()
            .map(|k| k.as_str().unwrap().to_string())
            .collect(),
        button: v["button"].as_str().map(str::to_string),
    }
}

/// An expected event: its asdict() fields and describe().
fn check_event(got: &OSEvent, want: &Value, what: &str) {
    let mut fields = want.as_object().unwrap().clone();
    let describe = fields.remove("describe").unwrap();
    // Python keeps an int where a hand-built event was given one; the port's coordinates are floats.
    for k in ["x", "y"] {
        if let Some(v) = fields.get(k).and_then(Value::as_f64) {
            fields.insert(k.into(), json!(v));
        }
    }
    assert_eq!(got.to_json(), Value::Object(fields), "{what}");
    assert_eq!(json!(got.describe()), describe, "{what}");
}

fn check_events(got: &[OSEvent], want: &Value, what: &str) {
    let want = want.as_array().unwrap();
    assert_eq!(got.len(), want.len(), "{what}: {got:?}");
    for (g, w) in got.iter().zip(want) {
        check_event(g, w, what);
    }
}

fn command(verb: &str, args: &Value, raw: &str) -> Command {
    Command::new(verb, args.as_object().cloned().unwrap_or_else(Map::new), raw, 0)
}

const RETINA: Mapping = Mapping {
    shot_w: 1280,
    shot_h: 831,
    origin_x: 0.0,
    origin_y: 0.0,
    width_pt: 1512.0,
    height_pt: 982.0,
    display_id: 0,
};

#[test]
fn shared_fixture_cases_match() {
    let f = fixture("act_events.json");
    let mut held = HeldState::new();
    for c in f["cases"].as_array().unwrap() {
        let line = c["line"].as_str().unwrap();
        assert_eq!(held_json(&held), c["held"], "{line}: held before");
        let cmd = command(c["verb"].as_str().unwrap(), &c["args"], line);
        let mapping = if c["mapping"].as_bool().unwrap() {
            Some(&RETINA)
        } else {
            None
        };
        match plan_events(&cmd, mapping, &mut held) {
            Ok(evs) => check_events(&evs, &c["out"]["events"], line),
            Err(e) => assert_eq!(json!(e), c["out"]["error"], "{line}"),
        }
        assert_eq!(held_json(&held), c["held_after"], "{line}");
        assert_eq!(json!(held.describe()), c["held_describe"], "{line}");
        assert_eq!(json!(held.flags()), c["held_flags"], "{line}");
    }
    for r in f["release_all"].as_array().unwrap() {
        let mut h = held_of(&r["held"]);
        check_events(&release_all(&mut h), &r["out"], "release_all");
        assert_eq!(held_json(&h), r["held_after"]);
    }
    for d in f["describe"].as_array().unwrap() {
        check_event(&event_of(d), d, "describe");
    }
}

fn event_of(d: &Value) -> OSEvent {
    OSEvent {
        kind: d["kind"].as_str().unwrap().into(),
        x: d["x"].as_f64(),
        y: d["y"].as_f64(),
        button: d["button"].as_str().unwrap().into(),
        click_state: d["click_state"].as_i64().unwrap(),
        keycode: d["keycode"].as_i64(),
        key: d["key"].as_str().map(str::to_string),
        flags: d["flags"].as_u64().unwrap(),
        text: d["text"].as_str().map(str::to_string),
        dx: d["dx"].as_i64().unwrap(),
        dy: d["dy"].as_i64().unwrap(),
        ms: d["ms"].as_i64().unwrap(),
    }
}

fn mapping_of(m: &Value) -> Option<Mapping> {
    let m = m.as_object()?;
    Some(Mapping {
        shot_w: m["shot_w"].as_i64().unwrap(),
        shot_h: m["shot_h"].as_i64().unwrap(),
        origin_x: m["origin_x"].as_f64().unwrap(),
        origin_y: m["origin_y"].as_f64().unwrap(),
        width_pt: m["width_pt"].as_f64().unwrap(),
        height_pt: m["height_pt"].as_f64().unwrap(),
        display_id: m["display_id"].as_i64().unwrap(),
    })
}

#[test]
fn sweep_sequences_match() {
    let f = fixture("act_events_sweeps.json");
    assert_eq!(
        f["scroll_px_per_line"],
        json!(starling_brain::act::events::SCROLL_PX_PER_LINE)
    );
    assert_eq!(f["type_chunk"], json!(starling_brain::act::events::TYPE_CHUNK));
    let mut steps = 0;
    for c in f["cases"].as_array().unwrap() {
        let name = c["name"].as_str().unwrap();
        let mapping = mapping_of(&c["mapping"]);
        let mut held = held_of(&c["start"]);
        for s in c["steps"].as_array().unwrap() {
            let raw = s["command"]["raw"].as_str().unwrap();
            let cmd = command(s["command"]["verb"].as_str().unwrap(), &s["command"]["args"], raw);
            let what = format!("{name}: {raw}");
            match plan_events(&cmd, mapping.as_ref(), &mut held) {
                Ok(evs) => check_events(&evs, &s["events"], &what),
                Err(e) => assert_eq!(json!(e), s["error"], "{what}"),
            }
            assert_eq!(
                held_json(&held),
                json!({"keys": s["held"]["keys"], "button": s["held"]["button"]}),
                "{what}"
            );
            assert_eq!(json!(held.describe()), s["held"]["describe"], "{what}");
            assert_eq!(json!(held.flags()), s["held"]["flags"], "{what}");
            steps += 1;
        }
        check_events(&release_all(&mut held), &c["release_all"], name);
        assert_eq!(json!(held.describe()), c["held_end"]["describe"], "{name}");
    }
    for d in f["describe"].as_array().unwrap() {
        let mut ev = d["event"].clone();
        ev["describe"] = d["describe"].clone();
        check_event(&event_of(&ev), &ev, "describe");
    }
    assert!(steps > 100);
}

// ---- tests/test_act.py and tests/test_mouse_hold.py

fn parse(line: &str) -> Command {
    match parse_line(line, None, None, 0, None, false) {
        Some(Parsed::Command(c)) => c,
        other => panic!("{line}: {other:?}"),
    }
}

fn plan(line: &str, held: &mut HeldState) -> Vec<OSEvent> {
    plan_events(&parse(line), Some(&RETINA), held).unwrap()
}

#[test]
fn test_click_double_and_buttons() {
    let evs = plan("click 100 100 right x2", &mut HeldState::new());
    let kinds: Vec<&str> = evs.iter().map(|e| e.kind.as_str()).collect();
    assert_eq!(
        kinds,
        ["mouse_move", "mouse_down", "mouse_up", "mouse_down", "mouse_up"]
    );
    assert!(evs[3].click_state == 2 && evs[1].button == "right");
    let states: Vec<i64> = plan("double 1 1", &mut HeldState::new())
        .iter()
        .filter(|e| e.kind == "mouse_down")
        .map(|e| e.click_state)
        .collect();
    assert_eq!(states, [1, 2]);
}

#[test]
fn test_press_combo_flags_and_order() {
    let evs = plan("press cmd+shift+t", &mut HeldState::new());
    let order: Vec<(&str, &str)> = evs
        .iter()
        .map(|e| (e.kind.as_str(), e.key.as_deref().unwrap()))
        .collect();
    assert_eq!(
        order,
        [
            ("key_down", "cmd"),
            ("key_down", "shift"),
            ("key_down", "t"),
            ("key_up", "t"),
            ("key_up", "shift"),
            ("key_up", "cmd")
        ]
    );
    assert_eq!(evs[2].flags, modifier_flag("cmd") | modifier_flag("shift"));
    assert_eq!(evs[2].keycode, key_code("t"));
    assert_eq!(evs.last().unwrap().flags, 0);
    assert_eq!(KEY_CODES.len(), 88);
    assert_eq!(MODIFIER_FLAGS.len(), 9);
}

#[test]
fn test_hold_applies_flags_to_clicks_and_release_all() {
    let mut held = HeldState::new();
    assert_eq!(plan("hold cmd", &mut held)[0].kind, "key_down");
    assert!(plan("hold cmd", &mut held).is_empty()); // idempotent
    let click = plan("click 10 10", &mut held);
    assert!(click.iter().all(|e| e.flags == modifier_flag("cmd")));
    assert_eq!(held.describe(), "cmd");
    let evs = release_all(&mut held);
    let got: Vec<(&str, &str)> = evs
        .iter()
        .map(|e| (e.kind.as_str(), e.key.as_deref().unwrap()))
        .collect();
    assert_eq!(got, [("key_up", "cmd")]);
    assert_eq!(held.describe(), "none");
}

#[test]
fn test_type_chunks_and_scroll_direction() {
    let evs = plan(&format!("type \"{}\"", "x".repeat(45)), &mut HeldState::new());
    let lens: Vec<usize> = evs.iter().map(|e| e.text.as_ref().unwrap().len()).collect();
    assert_eq!(lens, [20, 20, 5]);
    let sc = &plan("scroll 10 10 0 400", &mut HeldState::new())[1];
    assert!(sc.kind == "scroll" && sc.dy < 0); // positive DY = scroll down = negative wheel
    assert_eq!(plan("scroll 10 10 0 -5", &mut HeldState::new())[1].dy, 1);
}

#[test]
fn test_drag_has_down_moves_up() {
    let evs = plan("drag 0 0 100 100", &mut HeldState::new());
    let kinds: Vec<&str> = evs
        .iter()
        .filter(|e| e.kind != "sleep")
        .map(|e| e.kind.as_str())
        .collect();
    assert!(kinds[0] == "mouse_move" && kinds[1] == "mouse_down" && *kinds.last().unwrap() == "mouse_up");
    assert_eq!(kinds.iter().filter(|k| **k == "mouse_drag").count(), 8);
}

const M: Mapping = Mapping {
    shot_w: 1280,
    shot_h: 800,
    origin_x: 0.0,
    origin_y: 0.0,
    width_pt: 1440.0,
    height_pt: 900.0,
    display_id: 0,
};

#[test]
fn test_mouse_hold_drag_release_events() {
    let mut held = HeldState::new();
    let p = |line: &str, held: &mut HeldState| plan_events(&parse(line), Some(&M), held).unwrap();
    assert_eq!(p("hold mouse", &mut held)[0].kind, "mouse_down");
    assert_eq!(held.describe(), "mouse:left");
    assert!(p("hold mouse", &mut held).is_empty());
    assert_eq!(p("move 100 100", &mut held)[0].kind, "mouse_drag");
    let up = p("release mouse", &mut held);
    assert!(up[0].kind == "mouse_up" && up[0].describe().contains("cursor"));
    assert_eq!(p("move 100 100", &mut held)[0].kind, "mouse_move");
    p("hold mouse right", &mut held);
    let kinds: Vec<String> = release_all(&mut held).into_iter().map(|e| e.kind).collect();
    assert_eq!(kinds, ["mouse_up"]);
    assert!(matches!(
        parse_line("hold mouse sideways", None, None, 0, None, false),
        Some(Parsed::Rejected(_))
    ));
}

#[test]
fn pointer_lines_need_a_mapping() {
    let err = plan_events(&parse("click 1 1"), None, &mut HeldState::new()).unwrap_err();
    assert_eq!(err, "pointer command without a frame mapping");
}
