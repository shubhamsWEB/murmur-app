//! The safety gate (port of Starling's src/starling/safety/gate.py, MIT) against what the Python gate did:
//! tests/fixtures/gate_tests.json (every call Starling's test suite made into the gate) and gate_sweeps.json (sweeps
//! of texts, names, keys, commands, elements, deciders and sequences), recorded by
//! docs/starling-port/recorders/gate_tests.py and gate_sweeps.py. Every case must give the Python's answer.
//!
//! Known representational differences, applied to the expected value and counted: a decider score the Python held
//! as an int prints as a float in Rust (`5` there, `5.0` here: `decide::base::Answer.score` is an `f64`), and a score
//! the Python held as a str, bool or bytes cannot reach the Rust gate at all (those cases are skipped, and counted).

mod gate_support;

use std::collections::BTreeMap;
use std::sync::Arc;

use starling_brain::decide::base::{Answer, Decider};
use starling_brain::decide::local::readings;
use starling_brain::decide::pyunicode::category;
use starling_brain::safety::gate::{
    self as g, SENSITIVE_FIELD, SafetyGate, Verdict, at_command_position, fast_name_ok, has_line_break, is_focus_key,
    leaves_field_at, letter_script, normalized_score, plain_line, presses_focus, starts_starling_agent, tab_then_press,
    typed_key,
};
use gate_support::*;
use serde_json::{Value, json};

fn sorted(set: impl IntoIterator<Item = String>) -> Vec<String> {
    let mut v: Vec<String> = set.into_iter().collect();
    v.sort();
    v
}

/// The decider a recorded assess met, rebuilt: None, or a script with its recorded answer. Err for a score an f64
/// cannot hold.
fn recorded_decider(state: &Value, calls: &[Value]) -> Result<Option<Arc<Script>>, String> {
    let Some(d) = state.get("decider").filter(|d| !d.is_null()) else {
        return Ok(None);
    };
    let name = d["name"].as_str().unwrap_or("decider");
    let behaviour = match calls.first() {
        None => Behaviour::Answers(vec![]),
        Some(c) if c.get("timeout").is_some() => Behaviour::Timeout,
        Some(c) if c.get("raises").is_some() => Behaviour::Raises(c["raises"].as_str().unwrap().to_string()),
        Some(c) => Behaviour::Answers(answers(&c["answers"])?),
    };
    Ok(Some(if d["text_only"].as_bool().unwrap_or(false) {
        Script::text_only(name, behaviour)
    } else {
        Script::new(name, behaviour)
    }))
}

/// The expected verdict, with an int score's repr read as Python would print the float the port holds.
fn expected(out: &Value, calls: &[Value]) -> Value {
    let mut out = out.clone();
    for c in calls {
        for a in c.get("answers").and_then(Value::as_array).into_iter().flatten() {
            if a["score"].get("int").is_some()
                && let Some((py, port)) = float_repr_of(&a["score"])
            {
                for k in ["backend", "reason"] {
                    let s = out[k].as_str().unwrap().to_string();
                    let from = format!("unusable risk score {py})");
                    out[k] = Value::String(s.replace(&from, &format!("unusable risk score {port})")));
                }
            }
        }
    }
    out
}

struct Replay {
    diffs: Vec<String>,
    skipped: usize,
    n: usize,
}

fn replay_assess(rt: &tokio::runtime::Runtime, rec: &Value, cmd_v: &Value, r: &mut Replay) {
    let state = &rec["gate"];
    let calls = rec["decider_calls"].as_array().unwrap();
    let script = match recorded_decider(state, calls) {
        Ok(s) => s,
        Err(_) => {
            r.skipped += 1;
            return;
        }
    };
    let spy = Arc::new(LocalSpy::default());
    let mut gate = gate(state, script.clone().map(|s| s as Arc<dyn Decider>), None);
    let fallback_script = rec.get("fallback_script").and_then(Value::as_array);
    match fallback_script {
        Some(fs) => {
            let b = match fs.first() {
                Some(c) if c.get("answers").is_some() => Behaviour::Answers(answers(&c["answers"]).unwrap()),
                Some(c) if c.get("raises").is_some() => Behaviour::Raises(c["raises"].as_str().unwrap().into()),
                _ => Behaviour::Answers(vec![]),
            };
            gate.fallback = Script::new("fallback", b);
        }
        None => gate.fallback = spy.clone(),
    }
    let cmd = command(cmd_v);
    let targets: Vec<Value> = rec["targets"].as_array().cloned().unwrap_or_default();
    let held = strs(&rec["held"]);
    let frame = frame();
    let f = rec["frame"].as_bool().unwrap_or(false).then_some(&frame);
    let v = rt.block_on(gate.assess(
        &cmd,
        f,
        rec["context"].as_str().unwrap(),
        rec["under"].as_str().unwrap(),
        &targets,
        &held,
        rec["allow_fast"].as_bool().unwrap_or(true),
    ));
    r.n += 1;
    let want = expected(&rec["out"], calls);
    if let Some(d) = verdict_diff(&v, &want) {
        r.diffs.push(format!("assess {}: {d}", cmd.raw));
    }
    // What the decider was asked and what the offline check read.
    if let Some(s) = &script {
        let got = s.texts();
        let want: Vec<String> = calls.iter().map(|c| c["text"].as_str().unwrap().to_string()).collect();
        if got != want {
            r.diffs
                .push(format!("assess {}: decider asked {got:?}, Python {want:?}", cmd.raw));
        }
    }
    let fb_want: Vec<String> = match rec.get("fallback_calls") {
        Some(Value::Array(c)) => c.iter().map(|c| c["text"].as_str().unwrap().to_string()).collect(),
        _ => strs(&rec["fallback_texts"]),
    };
    if fallback_script.is_none() {
        let got = spy.texts.lock().unwrap().clone();
        if got != fb_want {
            r.diffs.push(format!(
                "assess {}: offline check read {got:?}, Python {fb_want:?}",
                cmd.raw
            ));
        }
    }
}

fn replay_finalize(
    rt: &tokio::runtime::Runtime,
    rec: &Value,
    cmd: &Value,
    v_in: &Value,
    confirm: Option<&str>,
    r: &mut Replay,
) {
    let gate = gate(&rec["gate"], None, confirm.map(confirm_fn));
    let cmd = command(cmd);
    let out = rt.block_on(gate.finalize(&cmd, verdict(v_in)));
    r.n += 1;
    if let Some(d) = verdict_diff(&out, &rec["out"]) {
        r.diffs.push(format!("finalize {}: {d}", cmd.raw));
    }
    let held = sorted(gate.held_set().iter().cloned());
    if held != strs(&rec["held_after"]) {
        r.diffs.push(format!(
            "finalize {}: held after {held:?}, Python {}",
            cmd.raw, rec["held_after"]
        ));
    }
}

#[test]
fn every_call_the_python_test_suite_made_gives_the_same_answer() {
    let f = gate_tests();
    let rt = runtime();
    let mut r = Replay {
        diffs: vec![],
        skipped: 0,
        n: 0,
    };
    let mut by_fn: BTreeMap<String, usize> = BTreeMap::new();
    for rec in f["calls"].as_array().unwrap() {
        let name = rec["fn"].as_str().unwrap();
        *by_fn.entry(name.to_string()).or_default() += 1;
        match name {
            "assess" => replay_assess(&rt, rec, &rec["cmd"], &mut r),
            "finalize" => {
                let confirm = match &rec["confirm"] {
                    Value::Null if rec["has_confirm"].as_bool() == Some(true) => Some("raises"),
                    Value::Null => None,
                    c if c.get("raises").is_some() => Some("raises"),
                    c if c["returns"] == json!(true) => Some("yes"),
                    _ => Some("no"),
                };
                replay_finalize(&rt, rec, &rec["cmd"], &rec["v"], confirm, &mut r);
            }
            "floor" => {
                r.n += 1;
                let cmd = command(&rec["cmd"]);
                let targets = rec["targets"].as_array().cloned().unwrap_or_default();
                let got = SafetyGate::floor(&cmd, rec["under"].as_str().unwrap(), &targets);
                if got != rec["out"].as_str().unwrap() {
                    r.diffs
                        .push(format!("floor {}: {got:?}, Python {}", cmd.raw, rec["out"]));
                }
            }
            "fast_field" => {
                r.n += 1;
                let got = SafetyGate::fast_field(&rec["el"]);
                if got != rec["out"].as_bool().unwrap() {
                    r.diffs.push(format!("fast_field {}: {got}", rec["el"]));
                }
            }
            "held_keys" | "mouse_held" => {
                r.n += 1;
                let gate = gate(&rec["gate"], None, None);
                let held = strs(&rec["held"]);
                let got = if name == "held_keys" {
                    json!(sorted(gate.held_keys(&held)))
                } else {
                    json!(gate.mouse_held(&held))
                };
                if got != rec["out"] {
                    r.diffs
                        .push(format!("{name} {}: {got}, Python {}", rec["held"], rec["out"]));
                }
            }
            _ => {
                r.n += 1;
                let gate = gate(&rec["gate"], None, None);
                let cmd = command(&rec["cmd"]);
                let held = strs(&rec["held"]);
                let got = match name {
                    "rule_check" => gate.rule_check(&cmd, &held).map_or(Value::Null, |v| verdict_json(&v)),
                    "needs_risk_check" => json!(gate.needs_risk_check(&cmd, &held)),
                    "fast_allow" => json!(gate.fast_allow(&cmd, &held)),
                    "closes" => json!(gate.closes(&cmd)),
                    "keys_down" => json!(sorted(gate.keys_down(&cmd, &held))),
                    "ordered_verdict" => verdict_json(&gate.ordered_verdict(&cmd, verdict(&rec["v"]))),
                    other => panic!("unknown recorded call {other}"),
                };
                let want = if name == "ordered_verdict" || name == "rule_check" {
                    strip_ms(&rec["out"])
                } else {
                    rec["out"].clone()
                };
                if got != want {
                    r.diffs.push(format!("{name} {}: {got}, Python {want}", cmd.raw));
                }
            }
        }
    }
    eprintln!(
        "calls by function: {by_fn:?}; skipped (score an f64 cannot hold): {}",
        r.skipped
    );
    assert!(r.skipped <= 2, "skipped {}", r.skipped);
    report("gate_tests.json calls", r.n, &r.diffs);
}

fn verdict_json(v: &Verdict) -> Value {
    json!({"action": v.action, "reason": v.reason, "risk": v.risk, "backend": v.backend, "fast": v.fast})
}

fn strip_ms(v: &Value) -> Value {
    if v.is_null() {
        return v.clone();
    }
    json!({"action": v["action"], "reason": v["reason"], "risk": v["risk"], "backend": v["backend"], "fast": v["fast"]})
}

#[test]
fn every_function_call_the_python_test_suite_made_gives_the_same_answer() {
    let f = gate_tests();
    let mut diffs = vec![];
    let funcs = f["functions"].as_array().unwrap();
    for rec in funcs {
        let args = rec["args"].as_array().unwrap();
        let s = || args[0].as_str().unwrap();
        let got = match rec["fn"].as_str().unwrap() {
            "fast_name_ok" => json!(fast_name_ok(s())),
            "plain_line" => json!(plain_line(s())),
            "starts_starling_agent" => json!(starts_starling_agent(s())),
            "leaves_field_at" => json!(leaves_field_at(s())),
            "at_command_position" => json!(at_command_position(s(), args[1].as_u64().unwrap() as usize)),
            "has_line_break" => json!(has_line_break(s())),
            "typed_key" => json!(typed_key(s().chars().next().unwrap())),
            "is_focus_key" => json!(is_focus_key(&command(&args[0]))),
            "presses_focus" => json!(presses_focus(&command(&args[0]))),
            "normalized_score" => {
                let mut a = Answer::new(args[0]["name"].as_str().unwrap(), "score");
                match score(&args[0]["score"]) {
                    Ok(sc) => a.score = sc,
                    Err(_) => continue, // a str/bool/bytes score cannot reach an f64 Answer
                }
                let got = normalized_score(&a, args[1].as_i64().unwrap());
                if same_float(got, rec["out"].as_f64()) {
                    continue;
                }
                json!(got)
            }
            other => panic!("unknown function {other}"),
        };
        if got != rec["out"] {
            diffs.push(format!("{}({}): {got}, Python {}", rec["fn"], rec["args"], rec["out"]));
        }
    }
    report("gate_tests.json functions", funcs.len(), &diffs);
}

#[test]
fn typed_text_sweeps_match_python() {
    let f = gate_sweeps();
    let texts = f["texts"].as_array().unwrap();
    let gates: Vec<(&str, SafetyGate)> = ["macos", "windows", "linux"]
        .iter()
        .map(|p| (*p, gate(&json!({"platform": p}), None, None)))
        .collect();
    let mut diffs = vec![];
    for rec in texts {
        let t = rec["text"].as_str().unwrap();
        let show: String = format!("{t:?}").chars().take(120).collect();
        let checks = [
            ("agent", json!(starts_starling_agent(t)), &rec["agent"]),
            ("leaves", json!(leaves_field_at(t)), &rec["leaves"]),
            ("plain", json!(plain_line(t)), &rec["plain"]),
            ("breaks", json!(has_line_break(t)), &rec["breaks"]),
            ("focus_text", json!(tab_then_press(t)), &rec["focus_text"]),
        ];
        for (what, got, want) in checks {
            if &got != want {
                diffs.push(format!("{what} {show}: {got}, Python {want}"));
            }
        }
        if let Some(p) = rec["positions"].as_str() {
            let n = t.chars().count();
            let got: String = (0..=n)
                .map(|i| if at_command_position(t, i) { '1' } else { '0' })
                .collect();
            if got != p {
                diffs.push(format!("positions {show}: {got}, Python {p}"));
            }
        }
        let cmd = cmd("type", json!({"text": t}), "type");
        for (p, gate) in &gates {
            let want = rec["rule"].get("all").unwrap_or(&rec["rule"][*p]);
            let got = gate
                .rule_check(&cmd, &[])
                .map_or(Value::Null, |v| json!([v.action, v.reason]));
            if &got != want {
                diffs.push(format!("rule {p} {show}: {got}, Python {want}"));
            }
        }
    }
    report("gate_sweeps.json texts", texts.len(), &diffs);
}

#[test]
fn field_name_sweeps_match_python() {
    let f = gate_sweeps();
    let names = f["names"].as_array().unwrap();
    let mut diffs = vec![];
    for rec in names {
        let n = rec["name"].as_str().unwrap();
        if json!(fast_name_ok(n)) != rec["fast"] {
            diffs.push(format!("fast_name_ok {n:?}: Python {}", rec["fast"]));
        }
        let sens: Vec<bool> = readings(n).iter().map(|r| SENSITIVE_FIELD.is_search(r)).collect();
        if json!(sens) != rec["sensitive"] {
            diffs.push(format!(
                "SENSITIVE_FIELD on readings of {n:?}: {sens:?}, Python {}",
                rec["sensitive"]
            ));
        }
        if json!(SENSITIVE_FIELD.is_search(n)) != rec["raw_sensitive"] {
            diffs.push(format!("SENSITIVE_FIELD {n:?}: Python {}", rec["raw_sensitive"]));
        }
    }
    report("gate_sweeps.json names", names.len(), &diffs);
}

#[test]
fn typed_keys_match_python() {
    let f = gate_sweeps();
    let tk = &f["typed_keys"];
    let changed = tk["changed"].as_object().unwrap();
    let mut diffs = vec![];
    let mut n = 0;
    for r in tk["domain"].as_array().unwrap() {
        for cp in r[0].as_u64().unwrap()..=r[1].as_u64().unwrap() {
            let Some(ch) = char::from_u32(cp as u32) else { continue };
            n += 1;
            let want = changed
                .get(&cp.to_string())
                .and_then(Value::as_str)
                .map_or(ch.to_string(), str::to_string);
            let got = typed_key(ch);
            if got != want {
                diffs.push(format!("typed_key U+{cp:04X}: {got:?}, Python {want:?}"));
            }
        }
    }
    report("gate_sweeps.json typed keys", n, &diffs);
}

#[test]
fn element_sweeps_match_python() {
    let f = gate_sweeps();
    let els = f["elements"].as_array().unwrap();
    let mut diffs = vec![];
    for rec in els {
        let e = &rec["el"];
        if SafetyGate::fast_field(e) != rec["fast_field"].as_bool().unwrap() {
            diffs.push(format!("fast_field {e}: Python {}", rec["fast_field"]));
        }
        if !e.is_object() {
            continue;
        }
        for (verb, line) in [
            ("el_press", "press #1"),
            ("el_type", "type #1 \"x\""),
            ("el_focus", "focus #1"),
        ] {
            let mut args = json!({"el": 1, "table": "t1", "element": e});
            if verb == "el_type" {
                args["text"] = json!("x");
            }
            let c = cmd(verb, args, line);
            let got = SafetyGate::floor(&c, "", &[]);
            if got != rec["floor"][verb].as_str().unwrap() {
                diffs.push(format!("floor {verb} {e}: {got:?}, Python {}", rec["floor"][verb]));
            }
            let got = SafetyGate::describe(&c, "", &[]);
            if got != rec["describe"][verb].as_str().unwrap() {
                diffs.push(format!(
                    "describe {verb} {e}: {got:?}, Python {}",
                    rec["describe"][verb]
                ));
            }
        }
        let click = cmd(
            "click",
            json!({"x": 1, "y": 1, "button": "left", "count": 1}),
            "click 1 1",
        );
        let t = [e.clone()];
        if SafetyGate::floor(&click, "", &t) != rec["target_floor"].as_str().unwrap() {
            diffs.push(format!("target floor {e}: Python {}", rec["target_floor"]));
        }
        if SafetyGate::describe(&click, "", &t) != rec["target_describe"].as_str().unwrap() {
            diffs.push(format!("target describe {e}: Python {}", rec["target_describe"]));
        }
        for (under, want) in rec["under_floor"].as_object().unwrap() {
            let got = SafetyGate::floor(&click, under, &t);
            if got != want.as_str().unwrap() {
                diffs.push(format!("floor under {under:?} {e}: {got:?}, Python {want}"));
            }
        }
    }
    report("gate_sweeps.json elements", els.len(), &diffs);
}

#[test]
fn rule_sweeps_match_python() {
    let f = gate_sweeps();
    let commands = f["commands"].as_array().unwrap();
    let rules = f["rules"].as_array().unwrap();
    let mut diffs = vec![];
    for rec in rules {
        let gate = gate(&rec["gate"], None, None);
        let c = command(&commands[rec["cmd"].as_u64().unwrap() as usize]);
        let held = strs(&rec["held"]);
        let got = json!({
            "rule_check": gate.rule_check(&c, &held).map(|v| json!([v.action, v.reason])),
            "needs_risk_check": gate.needs_risk_check(&c, &held),
            "keys_down": sorted(gate.keys_down(&c, &held)),
            "held_keys": sorted(gate.held_keys(&held)),
            "mouse_held": gate.mouse_held(&held),
            "closes": gate.closes(&c),
            "fast_allow": gate.fast_allow(&c, &held),
        });
        for (k, v) in got.as_object().unwrap() {
            if v != &rec[k] {
                diffs.push(format!(
                    "{k} {} gate {} held {}: {v}, Python {}",
                    c.raw, rec["gate"], rec["held"], rec[k]
                ));
            }
        }
    }
    report("gate_sweeps.json rules", rules.len(), &diffs);
}

#[test]
fn ordered_verdict_sweeps_match_python() {
    let f = gate_sweeps();
    let commands = f["commands"].as_array().unwrap();
    let incoming = f["incoming"].as_array().unwrap();
    let recs = f["ordered"].as_array().unwrap();
    let mut diffs = vec![];
    for rec in recs {
        let gate = gate(&rec["gate"], None, None);
        let c = command(&commands[rec["cmd"].as_u64().unwrap() as usize]);
        let v = verdict(&incoming[rec["v"].as_u64().unwrap() as usize]);
        let got = gate.ordered_verdict(&c, v);
        if let Some(d) = verdict_diff(&got, &rec["out"]) {
            diffs.push(format!("ordered_verdict {} gate {}: {d}", c.raw, rec["gate"]));
        }
    }
    report("gate_sweeps.json ordered verdicts", recs.len(), &diffs);
}

#[test]
fn finalize_sweeps_match_python() {
    let f = gate_sweeps();
    let commands = f["commands"].as_array().unwrap();
    let incoming = f["incoming"].as_array().unwrap();
    let recs = f["finalize"].as_array().unwrap();
    let rt = runtime();
    let mut r = Replay {
        diffs: vec![],
        skipped: 0,
        n: 0,
    };
    for rec in recs {
        let c = &commands[rec["cmd"].as_u64().unwrap() as usize];
        let v = &incoming[rec["v"].as_u64().unwrap() as usize];
        replay_finalize(&rt, rec, c, v, rec["confirm"].as_str(), &mut r);
    }
    report("gate_sweeps.json finalize", r.n, &r.diffs);
}

#[test]
fn scores_match_python() {
    let f = gate_sweeps();
    let recs = f["scores"].as_array().unwrap();
    let mut diffs = vec![];
    let mut n = 0;
    for rec in recs {
        let Ok(s) = score(&rec["score"]) else { continue };
        n += 1;
        let mut a = Answer::new("risk", "score");
        a.score = s;
        let got = normalized_score(&a, rec["levels"].as_i64().unwrap());
        if !same_float(got, rec["out"].as_f64()) {
            diffs.push(format!(
                "normalized_score({:?}, {}): {got:?}, Python {}",
                s, rec["levels"], rec["out"]
            ));
        }
    }
    report("gate_sweeps.json scores", n, &diffs);
}

#[test]
fn assess_sweeps_with_scripted_deciders_match_python() {
    let f = gate_sweeps();
    let commands = f["commands"].as_array().unwrap();
    let recs = f["assess"].as_array().unwrap();
    let rt = runtime();
    let mut r = Replay {
        diffs: vec![],
        skipped: 0,
        n: 0,
    };
    for rec in recs {
        // The sweep's decider as the test-suite recorder writes it.
        let mut rec = rec.clone();
        let calls: Vec<Value> = rec["decider_calls"].as_array().cloned().unwrap_or_default();
        let dec = rec["decider"].clone();
        if !dec.is_null() {
            rec["gate"]["decider"] =
                json!({"name": "script", "text_only": dec["text_only"].as_bool().unwrap_or(false)});
            let mut calls = calls.clone();
            if let Some(first) = calls.first_mut() {
                match dec["kind"].as_str().unwrap() {
                    "answers" => first["answers"] = dec["answers"].clone(),
                    "raises" => first["raises"] = dec["raises"].clone(),
                    _ => first["timeout"] = json!(true),
                }
            }
            rec["decider_calls"] = json!(calls);
        }
        if dec.get("kind").and_then(Value::as_str) == Some("timeout") {
            rec["gate"]["timeout_s"] = json!(0.01);
        }
        let c = commands[rec["cmd"].as_u64().unwrap() as usize].clone();
        replay_assess(&rt, &rec, &c, &mut r);
    }
    eprintln!("skipped: {}", r.skipped);
    assert_eq!(r.skipped, 0);
    report("gate_sweeps.json assess", r.n, &r.diffs);
}

#[test]
fn sequences_in_order_and_streamed_match_python() {
    let f = gate_sweeps();
    let commands = f["commands"].as_array().unwrap();
    let recs = f["sequences"].as_array().unwrap();
    let rt = runtime();
    let mut diffs = vec![];
    for rec in recs {
        let platform = rec["platform"].as_str().unwrap();
        let confirm = rec["confirm"].as_str().map(confirm_fn);
        let state = json!({"platform": platform, "live": true, "confirmations": rec["confirmations"]});
        let mut risk = Answer::new("risk", "score");
        risk.score = rec["risk"].as_f64();
        let gate = gate(
            &state,
            Some(Script::new("script", Behaviour::Answers(vec![risk]))),
            confirm,
        );
        let cmds: Vec<_> = rec["cmds"]
            .as_array()
            .unwrap()
            .iter()
            .map(|i| command(&commands[i.as_u64().unwrap() as usize]))
            .collect();
        let out: Vec<(Verdict, Vec<String>)> = rt.block_on(async {
            let mut out = vec![];
            if rec["how"] == "in_order" {
                for c in &cmds {
                    let v = gate.assess(c, None, "Task: x", "", &[], &[], true).await;
                    let v = gate.finalize(c, v).await;
                    out.push((v, sorted(gate.held_set().iter().cloned())));
                }
            } else {
                let assessed = futures_util::future::join_all(
                    cmds.iter().map(|c| gate.assess(c, None, "Task: x", "", &[], &[], true)),
                )
                .await;
                for (c, v) in cmds.iter().zip(assessed) {
                    let v = gate.finalize(c, v).await;
                    out.push((v, sorted(gate.held_set().iter().cloned())));
                }
            }
            out
        });
        for (i, ((v, held), want)) in out.iter().zip(rec["out"].as_array().unwrap()).enumerate() {
            if let Some(d) = verdict_diff(v, &want["v"]) {
                diffs.push(format!("{} {:?} {} line {i}: {d}", platform, rec["lines"], rec["how"]));
            }
            if json!(held) != want["held"] {
                diffs.push(format!(
                    "{} {:?} line {i}: held {held:?}, Python {}",
                    platform, rec["lines"], want["held"]
                ));
            }
        }
    }
    report("gate_sweeps.json sequences", recs.len(), &diffs);
}

/// gate_unicode.json: the gate's letter table (isalpha and the script of the name) and decide's categories it reads
/// (Nd, Cc, Cf) are Python's.
#[test]
fn unicode_tables_are_pythons() {
    let t = load("gate_unicode.json");
    let scripts: Vec<String> = strs(&t["scripts"]);
    assert_eq!(scripts, g::KNOWN_SCRIPTS);
    let mut want: BTreeMap<u32, Option<String>> = BTreeMap::new();
    for r in t["alpha"].as_array().unwrap() {
        let tag = r[2].as_u64().unwrap() as usize;
        for cp in r[0].as_u64().unwrap()..=r[1].as_u64().unwrap() {
            want.insert(
                cp as u32,
                Some(if tag == 0 {
                    String::new()
                } else {
                    scripts[tag - 1].clone()
                }),
            );
        }
    }
    let in_ranges = |key: &str, cp: u32| {
        t[key]
            .as_array()
            .unwrap()
            .iter()
            .any(|r| (r[0].as_u64().unwrap() as u32..=r[1].as_u64().unwrap() as u32).contains(&cp))
    };
    let mut diffs = vec![];
    for cp in 0..=0x10FFFFu32 {
        let Some(c) = char::from_u32(cp) else { continue };
        let got = letter_script(c).map(str::to_string);
        let w = want.get(&cp).cloned().flatten();
        if got != w {
            diffs.push(format!("letter_script U+{cp:04X}: {got:?}, Python {w:?}"));
        }
        if cp % 7 == 0 || cp < 0x3000 {
            for (key, cat) in [("digit", "Nd"), ("cc", "Cc"), ("cf", "Cf")] {
                if (category(c) == cat) != in_ranges(key, cp) {
                    diffs.push(format!("category U+{cp:04X} {cat}"));
                }
            }
        }
    }
    report("gate_unicode.json", 0x110000, &diffs);
}

/// The pattern texts are Python's own: DENY_TEXT and WINDOWS_DENY_TEXT as starling_gate keeps them, SENSITIVE_FIELD as
/// written, and the two the Rust port spells differently only where the engine needs it (`_BREAKS` as the characters
/// themselves; `(?<!\S)` as `(?<![^\s])`).
#[test]
fn pattern_texts_are_pythons() {
    let p = &gate_sweeps()["patterns"];
    assert_eq!(p["DENY_TEXT"], g::DENY_TEXT);
    assert_eq!(p["WINDOWS_DENY_TEXT"], g::WINDOWS_DENY_TEXT);
    assert_eq!(p["SENSITIVE_FIELD"], g::SENSITIVE_FIELD_PATTERN);
    let py_breaks = p["_BREAKS"].as_str().unwrap();
    let raw_breaks = py_breaks.replace('\\', "");
    let agent = p["_STARLING_AGENT"].as_str().unwrap().replace(py_breaks, &raw_breaks);
    assert_eq!(agent, *g::STARLING_AGENT_PATTERN);
    let checks = p["_CHECKS_OFF"].as_str().unwrap().replace(r"(?<!\S)", r"(?<![^\s])");
    assert_eq!(checks, g::CHECKS_OFF_PATTERN);
}
