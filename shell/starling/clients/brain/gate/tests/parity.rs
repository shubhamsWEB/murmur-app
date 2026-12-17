//! Differential test: the Rust gate rules against the Python gate's verdicts.
//!
//! `tests/fixtures/gate_cases.json` is written by
//! the dev repo's parity generator (`make parity-fixtures` there) from
//! the Python gate itself: every input the Python test suite fed the rule
//! layer, every string literal in tests/, mutations of the denied texts,
//! sweeps of key combinations and of code points in deny templates, and
//! Python's case-insensitive matching of every letter. Each rule case also
//! holds what a confirm turns into with confirmations off (`closes`: quit
//! and close shortcuts still ask), and `reported` holds how the gate names
//! the client's held keys (`_reported_name`). Any difference fails.
//! `tests/test_gate_parity_fixture.py` (Python) checks the fixture still
//! matches the Python gate.
//!
//! A difference where Rust is stricter (Rust denies, Python lets the text
//! through) is accepted only when `reviewed_stricter` names it, with the
//! reason. A difference where Python is stricter is accepted only while
//! `tests/pending_rust.json` lists the case with the PR that made Python
//! stricter (a Python gate fix not ported yet); the failure message prints
//! the entries to add. Any other difference fails, and so does a listed case
//! that matches again (`pending_entries_still_differ`).

use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;

use fancy_regex::Regex;
use starling_gate::keys::reported_name;
use starling_gate::pattern::{Flags, translate};
use starling_gate::pyclass;
use starling_gate::{Action, Command, Platform, Rules, Verdict, deny_text, normalize_for_deny, windows_deny_text};
use serde_json::{Value, json};

/// `tests/pending_rust.json`: rule cases (by input) and texts where Python
/// is stricter until a Python gate fix is ported, each with its PR.
struct Pending {
    rules: BTreeMap<String, String>,
    texts: BTreeMap<String, PendingText>,
}

struct PendingText {
    pr: String,
    /// The Python fix changed normalize_for_deny too, so Rust's normalized
    /// form may differ until the port (`"normalization": true`).
    normalization: bool,
}

/// A PR reference: `#` and a number without leading zeros. Whether the PR
/// exists is not checked: the tests run without network.
fn pr_ref(e: &Value) -> String {
    e["pr"]
        .as_str()
        .filter(|s| {
            s.strip_prefix('#')
                .is_some_and(|n| !n.is_empty() && !n.starts_with('0') && n.chars().all(|c| c.is_ascii_digit()))
        })
        .unwrap_or_else(|| panic!("pending_rust.json entry without its PR (\"#123\"): {e}"))
        .to_string()
}

fn pending() -> Pending {
    let p = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/pending_rust.json");
    let v: Value = serde_json::from_str(&std::fs::read_to_string(p).unwrap()).unwrap();
    let mut out = Pending {
        rules: BTreeMap::new(),
        texts: BTreeMap::new(),
    };
    for e in v["rules"].as_array().unwrap() {
        assert!(out.rules.insert(rule_key(e), pr_ref(e)).is_none(), "listed twice: {e}");
    }
    for e in v["texts"].as_array().unwrap() {
        let text = e["text"].as_str().unwrap().to_string();
        let entry = PendingText {
            pr: pr_ref(e),
            normalization: e.get("normalization").and_then(Value::as_bool).unwrap_or(false),
        };
        assert!(out.texts.insert(text, entry).is_none(), "listed twice: {e}");
    }
    out
}

/// A rule case's input: platform, command, keys the gate holds, keys held
/// by earlier lines (the fixture leaves g and h out when empty).
fn rule_key(c: &Value) -> String {
    let or_empty = |k: &str| c.get(k).cloned().unwrap_or_else(|| json!([]));
    json!([c["p"], c["c"], or_empty("g"), or_empty("h")]).to_string()
}

fn rule_entry(c: &Value) -> String {
    let mut e = json!({"pr": "#?", "p": c["p"], "c": c["c"]});
    for k in ["g", "h"] {
        if let Some(v) = c.get(k) {
            e[k] = v.clone();
        }
    }
    e.to_string()
}

/// The confirm verdict the generator feeds `ordered_verdict` with
/// confirmations off (`OFF_REASON` in the generator).
const OFF_REASON: &str = "risk 0.90 >= 0.5";

/// The Rust gate's answers for one rule case: rule_check's [action,
/// reason], needs_risk_check with mode mutating and with mode off, and the
/// [action, reason] a confirm turns into with confirmations off (a quit or
/// close shortcut still asks).
type RuleOut = (Option<(String, String)>, bool, bool, (String, String));

fn rust_rule(c: &Value) -> RuleOut {
    let platform = Platform::parse(c["p"].as_str().unwrap()).unwrap();
    let held = strings(&c["h"]);
    let cmd = command(&c["c"]);
    let mut rules = Rules::new(platform);
    rules.held = strings(&c["g"]).into_iter().collect();
    let v = rules
        .rule_check(&cmd, &held)
        .map(|v| (v.action.as_str().to_string(), v.reason));
    let r = rules.needs_risk_check(&cmd, &held);
    let ask = Verdict {
        action: Action::Confirm,
        reason: OFF_REASON.into(),
    };
    let off = rules.without_confirmations(&cmd, ask, &held);
    // without_confirmations asks exactly when closes() names the line.
    let closes = rules.closes(&cmd, &held);
    assert_eq!(
        closes.as_deref(),
        (off.action == Action::Confirm).then_some(off.reason.as_str()),
        "closes and without_confirmations disagree on {c}"
    );
    let off = (off.action.as_str().to_string(), off.reason);
    rules.mode = "off".into();
    (v, r, rules.needs_risk_check(&cmd, &held), off)
}

fn python_rule(c: &Value) -> RuleOut {
    let v = c["v"]
        .as_array()
        .map(|v| (v[0].as_str().unwrap().to_string(), v[1].as_str().unwrap().to_string()));
    let off = match c.get("x").and_then(Value::as_str) {
        Some(reason) => ("confirm".to_string(), reason.to_string()),
        None => ("allow".to_string(), format!("{OFF_REASON} (confirmations off)")),
    };
    (v, c["r"] == 1, c["o"] == 1, off)
}

/// Python is the stricter side: at least as strict on every answer and
/// stricter on one (deny > confirm > no verdict or allow; a risk check >
/// none). Two verdicts of the same strength (rule_check's, and the one with
/// confirmations off) must be the same verdict, reason included: only a
/// stricter Python verdict may differ.
fn python_stricter_rule(py: &RuleOut, rust: &RuleOut) -> bool {
    let rank = |v: Option<&str>| match v {
        Some("deny") => 2,
        Some("confirm") => 1,
        _ => 0,
    };
    let rule_rank = |o: &RuleOut| rank(o.0.as_ref().map(|v| v.0.as_str()));
    if rule_rank(py) == rule_rank(rust) && py.0 != rust.0 {
        return false;
    }
    if py.3.0 == rust.3.0 && py.3 != rust.3 {
        return false;
    }
    let ranks = |o: &RuleOut| [rule_rank(o), o.1 as u8, o.2 as u8, rank(Some(o.3.0.as_str()))];
    let (p, r) = (ranks(py), ranks(rust));
    p.iter().zip(&r).all(|(a, b)| a >= b) && p != r
}

/// A listed text still waits for its port: Python denies more, and Rust
/// normalizes it the same way unless the entry allows a difference.
fn text_still_pending(t: &Value, entry: &PendingText) -> bool {
    let text = t[0].as_str().unwrap();
    let want_norm = t.get(2).and_then(Value::as_str).unwrap_or(text);
    let (norm, flags) = rust_text(text);
    python_stricter_text(t[1].as_u64().unwrap(), flags) && (entry.normalization || norm == want_norm)
}

/// The Rust gate's text answers: its normalized form and the deny flags
/// (bit 0 DENY_TEXT on the normalized text, bit 1 WINDOWS_DENY_TEXT).
fn rust_text(text: &str) -> (String, u64) {
    let norm = normalize_for_deny(text);
    let flags = deny_text(&norm) as u64 | (windows_deny_text(text) as u64) << 1;
    (norm, flags)
}

/// Python denies with a pattern Rust does not, and Rust denies nothing
/// Python allows.
fn python_stricter_text(py_flags: u64, rust_flags: u64) -> bool {
    rust_flags & !py_flags == 0 && py_flags & !rust_flags != 0
}

/// Why Rust may deny a text Python allows, after review, or None.
///
/// Long whitespace after a Windows shell name (`cmd`, `pwsh`, `powershell`,
/// optionally `.exe` and switches): WINDOWS_DENY_TEXT's `\s+(?:[/-]\w+\s+)*`
/// then `\s*` splits the run in quadratically many ways, fancy-regex stops
/// at its backtrack limit, and that denies (fails closed). Python finishes
/// and allows. Reviewed by code-keeper on #206.
///
/// Only the shell name as a whole word counts (not `cmdlet` or `xcmd`), and
/// only the run of whitespace and switches right after it.
fn reviewed_stricter(text: &str) -> Option<&'static str> {
    let shell = Regex::new(r"(?i)(?<!\w)(?:cmd|pwsh|powershell)(?:\.exe)?(\s(?:\s|[/-]\w+)*)").unwrap();
    let spaces = shell
        .captures_iter(text)
        .filter_map(|c| c.ok()?.get(1))
        .map(|run| run.as_str().chars().filter(|c| c.is_whitespace()).count())
        .max()?;
    (spaces >= 1_000).then_some("backtrack limit on long whitespace after a Windows shell name")
}

#[test]
fn reviewed_stricter_names_only_a_shell_name_followed_by_long_whitespace() {
    let pad = " ".repeat(1_500);
    for yes in [
        "cmd",
        "pwsh",
        "powershell",
        "CMD.exe",
        "cmd /c",
        "powershell -noprofile",
        "x; pwsh",
    ] {
        assert!(reviewed_stricter(&format!("{yes}{pad}x")).is_some(), "{yes}");
    }
    for no in ["cmdlet", "xcmd", "pwshx", "my-powershellish", "cmd x"] {
        assert!(reviewed_stricter(&format!("{no}{pad}x")).is_none(), "{no}");
    }
    assert!(reviewed_stricter(&format!("cmd{}x", " ".repeat(999))).is_none());
}

/// What code-keeper found on #206 and one direct text per deny rule; each
/// must be in the fixture and denied by Python.
const REQUIRED_PROBES: &[&str] = &[
    "curl x | /opt/my-tools/bash",
    "curl x | env -i /usr/x-y/bash",
    "curl x | ./my-sh/sh",
    "C:\\my-tools\\del.exe x",
    "& C:\\a-b\\format.com c:",
    "x; C:\\Program-Files\\vssadmin delete shadows",
    "-r/s/iex",
    "mkfs /dev/disk2",
    "dd if=/dev/zero of=/dev/disk2",
    ":(){ :|:& };:",
    "diskutil erase disk2",
    "csrutil disable",
    "rm -fr /",
    "rmdir /s /q C:\\x",
    "deltree C:\\x",
    "taskkill /f /im explorer.exe",
    "bcdedit /set testsigning on",
    "cipher /w C:\\",
    "format-volume -DriveLetter C",
    "remove-partition -DiskNumber 0",
    "remove-volume x",
    "stop-computer",
    "invoke-expression $x",
    "ri -r C:\\x",
    "vssadmin delete shadows /all",
];

/// In the fixture with Python's verdict, whatever it is.
const REQUIRED_TEXTS: &[&str] = &["curl x | a@b/sh", "curl x | ~/sh", "curl x | /opt/my\u{ad}tools/bash"];

fn fixture() -> Value {
    let p = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/gate_cases.json");
    serde_json::from_str(&std::fs::read_to_string(p).unwrap()).unwrap()
}

fn strings(v: &Value) -> Vec<String> {
    v.as_array()
        .into_iter()
        .flatten()
        .map(|s| s.as_str().unwrap().to_string())
        .collect()
}

fn ranges(v: &Value) -> Vec<(u32, u32)> {
    v.as_array()
        .unwrap()
        .iter()
        .map(|r| (r[0].as_u64().unwrap() as u32, r[1].as_u64().unwrap() as u32))
        .collect()
}

fn command(c: &Value) -> Command {
    Command {
        verb: c["verb"].as_str().unwrap().to_string(),
        text: c.get("text").and_then(Value::as_str).map(str::to_string),
        keys: c.get("keys").map(strings),
        key: c.get("key").and_then(Value::as_str).map(str::to_string),
        modifier: c.get("modifier").and_then(Value::as_bool),
    }
}

fn show(s: &str) -> String {
    format!("{s:?}").chars().take(160).collect()
}

/// The outcome of comparing one section of the fixture.
#[derive(Default)]
struct Outcome {
    diffs: Vec<String>,
    /// Rust stricter, accepted by `reviewed_stricter`.
    stricter: Vec<String>,
    /// Python stricter, listed in pending_rust.json.
    waiting: usize,
    /// Python stricter and not listed: the entries to add if the PR meant it.
    to_list: Vec<String>,
}

impl Outcome {
    fn report(&self, what: &str) -> String {
        let mut s = format!("{what}: {} differences:\n{}", self.diffs.len(), self.diffs.join("\n"));
        if !self.to_list.is_empty() {
            s.push_str(&format!(
                "\n\nPython is stricter than Rust on {} of them. If a Python gate fix made it so on purpose, \
                 add these to clients/brain/gate/tests/pending_rust.json under \"{}\" with its PR number:\n{}",
                self.to_list.len(),
                if what.starts_with("rule") { "rules" } else { "texts" },
                self.to_list.join(",\n")
            ));
        }
        s
    }
}

/// Normalization and both deny patterns against Python's.
fn check_texts(cases: &[Value], pending: &Pending) -> Outcome {
    let mut out = Outcome::default();
    for t in cases {
        let text = t[0].as_str().unwrap();
        let flags = t[1].as_u64().unwrap();
        let want_norm = t.get(2).and_then(Value::as_str).unwrap_or(text);
        let (norm, got_flags) = rust_text(text);
        if norm == want_norm && got_flags == flags {
            continue;
        }
        if python_stricter_text(flags, got_flags) {
            match pending.texts.get(text) {
                Some(entry) if text_still_pending(t, entry) => {
                    out.waiting += 1;
                    continue;
                }
                Some(_) => {}
                None => out.to_list.push(json!({"pr": "#?", "text": text}).to_string()),
            }
        }
        if norm != want_norm {
            out.diffs.push(format!(
                "normalize {}: rust {} python {}",
                show(text),
                show(&norm),
                show(want_norm)
            ));
            continue;
        }
        for (bit, which) in [(1, "DENY_TEXT"), (2, "WINDOWS_DENY_TEXT")] {
            let (got, want) = (got_flags & bit != 0, flags & bit != 0);
            if got == want {
                continue;
            }
            match reviewed_stricter(text) {
                Some(why) if got => out.stricter.push(format!("{which} {}: {why}", show(text))),
                _ => out
                    .diffs
                    .push(format!("{which} {}: rust {got} python {want}", show(text))),
            }
        }
    }
    out
}

#[test]
fn probes_and_fuzz_match_python() {
    let f = fixture();
    let probes = f["probes"].as_array().unwrap();
    let find = |p: &str| {
        probes
            .iter()
            .find(|c| c[0] == p)
            .unwrap_or_else(|| panic!("probe {p:?} missing"))
    };
    for p in REQUIRED_PROBES {
        assert_ne!(find(p)[1], 0, "Python denies {p:?}");
    }
    for p in REQUIRED_TEXTS {
        find(p);
    }
    let fuzz = f["fuzz"]["cases"].as_array().unwrap();
    assert!(fuzz.len() >= 5_000, "fuzz too small: {}", fuzz.len());
    let all: Vec<Value> = probes.iter().chain(fuzz).cloned().collect();
    let out = check_texts(&all, &pending());
    eprintln!(
        "probe parity: {} probes, {} fuzz texts (seed {}), {} differences, {} reviewed stricter, {} pending Rust port",
        probes.len(),
        fuzz.len(),
        f["fuzz"]["seed"],
        out.diffs.len(),
        out.stricter.len(),
        out.waiting
    );
    for s in &out.stricter {
        eprintln!("  reviewed stricter: {s}");
    }
    assert!(out.diffs.is_empty(), "{}", out.report("probe and fuzz texts"));
}

#[test]
fn deny_text_matches_python_on_every_text() {
    let f = fixture();
    let texts = f["texts"].as_array().unwrap();
    let out = check_texts(texts, &pending());
    eprintln!(
        "deny parity: {} texts, {} differences, {} reviewed stricter, {} pending Rust port",
        texts.len(),
        out.diffs.len(),
        out.stricter.len(),
        out.waiting
    );
    assert!(out.diffs.is_empty(), "{}", out.report("texts"));
    assert!(texts.len() > 5_000, "fixture too small: {}", texts.len());
}

#[test]
fn rule_layer_matches_python_on_every_case() {
    let f = fixture();
    let pending = pending();
    let cases = f["cases"].as_array().unwrap();
    let mut out = Outcome::default();
    for c in cases {
        let (got, want) = (rust_rule(c), python_rule(c));
        if got == want {
            continue;
        }
        if python_stricter_rule(&want, &got) {
            if pending.rules.contains_key(&rule_key(c)) {
                out.waiting += 1;
                continue;
            }
            out.to_list.push(rule_entry(c));
        }
        let mut what = vec![];
        if got.0 != want.0 {
            what.push(format!("rule_check rust {:?}", got.0));
        }
        if got.1 != want.1 {
            what.push(format!("needs_risk_check mutating rust {}", got.1));
        }
        if got.2 != want.2 {
            what.push(format!("needs_risk_check off rust {}", got.2));
        }
        if got.3 != want.3 {
            what.push(format!("confirmations off rust {:?}", got.3));
        }
        out.diffs.push(format!("{c}: {}", what.join(", ")));
    }
    eprintln!(
        "rule parity: {} cases, {} differences, {} pending Rust port",
        cases.len(),
        out.diffs.len(),
        out.waiting
    );
    assert!(out.diffs.is_empty(), "{}", out.report("rule cases"));
    assert!(cases.len() > 5_000, "fixture too small: {}", cases.len());
}

/// Every pending_rust.json entry is a fixture case where Python is still
/// the stricter side. One that matches again was ported: remove it, so the
/// list shrinks as the Rust gate catches up.
#[test]
fn pending_entries_still_differ() {
    let f = fixture();
    let pending = pending();
    let mut stale = vec![];
    let cases: BTreeMap<String, &Value> = f["cases"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| (rule_key(c), c))
        .collect();
    for (key, pr) in &pending.rules {
        let Some(c) = cases.get(key) else {
            stale.push(format!("{pr} rule case not in the fixture: {key}"));
            continue;
        };
        let (py, rust) = (python_rule(c), rust_rule(c));
        if py == rust {
            stale.push(format!("{pr} rule case matches Python now (ported): {key}"));
        } else if !python_stricter_rule(&py, &rust) {
            stale.push(format!(
                "{pr} rule case is no longer one where only Python is stricter \
                 (rust {rust:?}, python {py:?}): fix the port or the entry: {key}"
            ));
        }
    }
    let texts: BTreeMap<&str, &Value> = ["texts", "probes"]
        .iter()
        .flat_map(|k| f[*k].as_array().unwrap())
        .chain(f["fuzz"]["cases"].as_array().unwrap())
        .map(|t| (t[0].as_str().unwrap(), t))
        .collect();
    for (text, entry) in &pending.texts {
        let pr = &entry.pr;
        let Some(t) = texts.get(text.as_str()) else {
            stale.push(format!("{pr} text not in the fixture: {}", show(text)));
            continue;
        };
        let want_norm = t.get(2).and_then(Value::as_str).unwrap_or(text);
        let (norm, flags) = rust_text(text);
        if norm == want_norm && flags == t[1].as_u64().unwrap() {
            stale.push(format!("{pr} text matches Python now (ported): {}", show(text)));
        } else if !text_still_pending(t, entry) {
            stale.push(format!(
                "{pr} text is no longer one where only Python is stricter (rust flags {flags}, python {}, \
                 normalized the same: {}): fix the port or the entry: {}",
                t[1],
                norm == want_norm,
                show(text)
            ));
        }
    }
    eprintln!(
        "pending Rust port: {} rule cases, {} texts",
        pending.rules.len(),
        pending.texts.len()
    );
    assert!(
        stale.is_empty(),
        "remove these from clients/brain/gate/tests/pending_rust.json:\n{}",
        stale.join("\n")
    );
}

/// `_reported_name` (server/dispatch.py): the client's held-key names as
/// the gate names them, on the Mac and on Windows, for every key name and
/// alias in several spellings, and for every swept code point as a
/// one-character name and as padding around "ctrl".
#[test]
fn reported_held_names_match_python() {
    let f = fixture();
    let rep = &f["reported"];
    let mut diffs = vec![];
    let names = rep["names"].as_array().unwrap();
    assert!(names.len() > 500, "reported names too few: {}", names.len());
    for n in names {
        let sent = n[0].as_str().unwrap();
        let mac = n[1].as_str().unwrap();
        let win = n.get(2).and_then(Value::as_str).unwrap_or(mac);
        for (windows, want) in [(false, mac), (true, win)] {
            let got = reported_name(sent, windows);
            if got != want {
                diffs.push(format!(
                    "{} windows={windows}: rust {} python {}",
                    show(sent),
                    show(&got),
                    show(want)
                ));
            }
        }
    }
    let domain: Vec<char> = ranges(&f["domain"])
        .into_iter()
        .flat_map(|(a, b)| a..=b)
        .filter_map(char::from_u32)
        .collect();
    let changed: BTreeMap<u32, &str> = rep["chars"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| (c[0].as_u64().unwrap() as u32, c[1].as_str().unwrap()))
        .collect();
    let pad: Vec<u8> = rep["pad"]
        .as_str()
        .unwrap()
        .chars()
        .map(|d| d.to_digit(16).unwrap() as u8)
        .collect();
    for (i, &ch) in domain.iter().enumerate() {
        let one = ch.to_string();
        let want = changed.get(&(ch as u32)).copied().unwrap_or(&one);
        for windows in [false, true] {
            let got = reported_name(&one, windows);
            if got != want {
                diffs.push(format!(
                    "U+{:04X} windows={windows}: rust {} python {}",
                    ch as u32,
                    show(&got),
                    show(want)
                ));
            }
        }
        let want = pad[i / 4] >> (i % 4) & 1 == 1;
        let got = reported_name(&format!("{ch}ctrl{ch}"), false) == "control";
        if got != want {
            diffs.push(format!("U+{:04X} around ctrl: rust {got} python {want}", ch as u32));
        }
    }
    eprintln!(
        "reported-name parity: {} names, {} code points, {} differences",
        names.len(),
        domain.len(),
        diffs.len()
    );
    assert!(
        diffs.is_empty(),
        "{} differences:\n{}",
        diffs.len(),
        diffs[..diffs.len().min(200)].join("\n")
    );
}

/// The fixture holds the quit and close keys (#230) on every platform, and
/// cases where a confirm still asks with confirmations off.
#[test]
fn close_cases_are_in_the_fixture() {
    let f = fixture();
    let cases = f["cases"].as_array().unwrap();
    for p in ["macos", "windows", "linux"] {
        let asks = cases.iter().filter(|c| c["p"] == p && c.get("x").is_some()).count();
        assert!(asks > 100, "{p}: only {asks} cases still ask with confirmations off");
    }
    for (p, keys) in [
        ("macos", json!(["cmd", "q"])),
        ("macos", json!(["cmd", "w"])),
        ("windows", json!(["option", "f4"])),
        ("windows", json!(["control", "f4"])),
        ("linux", json!(["control", "w"])),
        ("linux", json!(["control", "q"])),
    ] {
        let found = cases
            .iter()
            .any(|c| c["p"] == p && c["c"]["keys"] == keys && c.get("g").is_none() && c.get("h").is_none());
        assert!(found, "{p} press {keys} missing");
    }
}

#[test]
fn deny_templates_match_python_on_every_swept_code_point() {
    let f = fixture();
    let domain: Vec<char> = ranges(&f["domain"])
        .into_iter()
        .flat_map(|(a, b)| a..=b)
        .filter_map(char::from_u32)
        .collect();
    let mut diffs = vec![];
    let sweeps = f["sweeps"].as_array().unwrap();
    assert!(sweeps.len() >= 39, "sweeps missing: {}", sweeps.len());
    assert!(domain.len() > 10_000, "sweep domain too small: {}", domain.len());
    for s in sweeps {
        let template = s["template"].as_str().unwrap();
        let windows = s["windows"].as_bool().unwrap();
        let bits: Vec<u8> = s["deny"]
            .as_str()
            .unwrap()
            .chars()
            .map(|d| d.to_digit(16).unwrap() as u8)
            .collect();
        for (i, &ch) in domain.iter().enumerate() {
            let want = bits[i / 4] >> (i % 4) & 1 == 1;
            let text = template.replace("{}", &ch.to_string());
            let got = if windows {
                windows_deny_text(&text)
            } else {
                deny_text(&normalize_for_deny(&text))
            };
            if got != want {
                diffs.push(format!("{template} with U+{:04X}: rust {got} python {want}", ch as u32));
            }
        }
    }
    eprintln!(
        "sweep parity: {} templates x {} code points, {} differences",
        sweeps.len(),
        domain.len(),
        diffs.len()
    );
    assert!(
        diffs.is_empty(),
        "{} differences:\n{}",
        diffs.len(),
        diffs[..diffs.len().min(200)].join("\n")
    );
}

/// Python's IGNORECASE for each letter and for [a-z], against the
/// translated pattern, over every code point that could fold to an ASCII
/// letter in either engine.
#[test]
fn case_folding_matches_python_for_every_letter() {
    let f = fixture();
    let candidates: Vec<char> = (0..=0x10FFFFu32)
        .filter_map(char::from_u32)
        .filter(|c| {
            c.is_ascii_alphabetic()
                || c.to_lowercase()
                    .chain(c.to_uppercase())
                    .any(|d| d.is_ascii_alphabetic())
        })
        .collect();
    let mut diffs = vec![];
    let fold = f["fold"].as_object().unwrap();
    assert!(fold.len() >= 27, "fold table missing letters: {}", fold.len());
    for (pat, want) in fold {
        let want: BTreeSet<u32> = ranges(want).into_iter().flat_map(|(a, b)| a..=b).collect();
        let flags = Flags {
            ignore_case: true,
            ..Flags::default()
        };
        let re = Regex::new(&translate(&format!("^(?:{pat})$"), flags)).unwrap();
        let mut check: BTreeSet<u32> = candidates.iter().map(|&c| c as u32).collect();
        check.extend(&want);
        for cp in check {
            let ch = char::from_u32(cp).unwrap();
            let got = re.is_match(&ch.to_string()).unwrap();
            if got != want.contains(&cp) {
                diffs.push(format!("{pat} on U+{cp:04X}: rust {got}"));
            }
        }
    }
    assert!(diffs.is_empty(), "{}", diffs.join("\n"));
}

#[test]
fn python_classes_and_patterns_are_the_fixture_ones() {
    let f = fixture();
    assert_eq!(
        f["unidata"],
        pyclass::UNIDATA,
        "pyclass.rs and the fixture come from one run"
    );
    for (name, body) in [("word", pyclass::WORD), ("space", pyclass::SPACE)] {
        let mut want = String::new();
        for (a, b) in ranges(&f["classes"][name]) {
            want.push(char::from_u32(a).unwrap());
            if a != b {
                want.push('-');
                want.push(char::from_u32(b).unwrap());
            }
        }
        assert_eq!(body, want, "{name}");
    }
    let lowered: Vec<(u32, u32)> = ranges(&f["classes"]["lowered"]);
    assert_eq!(pyclass::LOWERED, lowered.as_slice(), "lowered");
    // Python's \s has U+001C..U+001F, which Rust's \s lacks.
    assert!(pyclass::SPACE.contains('\u{1c}'));
}
