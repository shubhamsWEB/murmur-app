//! redact.rs held to tests/fixtures/redact.json (foundations-swift's recorder of Starling's starling/redact.py,
//! docs/starling-port/recorders/redact.py), plus tests/test_redact.py's direct tests.

use starling_brain::config::Env;
use starling_brain::redact::{
    MARK, MAX_SCAN, configured_secrets_in, error_text_in, forget_remembered_envs, proxy_passwords_in, redact_in,
    redact_provider_text_in, remember_env, scrub_long_tokens,
};
use serde_json::{Value, json};
use std::sync::Mutex;

/// remember_env is process-wide: one test at a time touches it.
static REMEMBERED: Mutex<()> = Mutex::new(());

fn fixture() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/redact.json");
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

fn env_of(v: &Value) -> Env {
    Env::from_pairs(
        v.as_object()
            .unwrap()
            .iter()
            .map(|(k, v)| (k.clone(), v.as_str().unwrap().to_string())),
    )
}

fn refs(v: &[String]) -> Vec<&str> {
    v.iter().map(String::as_str).collect()
}

fn strs(v: &Value) -> Vec<String> {
    v.as_array()
        .unwrap()
        .iter()
        .map(|s| s.as_str().unwrap().to_string())
        .collect()
}

#[test]
fn every_recorded_case_matches() {
    let _g = REMEMBERED.lock().unwrap();
    let f = fixture();
    assert_eq!(f["mark"], json!(MARK));
    assert_eq!(f["max_scan"], json!(MAX_SCAN));
    let cases = f["cases"].as_array().unwrap();
    for (i, c) in cases.iter().enumerate() {
        forget_remembered_envs();
        for n in strs(&c["remember"]) {
            remember_env(&n);
        }
        let env = env_of(&c["env"]);
        let args = c["args"].as_array().unwrap();
        let text = || args[0].as_str().unwrap();
        let extra = || strs(&args[1]);
        let what = format!("case {i}: {} {:.120}", c["fn"], c["args"].to_string());
        match c["fn"].as_str().unwrap() {
            "redact" => {
                let ex = extra();
                assert_eq!(json!(redact_in(text(), &refs(&ex), &env)), c["out"], "{what}");
            }
            "scrub_long_tokens" => assert_eq!(json!(scrub_long_tokens(text())), c["out"], "{what}"),
            "redact_provider_text" => {
                let ex = extra();
                assert_eq!(
                    json!(redact_provider_text_in(text(), &refs(&ex), &env)),
                    c["out"],
                    "{what}"
                );
            }
            "configured_secrets" => {
                // Longest first; Python orders values of one length by its set, which is arbitrary.
                let got = configured_secrets_in(&env);
                let mut want = strs(&c["out"]);
                assert!(
                    got.windows(2).all(|w| w[0].chars().count() >= w[1].chars().count()),
                    "{what}"
                );
                let mut sorted = got.clone();
                sorted.sort();
                want.sort();
                assert_eq!(sorted, want, "{what}");
            }
            "proxy_passwords" => assert_eq!(json!(proxy_passwords_in(&env)), c["out"], "{what}"),
            other => panic!("{other}"),
        }
    }
    forget_remembered_envs();
    assert!(cases.len() > 300);
}

#[test]
fn error_text_matches() {
    let _g = REMEMBERED.lock().unwrap();
    forget_remembered_envs();
    for c in fixture()["error_text"].as_array().unwrap() {
        let got = error_text_in(
            c["name"].as_str().unwrap(),
            c["detail"].as_str().unwrap(),
            c["host"].as_str(),
            c["limit"].as_u64().unwrap() as usize,
            &env_of(&c["env"]),
        );
        assert_eq!(json!(got), c["out"], "{} {:?}", c["name"], c["detail"]);
    }
}

// ---- tests/test_redact.py (the parts that need no provider)

const MY_VALUE: &str = "plain-value-without-shape-42";

#[test]
fn test_redact_shapes_and_custom_key_env() {
    let _g = REMEMBERED.lock().unwrap();
    forget_remembered_envs();
    let env = Env::empty().with("MY_CLAUDE", MY_VALUE);
    let mut cfg = starling_brain::config::Config::default();
    cfg.set_key_env("anthropic", "MY_CLAUDE"); // --key-env anthropic=MY_CLAUDE
    let body = json!({"api_key": "ab".repeat(6), "note": format!("{MY_VALUE} sk-ant-api03-{}", "a".repeat(8))});
    let out = redact_in(&body.to_string(), &[], &env);
    assert!(!out.contains(&"ab".repeat(6)) && !out.contains(MY_VALUE) && !out.contains("sk-ant"));
    assert!(out.contains("\"note\""));
    // ordinary words and short values stay
    let plain = "model not found (404), retry later";
    assert_eq!(redact_in(plain, &[], &env), plain);
    assert_eq!(redact_in("Bearer", &[], &env), "Bearer");
    forget_remembered_envs();
}

#[test]
fn test_longest_extra_secret_wins_over_its_prefix() {
    let long = "secret1234567890";
    let out = redact_in(&format!("a {long} b"), &[&long[..9], long], &Env::empty());
    assert!(!out.contains(long) && !out.contains("4567890"));
    assert_eq!(out, format!("a {MARK} b"));
}

#[test]
fn test_authorization_schemes() {
    let token = "abcdef1234567890secret";
    for scheme in ["ApiKey", "Token", "OAuth", "Digest"] {
        let out = redact_in(
            &format!("upstream said Authorization: {scheme} {token} (401)"),
            &[],
            &Env::empty(),
        );
        assert!(
            !out.contains(token) && out.contains(&format!("{scheme} {MARK}")),
            "{out}"
        );
    }
    for scheme in ["CustomScheme", "Foo", "x"] {
        let out = redact_in(
            &format!("upstream said Authorization: {scheme} {token} (401)"),
            &[],
            &Env::empty(),
        );
        assert!(!out.contains(token) && out.contains(MARK), "{out}");
    }
}

#[test]
fn test_url_credentials_are_scrubbed_whatever_the_password_holds() {
    let pass = ["synthetic", "proxy", "pass"].join("-");
    for (text, kept) in [
        (
            format!("InvalidProxy: socks5h://user:ab/{pass}@127.0.0.1:9"),
            "socks5h://[redacted]@127.0.0.1:9".to_string(),
        ),
        (
            format!("cannot connect to http://u:p@ss/{pass}@proxy.example:3128 now"),
            "http://[redacted]@proxy.example:3128 now".to_string(),
        ),
        (
            "https://api.example/v1/models is fine".into(),
            "https://api.example/v1/models is fine".into(),
        ),
    ] {
        let out = redact_in(&text, &[], &Env::empty());
        assert!(out.contains(&kept) && !out.contains(&pass), "{out}");
    }
}

#[test]
fn test_proxy_passwords_in_use_are_scrubbed_anywhere() {
    let env = Env::empty().with("SOCKS_PROXY", "socks5://user:synthetic%2Fproxy-pass@127.0.0.1:9");
    let out = redact_in(
        "auth failed: synthetic/proxy-pass and synthetic%2Fproxy-pass",
        &[],
        &env,
    );
    assert!(!out.contains("proxy-pass") && out.matches(MARK).count() == 2, "{out}");
}

#[test]
fn test_redact_stays_fast_on_long_text_without_spaces() {
    // A provider can return a huge error body; the scrub must stay linear. The Python allows 0.2 s; an optimized
    // build takes about that on a busy machine, an unoptimized test build several times more. Linear is checked
    // by the growth from a quarter of the text to the whole.
    let limit = if cfg!(debug_assertions) { 20.0 } else { 1.0 };
    for unit in ["http://a/", "://", "a@", "http://u:p@h/"] {
        let time = |n: usize| {
            let text = unit.repeat(n / unit.len());
            let start = std::time::Instant::now();
            let out = redact_in(&text, &[], &Env::empty());
            assert!(out.len() <= text.len());
            start.elapsed().as_secs_f64()
        };
        let (quarter, whole) = (time(16_000), time(200_000));
        assert!(whole < limit, "{unit}: {whole} s");
        assert!(
            whole < quarter * 12.0 + 0.05,
            "{unit}: {quarter} s for 16 kB, {whole} s for 200 kB"
        );
    }
}

#[test]
fn test_redact_scans_only_the_first_64_kb() {
    let out = redact_in(&format!("{}tail", "x".repeat(MAX_SCAN)), &[], &Env::empty());
    assert!(out.len() == MAX_SCAN && !out.contains("tail"));
}

#[test]
fn test_vercel_key_shape_is_redacted() {
    assert_eq!(
        redact_in("bad key vck_AbCdEf0123456789xyz here", &[], &Env::empty()),
        "bad key [redacted] here"
    );
}

#[test]
fn test_error_text_names_the_host_and_hides_urls() {
    let env = Env::empty();
    assert_eq!(
        error_text_in(
            "ConnectError",
            "All connection attempts failed",
            Some("api.example.com"),
            300,
            &env
        ),
        "ConnectError: All connection attempts failed (api.example.com)"
    );
    assert_eq!(
        error_text_in("ReadTimeout", "", Some("api.example.com"), 300, &env),
        "ReadTimeout (api.example.com)"
    );
    let text = error_text_in(
        "RuntimeError",
        "failed for url 'https://user:pw@api.example.com/v1/x?key=abc'\nmore",
        None,
        300,
        &env,
    );
    assert_eq!(text, "RuntimeError: failed for url 'https://api.example.com/…' more");
    assert_eq!(
        error_text_in("ProviderError", "HTTP 500 from api.example.com", None, 300, &env),
        "HTTP 500 from api.example.com"
    );
}
