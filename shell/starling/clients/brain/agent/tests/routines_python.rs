//! Starling's routine tests (repo/tests/test_routine_steps.py and the routine-level parts of
//! test_routine_replay_asks_again.py; Starling @ e369e3e, MIT), ported to src/tasks/routines.rs. The server-level
//! replays (routines.set, a replay asking again over the wire) wait for server.routines' port; every routine call they
//! make is replayed from tests/fixtures/routines_tests.json by tests/routines_fixtures.rs.

use starling_brain::commands::{Command, Parsed, parse_line};
use starling_brain::elements::{ElementTable, parse_table};
use starling_brain::tasks::routines::{MAX_STEPS, Recording, Routine};
use serde_json::{Value, json};

fn field() -> Value {
    json!({"n": 1, "role": "AXTextField", "placeholder": "Search", "x": 4, "y": 10, "w": 80, "h": 16})
}

fn button() -> Value {
    json!({"n": 2, "role": "AXButton", "title": "Search", "x": 90, "y": 10, "w": 30, "h": 16})
}

fn with(base: Value, extra: Value) -> Value {
    let mut d = base;
    for (k, v) in extra.as_object().unwrap() {
        d[k] = v.clone();
    }
    d
}

fn table_at(els: &[Value], seq: i64, truncated: bool) -> ElementTable {
    parse_table(&json!({
        "table": format!("table{seq}"), "frame_seq": seq, "frame": [128, 96], "elements": els, "truncated": truncated,
    }))
    .unwrap()
}

fn table(els: &[Value]) -> ElementTable {
    table_at(els, 1, false)
}

fn command(line: &str, els: &[Value]) -> Command {
    let t = table(els);
    match parse_line(line, Some(128), Some(96), 0, Some(t.as_elements())) {
        Some(Parsed::Command(c)) => c,
        other => panic!("{line}: {other:?}"),
    }
}

fn search() -> Recording {
    let mut r = Recording::new("search for Jev", "FixtureApp");
    r.acknowledge(
        &command("type #1 \"Jev\"", &[with(field(), json!({"value": "earlier query"}))]),
        None,
    );
    r.acknowledge(&command("press #2", &[button()]), None);
    r
}

#[test]
fn record_only_the_request_and_portable_references() {
    let plan = search().candidate("done").unwrap();
    let doc = plan.payload();
    assert_eq!(
        doc["steps"],
        json!([
            {"action": "type", "role": "AXTextField", "label": "Search", "word": 3},
            {"action": "press", "role": "AXButton", "label": "Search"},
        ])
    );
    let encoded = doc.to_string();
    assert!(encoded.matches("Jev").count() == 1 && !encoded.contains("earlier query") && !encoded.contains('#'));
    let restored = Routine::read(&serde_json::from_str(&encoded).unwrap()).unwrap();
    let live = table_at(
        &[with(field(), json!({"n": 8})), with(button(), json!({"n": 7, "x": 30}))],
        2,
        false,
    );
    let commands: Vec<Command> = restored
        .steps
        .iter()
        .map(|s| s.resolve(&live, &restored.request).unwrap().unwrap())
        .collect();
    assert_eq!(
        commands.iter().map(|c| c.raw.as_str()).collect::<Vec<_>>(),
        ["type #8 \"Jev\"", "press #7"]
    );
    assert!(commands.iter().all(|c| c.args["table"] == "table2"));
}

#[test]
fn only_successful_nonempty_tasks_are_candidates() {
    for status in ["asked", "stopped", "error", "timeout", "unverified", "max_turns"] {
        assert!(search().candidate(status).is_none(), "{status}");
    }
    assert!(Recording::new("work", "FixtureApp").candidate("done").is_none());
}

#[test]
fn require_one_live_enabled_match() {
    let plan = search().candidate("done").unwrap();
    for live in [
        table(&[]),
        table(&[with(button(), json!({"title": "Find"}))]),
        table(&[with(button(), json!({"role": "AXTextField"}))]),
        table(&[with(button(), json!({"enabled": false}))]),
        table(&[with(button(), json!({"dialog": "Changed"}))]),
        table(&[button(), with(button(), json!({"n": 7}))]),
        table_at(&[button()], 1, true),
    ] {
        assert!(plan.steps[1].resolve(&live, &plan.request).unwrap().is_none());
    }
}

#[test]
fn coordinate_click_uses_the_element_at_the_point_or_hands_off() {
    let mut rec = Recording::new("weekly report", "FixtureApp");
    rec.acknowledge(&command("click 92 11", &[]), Some(&button()));
    rec.acknowledge(&command("click 5 80", &[]), None);
    rec.acknowledge(&command("press ctrl+a", &[]), None);
    let plan = rec.candidate("done").unwrap();
    let live = table(&[with(button(), json!({"n": 9, "x": 3}))]);
    assert_eq!(
        plan.steps[0].resolve(&live, &plan.request).unwrap().unwrap().raw,
        "press #9"
    );
    assert!(plan.steps[1..].iter().all(|s| s.payload() == json!({"action": "plan"})));
    assert!(
        plan.steps[1..]
            .iter()
            .all(|s| s.resolve(&live, &plan.request).unwrap().is_none())
    );
}

#[test]
fn sensitive_typing_disqualifies_the_whole_task_and_cannot_replay() {
    for extra in [
        json!({"role": "AXSecureTextField"}),
        json!({"placeholder": "Password"}),
        json!({"help": "Account PIN"}),
        json!({"dialog": "Reset"}),
    ] {
        let f = with(field(), extra.clone());
        let mut rec = search();
        rec.acknowledge(&command("type #1 \"Jev\"", std::slice::from_ref(&f)), None);
        assert!(rec.candidate("done").is_none(), "{extra}");
        let plan = search().candidate("done").unwrap();
        assert!(
            plan.steps[0].resolve(&table(&[f]), &plan.request).unwrap().is_none(),
            "{extra}"
        );
    }
}

#[test]
fn no_free_typing_unrequested_values_or_partial_overflow() {
    for line in ["type \"Jev\"", "type #1 \"unrequested\""] {
        let mut rec = search();
        rec.acknowledge(&command(line, &[field()]), None);
        assert!(rec.candidate("done").is_none(), "{line}");
    }
    let mut rec = search();
    for _ in 0..MAX_STEPS {
        rec.acknowledge(&command("press #2", &[button()]), None);
    }
    assert!(rec.candidate("done").is_none());
}

#[test]
fn a_modified_file_cannot_supply_arbitrary_commands_or_typed_values() {
    for change in [
        json!({"action": "open"}),
        json!({"word": true}),
        json!({"word": 0}),
        json!({"word": 9}),
        json!({"text": "other"}),
        json!({"label": "Password"}),
    ] {
        let mut doc = search().candidate("done").unwrap().payload();
        for (k, v) in change.as_object().unwrap() {
            doc["steps"][0][k] = v.clone();
        }
        assert!(Routine::read(&doc).is_err(), "{change}");
    }
}

#[test]
fn complex_gestures_keep_the_target_only_as_a_hint() {
    for line in [
        "rightclick 94 14",
        "double 94 14",
        "scroll 94 14 0 -1",
        "drag 94 14 110 90",
    ] {
        let mut rec = Recording::new("weekly report", "FixtureApp");
        rec.acknowledge(&command(line, &[]), Some(&button()));
        let plan = Routine::read(&rec.candidate("done").unwrap().payload()).unwrap();
        assert_eq!(
            plan.steps[0].payload(),
            json!({"action": "plan", "role": "AXButton", "label": "Search"})
        );
        assert!(
            plan.steps[0]
                .resolve(&table(&[button()]), &plan.request)
                .unwrap()
                .is_none()
        );
    }
}

#[test]
fn even_an_element_type_tagged_as_dictation_cannot_enter_history() {
    let mut rec = search();
    let mut c = command("type #1 \"Jev\"", &[field()]);
    c.args.insert("dictation_id".into(), json!("fixture"));
    rec.acknowledge(&c, None);
    assert!(rec.candidate("done").is_none());
}

// test_routine_replay_asks_again.py
#[test]
fn a_routine_cannot_type_credentials_or_its_own_text() {
    for step in [
        json!({"action": "type", "role": "AXSecureTextField", "label": "Search", "word": 1}),
        json!({"action": "type", "role": "AXTextField", "label": "Password", "word": 1}),
        json!({"action": "type", "role": "AXTextField", "label": "Search", "word": 9}),
    ] {
        let doc = json!({"request": "search for Jev", "target": "FixtureApp", "steps": [step]});
        assert!(Routine::read(&doc).is_err(), "{step}");
    }
}

#[test]
fn a_saved_press_reads_back_as_role_and_label_only() {
    for label in [
        "Send",
        "Delete",
        "Buy now",
        "Purchase",
        "Pay",
        "Place order",
        "Sign in",
        "Log in",
    ] {
        let doc = json!({"request": "Finish this", "target": "FixtureApp",
                         "steps": [{"action": "press", "role": "AXButton", "label": label}]});
        let r = Routine::read(&doc).unwrap();
        assert_eq!(r.payload(), doc);
        let live = table(&[json!({"n": 4, "role": "AXButton", "title": label, "x": 90, "y": 10, "w": 30, "h": 16})]);
        assert_eq!(r.steps[0].resolve(&live, &r.request).unwrap().unwrap().raw, "press #4");
    }
}
