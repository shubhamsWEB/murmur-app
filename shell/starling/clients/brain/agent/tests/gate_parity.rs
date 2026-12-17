//! starling_gate's parity fixture (shell/starling/clients/brain/gate/tests/fixtures/gate_cases.json, Starling @
//! e369e3e, MIT: the Python gate's rule verdicts over every input its test suite gave the rule layer and sweeps of
//! key combinations) through this crate's whole SafetyGate (src/safety/gate.rs). starling_gate leaves out the
//! typed-Starling-agent rule (its tests/pending_rust.json lists those cases as "Python stricter, #298"); the gate
//! here has it, so every rule case must match the Python exactly, the pending ones included. The deny texts, fuzz
//! and code-point sweeps of the same fixture are starling_gate's own parity test (this gate re-exports its deny
//! rules).

mod gate_support;

use std::path::PathBuf;

use starling_brain::safety::gate::Verdict;
use gate_support::*;
use serde_json::{Value, json};

fn cases() -> Value {
    let p = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../gate/tests/fixtures/gate_cases.json");
    let p = if p.exists() { p } else { fixture_path("gate_cases.json") };
    serde_json::from_str(&std::fs::read_to_string(p).unwrap()).unwrap()
}

/// The fixture's command (verb, text, keys, key, modifier) as a parsed line's args.
fn case_command(c: &Value) -> starling_brain::commands::Command {
    let mut args = serde_json::Map::new();
    for k in ["text", "keys", "key", "modifier"] {
        if let Some(v) = c.get(k) {
            args.insert(k.into(), v.clone());
        }
    }
    cmd(
        c["verb"].as_str().unwrap(),
        Value::Object(args),
        c["verb"].as_str().unwrap(),
    )
}

const OFF_REASON: &str = "risk 0.90 >= 0.5";

#[test]
fn every_rule_case_of_starling_gates_fixture_matches_python_through_the_whole_gate() {
    let f = cases();
    let all = f["cases"].as_array().unwrap();
    let mut diffs = vec![];
    let mut agent_cases = 0;
    for c in all {
        let platform = c["p"].as_str().unwrap();
        let command = case_command(&c["c"]);
        let gheld = c.get("g").cloned().unwrap_or(json!([]));
        let held = strs(&c.get("h").cloned().unwrap_or(json!([])));
        let g = gate(&json!({"platform": platform, "held": gheld}), None, None);
        let got = g
            .rule_check(&command, &held)
            .map_or(Value::Null, |v| json!([v.action, v.reason]));
        if got != c["v"] {
            diffs.push(format!("rule_check {}: {got}, Python {}", c, c["v"]));
        }
        if got.to_string().contains("Starling agent") {
            agent_cases += 1;
        }
        if g.needs_risk_check(&command, &held) != (c["r"] == 1) {
            diffs.push(format!("needs_risk_check mutating {c}"));
        }
        let off = gate(&json!({"platform": platform, "held": gheld, "mode": "off"}), None, None);
        if off.needs_risk_check(&command, &held) != (c["o"] == 1) {
            diffs.push(format!("needs_risk_check off {c}"));
        }
        // With confirmations off a confirm runs unless the line quits or closes; the keys held by earlier lines
        // count as held now (`closes` reads the gate's held keys).
        let mut all_held = strs(&gheld);
        all_held.extend(held.iter().cloned());
        let quiet = gate(
            &json!({"platform": platform, "held": all_held, "confirmations": false}),
            None,
            None,
        );
        let v = quiet.ordered_verdict(&command, Verdict::full("confirm", OFF_REASON, Some(0.9), None, "x"));
        let want = match c.get("x").and_then(Value::as_str) {
            Some(reason) => ("confirm".to_string(), reason.to_string()),
            None => ("allow".to_string(), format!("{OFF_REASON} (confirmations off)")),
        };
        if (v.action.clone(), v.reason.clone()) != want {
            diffs.push(format!(
                "confirmations off {c}: ({}, {}), Python {want:?}",
                v.action, v.reason
            ));
        }
    }
    eprintln!("typed-Starling-agent verdicts among them: {agent_cases}");
    assert!(agent_cases >= 45, "the #298 cases are in the fixture: {agent_cases}");
    report("gate_cases.json rule cases through SafetyGate", all.len(), &diffs);
}
