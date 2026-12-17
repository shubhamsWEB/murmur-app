//! cli.rs held to tests/fixtures/cli.json (docs/starling-port/recorders/cli.py): what starting a brain for the app
//! does before it listens.

use starling_brain::cli;
use starling_brain::config::{Config, Env};
use serde_json::{Value, json};

fn fixture() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/cli.json");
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

fn config(fields: &Value) -> Config {
    let mut cfg = Config::default();
    for (k, v) in fields.as_object().unwrap() {
        match k.as_str() {
            "provider" => cfg.provider = v.as_str().unwrap().into(),
            "decider" => cfg.decider = v.as_str().unwrap().into(),
            "stt" => cfg.stt = v.as_str().unwrap().into(),
            "stt_language" => cfg.stt_language = v.as_str().unwrap().into(),
            "dexter_url" => cfg.dexter_url = v.as_str().unwrap().into(),
            "dexter_allow_cleartext" => cfg.dexter_allow_cleartext = v.as_bool().unwrap(),
            other => panic!("{other}"),
        }
    }
    cfg
}

fn outcome(r: Result<String, String>, kind: &str) -> Value {
    match r {
        Ok(v) => json!(v),
        Err(e) => json!({"error": kind, "message": e}),
    }
}

#[test]
fn key_envs_and_vendors() {
    let f = fixture();
    for c in f["apply_key_envs"].as_array().unwrap() {
        let pairs: Vec<String> = c[0]
            .as_array()
            .unwrap()
            .iter()
            .map(|p| p.as_str().unwrap().to_string())
            .collect();
        let mut cfg = Config::default();
        let got = match cli::apply_key_envs(&mut cfg, &pairs) {
            Ok(()) => json!(cfg.key_envs),
            Err(e) => json!({"exit": e}),
        };
        assert_eq!(got, c[1], "{c}");
    }
    for c in f["vendor_has_key"].as_array().unwrap() {
        let cfg = Config::default();
        assert_eq!(
            cli::vendor_has_key(&cfg, c[1].as_str().unwrap(), &env_of(&c[0])),
            c[2].as_bool().unwrap(),
            "{c}"
        );
    }
}

#[test]
fn serve_notes_adjust_the_config_and_say_so() {
    let f = fixture();
    for c in f["serve_notes"].as_array().unwrap() {
        let mut cfg = config(&c["fields"]);
        let notes = cli::serve_notes(&mut cfg, &env_of(&c["env"])).unwrap();
        assert_eq!(json!(notes), c["notes"], "{c}");
        assert_eq!(cfg.decider, c["decider"].as_str().unwrap(), "{c}");
        assert_eq!(cfg.stt, c["stt"].as_str().unwrap(), "{c}");
    }
}

#[test]
fn languages_loopback_urls_and_the_pointer_line() {
    let f = fixture();
    for c in f["language"].as_array().unwrap() {
        let code = c[0].as_str();
        match (cli::normalize_language(code), &c[1]) {
            (Ok(base), Value::String(want)) => {
                assert_eq!(&base, want, "{c}");
                assert_eq!(cli::language_name(code).unwrap(), c[2].as_str().unwrap(), "{c}");
            }
            (Err(e), want) => assert_eq!(e, want["message"].as_str().unwrap(), "{c}"),
            (got, _) => panic!("{c}: {got:?}"),
        }
    }
    for c in f["loopback_url"].as_array().unwrap() {
        assert_eq!(
            outcome(cli::loopback_url(c[0].as_str().unwrap()), "LocalURLError"),
            c[1],
            "{c}"
        );
    }
    for c in f["pointer_url"].as_array().unwrap() {
        let mut cfg = config(&c[1]);
        cfg.pointer = c[0].as_str().unwrap().into();
        let got = cli::pointer_note(&cfg).map(|n| {
            n.unwrap()
                .strip_prefix(&format!("pointer lane: {} at ", cfg.pointer))
                .unwrap()
                .strip_suffix(" (used only by clients with a target app)")
                .unwrap()
                .to_string()
        });
        assert_eq!(outcome(got, "PointerError"), c[2], "{c}");
    }
    let off = Config {
        pointer: " Off ".into(),
        ..Config::default()
    };
    assert_eq!(cli::pointer_note(&off), Ok(None));
}

#[test]
fn serve_options_make_the_config() {
    let args = cli::ServeArgs {
        provider: Some("fake:demo".into()),
        stt_language: Some("pt_BR".into()),
        runs_dir: Some("/tmp/runs".into()),
        exclude_app: vec!["com.example.secret".into()],
        key_env: vec!["openai=MY_KEY".into()],
        ..cli::ServeArgs::default()
    };
    let cfg = cli::config_from_args(&args, &Env::from_pairs(Vec::<(String, String)>::new()), &[]).unwrap();
    assert_eq!(cfg.provider, "fake:demo");
    assert_eq!(cfg.stt_language, "pt");
    assert!(cfg.log_sessions);
    assert!(cfg.exclude_bundle_ids.contains(&"com.example.secret".to_string()));
    assert_eq!(cfg.key_envs["openai"][0], "MY_KEY");
    let bad = cli::ServeArgs {
        stt_language: Some("english".into()),
        ..cli::ServeArgs::default()
    };
    assert!(cli::config_from_args(&bad, &Env::from_pairs(Vec::<(String, String)>::new()), &[]).is_err());
}
