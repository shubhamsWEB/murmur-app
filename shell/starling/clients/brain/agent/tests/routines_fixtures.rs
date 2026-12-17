//! Routines (port of Starling's src/starling/tasks/routines.py, MIT) against what the Python did:
//! tests/fixtures/routines_tests.json (every call Starling's routine tests made) and routines_sweeps.json (sweeps
//! of lines, words, documents, live tables and recordings), recorded by docs/starling-port/recorders/routines_*.py.
//!
//! One test function on purpose: a test of the Python suite set STARLING_TEST_TOKEN (redact() scrubs its value),
//! so this sets it too before anything runs, with no other test of this binary reading the environment meanwhile.

mod gate_support;

use starling_brain::elements::ElementTable;
use starling_brain::tasks::routines::{
    MAX_STEPS, Recording, Routine, Step, public_line, search_field, valid_goal, word,
};
use gate_support::*;
use serde_json::{Value, json};

fn step(v: &Value) -> Step {
    Step::new(
        v["action"].as_str().unwrap(),
        v["role"].as_str().unwrap(),
        v["label"].as_str().unwrap(),
        v["word"].as_i64(),
    )
}

fn step_json(s: &Step) -> Value {
    json!({"action": s.action, "role": s.role, "label": s.label, "word": s.word})
}

fn element_table(v: &Value) -> ElementTable {
    ElementTable::new(
        v["table"].as_str().unwrap(),
        v["frame_seq"].as_i64().unwrap(),
        v["width"].as_i64().unwrap(),
        v["height"].as_i64().unwrap(),
        v["elements"]
            .as_array()
            .unwrap()
            .iter()
            .map(|e| (e[0].as_i64().unwrap(), e[1].clone()))
            .collect(),
        v["truncated"].as_bool().unwrap(),
    )
}

fn result<T>(r: Result<T, String>, ok: impl Fn(T) -> Value) -> Value {
    match r {
        Ok(v) => json!({"out": ok(v)}),
        Err(e) => json!({"error": e}),
    }
}

fn want(rec: &Value) -> Value {
    match rec.get("error") {
        Some(e) => json!({"error": e}),
        None => json!({"out": rec["out"]}),
    }
}

fn cmd_json(c: &starling_brain::commands::Command) -> Value {
    let mut v = json!({"verb": c.verb, "args": Value::Object(c.args.clone()), "raw": c.raw});
    if let Some(s) = &c.source {
        v["source"] = json!(s);
    }
    v
}

fn check_functions(recs: &[Value], diffs: &mut Vec<String>) {
    for rec in recs {
        let a = rec["args"].as_array().unwrap();
        let got = match rec["fn"].as_str().unwrap() {
            "_public_line" => json!({"out": public_line(&a[0], a[1].as_u64().unwrap() as usize)}),
            "_search_field" => json!({"out": search_field(&a[0])}),
            "_word" => result(word(a[0].as_str().unwrap(), Some(&a[1])), Value::from),
            "_valid_goal" => json!({"out": valid_goal(&a[0], &a[1])}),
            other => panic!("unknown function {other}"),
        };
        if got != want(rec) {
            diffs.push(format!("{}({}): {got}, Python {}", rec["fn"], rec["args"], want(rec)));
        }
    }
}

fn check_reads(recs: &[Value], diffs: &mut Vec<String>) {
    for rec in recs {
        let got = if rec["kind"] == "step" {
            result(Step::read(&rec["data"], rec["request"].as_str().unwrap()), |s| {
                step_json(&s)
            })
        } else {
            result(Routine::read(&rec["data"]), |r| r.payload())
        };
        let mut w = want(rec);
        if w.get("error").and_then(Value::as_str) == Some("AttributeError") {
            w = json!({"error": "invalid routine step"});
        }
        if got != w {
            diffs.push(format!("{} read {}: {got}, Python {w}", rec["kind"], rec["data"]));
        }
    }
}

fn check_resolves(recs: &[Value], diffs: &mut Vec<String>) {
    for rec in recs {
        let s = step(&rec["step"]);
        let t = element_table(&rec["table"]);
        let got = result(s.resolve(&t, rec["request"].as_str().unwrap()), |c| {
            c.map_or(Value::Null, |c| cmd_json(&c))
        });
        if got != want(rec) {
            diffs.push(format!(
                "resolve {} on {}: {got}, Python {}",
                rec["step"],
                rec["table"],
                want(rec)
            ));
        }
    }
}

fn check_recordings(recs: &[Value], diffs: &mut Vec<String>) -> usize {
    let mut ops = 0;
    for rec in recs {
        let mut r = Recording::new(rec["request"].as_str().unwrap(), rec["target"].as_str().unwrap());
        if let Some(steps) = rec.get("steps").and_then(Value::as_array) {
            r.steps = steps.iter().map(step).collect();
        }
        if let Some(e) = rec.get("eligible").and_then(Value::as_bool) {
            r.eligible = e;
        }
        for op in rec["ops"].as_array().unwrap() {
            ops += 1;
            if op["op"] == "acknowledge" {
                let c = command(&op["cmd"]);
                let hit = (!op["hit"].is_null()).then_some(&op["hit"]);
                r.acknowledge(&c, hit);
                let steps: Vec<Value> = r.steps.iter().map(step_json).collect();
                if json!(steps) != op["steps"] || json!(r.eligible) != op["eligible"] {
                    diffs.push(format!(
                        "acknowledge {} hit {} in {:?}: steps {steps:?} eligible {}, Python {} {}",
                        c.raw, op["hit"], rec["request"], r.eligible, op["steps"], op["eligible"]
                    ));
                    break;
                }
            } else {
                let got = r
                    .candidate(op["status"].as_str().unwrap())
                    .map_or(Value::Null, |c| c.payload());
                if got != op["out"] {
                    diffs.push(format!(
                        "candidate {} of {:?}: {got}, Python {}",
                        op["status"], rec["request"], op["out"]
                    ));
                }
            }
        }
    }
    ops
}

#[test]
fn routines_match_python_on_every_recorded_call_and_sweep() {
    // SAFETY: the only test in this binary; nothing else reads the environment while it is set.
    unsafe { std::env::set_var("STARLING_TEST_TOKEN", "synthetic-value") };
    assert_eq!(MAX_STEPS, 40);
    for name in ["routines_tests.json", "routines_sweeps.json"] {
        let f = load(name);
        let mut diffs = vec![];
        let funcs = f["functions"].as_array().unwrap();
        check_functions(funcs, &mut diffs);
        report(&format!("{name} functions"), funcs.len(), &diffs);
        let reads = f["reads"].as_array().unwrap();
        check_reads(reads, &mut diffs);
        report(&format!("{name} reads"), reads.len(), &diffs);
        let resolves = f["resolves"].as_array().unwrap();
        check_resolves(resolves, &mut diffs);
        report(&format!("{name} resolves"), resolves.len(), &diffs);
        let recs = f["recordings"].as_array().unwrap();
        let ops = check_recordings(recs, &mut diffs);
        report(&format!("{name} recordings ({ops} calls)"), recs.len(), &diffs);
        if let Some(actionable) = f.get("actionable") {
            let mut ours: Vec<&str> = starling_brain::elements::ACTIONABLE.to_vec();
            ours.sort();
            assert_eq!(json!(ours), *actionable);
        }
    }
}
