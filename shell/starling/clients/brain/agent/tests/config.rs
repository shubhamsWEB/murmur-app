//! config.rs held to tests/fixtures/config.json (foundations-swift's recorder of Starling's starling/config.py,
//! docs/starling-port/recorders/config.py), plus tests/test_config_validation.py, test_config_key_map_types.py,
//! test_storage_paths.py and test_http_client_loops.py's loopback test.
//!
//! The fixture's TOML texts are read by Python 3.13's tomllib (TOML 1.0, Python ints of any size); this port reads
//! them with the `toml` crate (TOML 1.1, 64-bit ints). Where those two libraries disagree the case is listed in
//! TOML_DIFFERENCES below and checked only for the part that does not depend on the library.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use starling_brain::config::{
    CWD_CONFIG_UNTRUSTED, Config, ConfigValue, DEFAULT_BASE_URLS, DEFAULT_KEY_ENVS, DEFAULT_MAX_TURNS, DRIVE_MAX_TURNS,
    Env, FIELDS, STARLING_ENVS, check_base_url_in, coerce, is_loopback, load_config_in, set_home_dir, set_warn_hook,
    split_spec, toml_loads, ws_proxy,
};
use starling_brain::telemetry::float_repr;
use serde_json::{Map, Value, json};

/// Config's home folder and warning hook are process-wide: one test at a time.
static GLOBALS: Mutex<()> = Mutex::new(());

fn fixture() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/config.json");
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

/// The recorder's tagged value.
fn tag(v: &ConfigValue) -> Value {
    match v {
        ConfigValue::Bool(b) => json!({"b": b}),
        ConfigValue::Int(i) => json!({"i": i.to_string()}),
        ConfigValue::Float(f) => json!({"f": float_repr(*f)}),
        ConfigValue::Str(s) => json!({"s": s}),
        ConfigValue::List(items) => json!({"a": items.iter().map(tag).collect::<Vec<_>>()}),
        ConfigValue::Table(items) => {
            json!({"t": items.iter().map(|(k, v)| json!([k, tag(v)])).collect::<Vec<_>>()})
        }
        ConfigValue::Other(r) => json!({"d": r}),
    }
}

/// A tagged value as JSON (for overrides).
fn untag(v: &Value) -> Value {
    let (k, x) = v.as_object().unwrap().iter().next().unwrap();
    match k.as_str() {
        "b" => x.clone(),
        "s" => x.clone(),
        "i" => json!(x.as_str().unwrap().parse::<i64>().unwrap()),
        "f" => json!(x.as_str().unwrap().parse::<f64>().unwrap()),
        "a" => Value::Array(x.as_array().unwrap().iter().map(untag).collect()),
        "t" => Value::Object(
            x.as_array()
                .unwrap()
                .iter()
                .map(|p| (p[0].as_str().unwrap().to_string(), untag(&p[1])))
                .collect(),
        ),
        other => panic!("{other}"),
    }
}

/// Tables compare without their order: the port keeps key_envs and base_urls sorted (BTreeMap).
fn norm(v: &Value) -> Value {
    match v.as_object().and_then(|o| o.get("t")) {
        Some(Value::Array(items)) => {
            let mut items: Vec<Value> = items.iter().map(|p| json!([p[0], norm(&p[1])])).collect();
            items.sort_by_key(|p| p[0].as_str().unwrap().to_string());
            json!({"t": items})
        }
        _ => match v.as_object().and_then(|o| o.get("a")) {
            Some(Value::Array(items)) => json!({"a": items.iter().map(norm).collect::<Vec<_>>()}),
            _ => v.clone(),
        },
    }
}

fn fields_of(cfg: &Config) -> Value {
    Value::Array(
        FIELDS
            .iter()
            .map(|f| json!([f, norm(&tag(&cfg.get(f).unwrap()))]))
            .collect(),
    )
}

fn norm_fields(v: &Value) -> Value {
    Value::Array(
        v.as_array()
            .unwrap()
            .iter()
            .map(|p| json!([p[0], norm(&p[1])]))
            .collect(),
    )
}

fn env_of(v: &Value) -> Env {
    Env::from_pairs(
        v.as_object()
            .unwrap()
            .iter()
            .map(|(k, v)| (k.clone(), v.as_str().unwrap().to_string())),
    )
}

/// Cases where tomllib and the toml crate read the text differently: TOML 1.1 syntax tomllib refuses, integers
/// past 64 bits (Python's ints have no limit) and the libraries' own error texts.
const TOML_DIFFERENCES: &[&str] = &[
    "explicit 'ring_size = 99999999999999999999'",
    "explicit 'display = 99999999999999999999'",
    "explicit 'fps = 99999999999999999999'",
    "explicit 'fps = 1e400'",
    // Python keeps the TOML string as written ("AB"), which its code then reads as the names "A" and "B"; the
    // port's key_envs holds lists of names, so it stores ["A", "B"].
    "explicit 'key_envs = {openai = \"AB\"}'",
];

#[test]
fn constants_and_defaults_match() {
    let _g = GLOBALS.lock().unwrap_or_else(|e| e.into_inner());
    set_home_dir(Some(PathBuf::from("/home/fixture")));
    let f = fixture();
    let ke: Vec<Value> = DEFAULT_KEY_ENVS.iter().map(|(k, v)| json!([k, v])).collect();
    assert_eq!(Value::Array(ke), f["default_key_envs"]);
    let bu: Vec<Value> = DEFAULT_BASE_URLS.iter().map(|(k, v)| json!([k, v])).collect();
    assert_eq!(Value::Array(bu), f["default_base_urls"]);
    let fe: Vec<Value> = STARLING_ENVS.iter().map(|(k, v)| json!([k, v])).collect();
    assert_eq!(Value::Array(fe), f["starling_envs"]);
    let mut untrusted = CWD_CONFIG_UNTRUSTED.to_vec();
    untrusted.sort();
    assert_eq!(json!(untrusted), f["cwd_config_untrusted"]);
    assert_eq!(json!(DEFAULT_MAX_TURNS), f["default_max_turns"]);
    assert_eq!(json!(DRIVE_MAX_TURNS), f["drive_max_turns"]);
    assert_eq!(fields_of(&Config::default()), norm_fields(&f["defaults"]));
    set_home_dir(None);
}

fn write_files(dir: &Path, files: &Value) {
    for (name, hex) in files.as_object().unwrap() {
        let hex = hex.as_str().unwrap();
        let bytes: Vec<u8> = (0..hex.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap())
            .collect();
        std::fs::write(dir.join(name), bytes).unwrap();
    }
}

fn temp_dir(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("ffb-config-{}-{tag}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

#[test]
fn load_config_cases_match() {
    let _g = GLOBALS.lock().unwrap_or_else(|e| e.into_inner());
    set_home_dir(Some(PathBuf::from("/home/fixture")));
    let warnings = Arc::new(Mutex::new(String::new()));
    let w = warnings.clone();
    set_warn_hook(Some(Box::new(move |m| {
        let mut w = w.lock().unwrap();
        w.push_str(m);
        w.push('\n');
    })));
    let f = fixture();
    let cases = f["load_config"].as_array().unwrap();
    let mut checked = 0;
    let mut failures = vec![];
    for (i, c) in cases.iter().enumerate() {
        let name = c["name"].as_str().unwrap();
        let d = temp_dir(&i.to_string());
        write_files(&d, &c["files"]);
        warnings.lock().unwrap().clear();
        let path: Option<PathBuf> = if c["explicit"].as_bool().unwrap() {
            Some(d.join("explicit.toml"))
        } else {
            c["explicit_path"]
                .as_str()
                .map(|p| PathBuf::from(p.replace("{dir}", d.to_str().unwrap())))
        };
        let overrides: Option<Map<String, Value>> = c["overrides"].as_array().map(|o| {
            o.iter()
                .map(|p| {
                    (
                        p[0].as_str().unwrap().to_string(),
                        if p[1].is_null() { Value::Null } else { untag(&p[1]) },
                    )
                })
                .collect()
        });
        // As the recorder: the working-directory config is the relative "starling.toml" in the case's folder.
        std::env::set_current_dir(&d).unwrap();
        let paths = [d.join("user.toml"), PathBuf::from("starling.toml")];
        let got = load_config_in(
            path.as_deref(),
            overrides.as_ref(),
            &env_of(&c["env"]),
            &paths,
            Path::new("starling.toml"),
        );
        std::env::set_current_dir(std::env::temp_dir()).unwrap();
        let dir = d.to_str().unwrap();
        let out = &c["out"];
        let known = TOML_DIFFERENCES.contains(&name);
        let ok = match (&got, out.get("fields"), out.get("error")) {
            (Ok(cfg), Some(want), _) => fields_of(cfg) == norm_fields(want),
            (Err(e), _, Some(want)) => {
                let want = want.as_str().unwrap();
                let got = e.0.replace(dir, "{dir}");
                // A file tomllib refuses: the path matches, the parser's own words differ.
                let toml_error = want.contains("(at line ") || want.contains("(at end of document)");
                if toml_error {
                    got.starts_with(&want[..want.find(": ").unwrap() + 2])
                } else {
                    got == want
                }
            }
            _ => false,
        } && *warnings.lock().unwrap() == c["warnings"].as_str().unwrap().replace("{dir}", dir);
        if ok {
            checked += 1;
        } else if !known {
            failures.push(format!("{name}: got {got:?}"));
        }
        let _ = std::fs::remove_dir_all(&d);
    }
    set_warn_hook(None);
    set_home_dir(None);
    assert!(
        failures.is_empty(),
        "{} cases differ:
{}",
        failures.len(),
        failures.join(
            "
"
        )
    );
    assert!(
        checked + TOML_DIFFERENCES.len() >= cases.len() && checked > 100,
        "{checked}"
    );
}

#[test]
fn urls_specs_methods_and_coerce_match() {
    let _g = GLOBALS.lock().unwrap_or_else(|e| e.into_inner());
    let f = fixture();
    for c in f["check_base_url"].as_array().unwrap() {
        let got = check_base_url_in(
            c["vendor"].as_str().unwrap(),
            c["url"].as_str().unwrap(),
            &env_of(&c["env"]),
        );
        assert_eq!(json!(got.err()), c["error"], "{}", c["url"]);
    }
    for c in f["is_loopback"].as_array().unwrap() {
        assert_eq!(json!(is_loopback(c[0].as_str())), c[1], "{}", c[0]);
    }
    for c in f["ws_proxy"].as_array().unwrap() {
        assert_eq!(json!(ws_proxy(c[0].as_str().unwrap()).unwrap()), c[1], "{}", c[0]);
    }
    for c in f["split_spec"].as_array().unwrap() {
        let (a, b) = split_spec(c[0].as_str().unwrap());
        assert_eq!(json!([a, b]), c[1], "{}", c[0]);
    }
    let method_env = Env::from_pairs([
        ("OPENAI_API_KEY", ""),
        ("ANTHROPIC_API_KEY", ""),
        ("CLAUDE_API_KEY", "claude-k"),
        ("MY_CLAUDE", "mine"),
        ("STARLING_OLLAMA_BASE_URL", "http://localhost:1/v1/"),
        ("STARLING_OPENAI_COMPATIBLE_BASE_URL", ""),
        ("GEMINI_API_KEY", "g"),
        ("GOOGLE_API_KEY", "g2"),
    ]);
    let mut cfg = Config::default();
    let mut set_done = false;
    for m in f["methods"].as_array().unwrap() {
        let arg = &m["arg"];
        let what = format!("{} {arg}", m["fn"]);
        match m["fn"].as_str().unwrap() {
            "api_key" => assert_eq!(
                json!(cfg.api_key_in(arg.as_str().unwrap(), &method_env)),
                m["out"],
                "{what}"
            ),
            "api_key_source" => {
                assert_eq!(
                    json!(cfg.api_key_source_in(arg.as_str().unwrap(), &method_env)),
                    m["out"],
                    "{what}"
                )
            }
            "key_envs_after_set" => {
                if !set_done {
                    cfg.set_key_env("anthropic", "MY_CLAUDE");
                    cfg.set_key_env("anthropic", "CLAUDE_API_KEY");
                    cfg.set_key_env("newvendor", "MY_CLAUDE");
                    set_done = true;
                }
                let mut want: Vec<Value> = m["out"].as_array().unwrap().clone();
                want.sort_by_key(|p| p[0].as_str().unwrap().to_string());
                let got: Vec<Value> = cfg.key_envs.iter().map(|(k, v)| json!([k, v])).collect();
                assert_eq!(Value::Array(got), Value::Array(want), "{what}");
            }
            "base_url_unchecked" => {
                if arg == "slash" {
                    cfg.base_urls.insert("slash".into(), "https://h.example/v1///".into());
                }
                assert_eq!(
                    json!(cfg.base_url_unchecked_in(arg.as_str().unwrap(), &method_env)),
                    m["out"],
                    "{what}"
                );
            }
            "ollama_think" => {
                let mut c = Config::default();
                if !arg[0].is_null() {
                    c.ollama.insert("think".into(), untag(&arg[0]));
                }
                assert_eq!(json!(c.ollama_think(arg[1].as_str().unwrap())), m["out"], "{what}");
            }
            "turns_for" => {
                let c = Config {
                    max_turns: arg[0].as_i64().unwrap(),
                    ..Config::default()
                };
                assert_eq!(json!(c.turns_for(arg[1].as_str().unwrap())), m["out"], "{what}");
            }
            other => panic!("{other}"),
        }
    }
    for c in f["coerce"].as_array().unwrap() {
        let current = match untag(&c["current"]) {
            Value::Bool(b) => ConfigValue::Bool(b),
            Value::Number(n) if c["current"].get("i").is_some() => ConfigValue::Int(n.as_i64().unwrap()),
            Value::Number(n) => ConfigValue::Float(n.as_f64().unwrap()),
            Value::String(s) => ConfigValue::Str(s),
            Value::Array(_) => ConfigValue::List(vec![ConfigValue::Str("x".into())]),
            other => panic!("{other}"),
        };
        let raw = c["raw"].as_str().unwrap();
        match coerce(&current, raw, "STARLING_X") {
            Ok(v) => assert_eq!(tag(&v), c["out"], "{current:?} {raw:?}"),
            Err(e) => assert_eq!(json!(e.0), c["error"], "{current:?} {raw:?}"),
        }
    }
}

// ---- tests/test_config_validation.py, test_config_key_map_types.py, test_storage_paths.py

fn load_text(name: &str, text: &[u8], env: &Env, overrides: Option<&Map<String, Value>>) -> Result<Config, String> {
    let d = temp_dir(name);
    let p = d.join("starling.toml");
    std::fs::write(&p, text).unwrap();
    let r = load_config_in(Some(&p), overrides, env, &[], Path::new("starling.toml")).map_err(|e| e.0);
    let _ = std::fs::remove_dir_all(&d);
    r
}

#[test]
fn test_config_validation() {
    let env = Env::empty();
    assert_eq!(
        load_text("bom", b"\xef\xbb\xbfprovider = \"fake:demo\"\r\n", &env, None)
            .unwrap()
            .provider,
        "fake:demo"
    );
    for body in [&b"\xef\xbb\xbfmax_turns = ["[..], b"\xef\xbb\xbf# invalid UTF-8: \xff"] {
        assert!(
            load_text("bombad", body, &env, None)
                .unwrap_err()
                .contains("starling.toml")
        );
    }
    assert!(
        load_text("q", b"max_turns = \"6\"\n", &env, None)
            .unwrap_err()
            .contains("max_turns")
    );
    assert!(
        load_text("l", b"exclude_bundle_ids = \"com.apple.Safari\"\n", &env, None)
            .unwrap_err()
            .contains("exclude_bundle_ids")
    );
    assert!(
        load_text("b", b"dry_run = \"false\"\n", &env, None)
            .unwrap_err()
            .contains("dry_run")
    );
    assert!(
        load_text("i", b"max_turns = true\n", &env, None)
            .unwrap_err()
            .contains("max_turns")
    );
    assert_eq!(load_text("f", b"fps = 4\n", &env, None).unwrap().fps, 4.0);
    let cfg = load_text(
        "v",
        b"provider = \"fake:demo\"\nmax_turns = 3\nfps = 2.5\ndry_run = false\nexclude_bundle_ids = [\"com.apple.Safari\"]\n",
        &env,
        None,
    )
    .unwrap();
    assert_eq!(
        (
            cfg.provider.as_str(),
            cfg.max_turns,
            cfg.fps,
            cfg.dry_run,
            cfg.exclude_bundle_ids.clone()
        ),
        ("fake:demo", 3, 2.5, false, vec!["com.apple.Safari".to_string()])
    );
    for setting in [
        "keys = \"dummy\"",
        "[keys]\nopenai = false",
        "base_urls = [\"dummy\"]",
        "[base_urls]\nopenai = 42",
    ] {
        let e = load_text("maps", format!("{setting}\n").as_bytes(), &env, None).unwrap_err();
        assert!(e.contains("keys") || e.contains("base_urls"), "{e}");
    }
}

#[test]
fn test_blank_storage_directory_names_the_setting() {
    for name in ["data_dir", "runs_dir"] {
        let envname = format!("STARLING_{}", name.to_uppercase());
        for source in ["toml", "environment", "override"] {
            let text = if source == "toml" {
                format!("{name} = \"\"\n")
            } else {
                String::new()
            };
            let env = if source == "environment" {
                Env::empty().with(&envname, " \t")
            } else {
                Env::empty()
            };
            let mut o = Map::new();
            o.insert(name.into(), json!(""));
            let e = load_text("blank", text.as_bytes(), &env, (source == "override").then_some(&o)).unwrap_err();
            assert!(e.contains(name), "{source}: {e}");
        }
    }
    // Only the final paths matter and an explicit dot is valid.
    let env = Env::empty()
        .with("STARLING_DATA_DIR", "my saved data")
        .with("STARLING_RUNS_DIR", "");
    let mut o = Map::new();
    o.insert("runs_dir".into(), json!("."));
    let cfg = load_text("dot", b"data_dir = \"\"\nruns_dir = \"\"\n", &env, Some(&o)).unwrap();
    assert_eq!((cfg.data_dir.as_str(), cfg.runs_dir.as_str()), ("my saved data", "."));
}

#[test]
fn test_loopback_forms_that_skip_the_proxy() {
    for host in [
        "localhost",
        "LOCALHOST.",
        "localhost.",
        "127.0.0.1",
        "127.9.9.9",
        "::1",
        "[::1]",
        "::ffff:127.0.0.1",
        "[::ffff:127.0.0.1]",
    ] {
        assert!(is_loopback(Some(host)), "{host}");
    }
    for host in [
        Some(""),
        None,
        Some("localhost.example.com"),
        Some("10.0.0.1"),
        Some("::ffff:10.0.0.1"),
        Some("8.8.8.8"),
        Some("example.com."),
    ] {
        assert!(!is_loopback(host), "{host:?}");
    }
    assert_eq!(ws_proxy("wss://[::ffff:127.0.0.1]:9/v1").unwrap(), None);
    assert_eq!(ws_proxy("wss://localhost.:9/v1").unwrap(), None);
    assert_eq!(ws_proxy("wss://api.example/v1").unwrap(), Some(true));
}

#[test]
fn turns_by_mode() {
    let cfg = Config::default();
    assert_eq!(
        (cfg.turns_for("drive"), cfg.turns_for("guide")),
        (DRIVE_MAX_TURNS, DEFAULT_MAX_TURNS)
    );
    let cfg = Config {
        max_turns: 3,
        ..Config::default()
    };
    assert_eq!(cfg.turns_for("drive"), 3);
}

/// TOML texts tomllib and the toml crate read differently (TOML 1.0 vs 1.1, 64-bit integers, errors). Every other
/// text of the fixture reads the same, value for value.
const TOML_TEXT_DIFFERENCES: &[&str] = &[
    "t = {x = 1,}",
    "x = 99999999999999999999",
    "x = 0xFFFFFFFFFFFFFFFFFF",
    "d = 1979-05-27T07:32",
    "x = {\na = 1}",
    "\u{feff}a = 1",
    "d = 0000-01-01",
];

#[test]
fn toml_texts_read_as_tomllib_reads_them() {
    let mut differ = vec![];
    for c in fixture()["tomllib"].as_array().unwrap() {
        let text = c["text"].as_str().unwrap();
        let got = toml_loads(text).map(|t| norm(&tag(&ConfigValue::Table(t))));
        let same = match (&got, c.get("out")) {
            (Ok(v), Some(want)) => *v == norm(want),
            (Err(_), None) => true,
            _ => false,
        };
        if !same && !TOML_TEXT_DIFFERENCES.contains(&text) {
            differ.push(format!("{text:?}: {got:?}"));
        }
        if same && TOML_TEXT_DIFFERENCES.contains(&text) {
            differ.push(format!("listed but the same: {text:?}"));
        }
    }
    assert!(differ.is_empty(), "{}", differ.join("\n"));
}
