//! catalog.rs held to tests/fixtures/catalog.json (docs/starling-port/recorders/catalog.py, from Starling's
//! starling/catalog.py), plus tests/test_catalog_cache_rows.py, test_catalog_tested_metadata.py and
//! test_catalog_writes.py. Network answers come from a fake transport, as the Python's httpx.MockTransport.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use starling_brain::app_notes::SharingViolation;
use starling_brain::catalog::{
    CATALOG_VENDORS, Catalog, HttpError, HttpResponse, LoadError, LoadOptions, MAX_BYTES, Model, TTL_S, Transport,
    USER_AGENT, cache_path, cache_text, catalog_url, load, parse, read_cache, tested_ids, to_json, valid_cached_model,
};
use starling_brain::config::Config;
use serde_json::{Value, json};

fn fixture() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/catalog.json");
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

fn temp_dir(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("ffb-catalog-{}-{tag}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn models_json(ms: &[Model]) -> Value {
    Value::Array(ms.iter().map(Model::to_json).collect())
}

fn model_of(v: &Value) -> Model {
    Model {
        id: v["id"].as_str().unwrap().into(),
        name: v["name"].as_str().unwrap().into(),
        vision: v["vision"].as_bool().unwrap(),
        tools: v["tools"].as_bool().unwrap(),
        context: v["context"].as_i64().unwrap(),
        tested: v["tested"].as_bool().unwrap_or(false),
    }
}

#[test]
fn constants_parse_and_tested_match() {
    let f = fixture();
    assert_eq!(f["vendors"], json!(CATALOG_VENDORS));
    assert_eq!(f["ttl_s"].as_f64(), Some(TTL_S));
    assert_eq!(f["user_agent"], json!(USER_AGENT));
    assert_eq!(f["max_bytes"], json!(MAX_BYTES));
    for c in f["parse"].as_array().unwrap() {
        let what = format!("{} {}", c["vendor"], c["body"]);
        match parse(c["vendor"].as_str().unwrap(), &c["body"]) {
            Ok(ms) => assert_eq!(models_json(&ms), c["models"], "{what}"),
            Err(LoadError::Catalog(e)) => {
                assert_eq!(
                    (json!(e.0), json!("CatalogError")),
                    (c["error"].clone(), c["error_type"].clone()),
                    "{what}"
                )
            }
            Err(LoadError::Other(e)) | Err(LoadError::Value(e)) => assert_eq!(json!(e), c["error"], "{what}"),
        }
    }
    let d = temp_dir("tested");
    for (i, c) in f["tested"].as_array().unwrap().iter().enumerate() {
        let p = d.join(format!("t{i}.json"));
        if let Some(text) = c["text"].as_str() {
            std::fs::write(&p, text).unwrap();
        }
        let got: Vec<String> = tested_ids(c["vendor"].as_str().unwrap(), Some(&p))
            .into_iter()
            .collect();
        assert_eq!(json!(got), c["out"], "{c}");
    }
    for (vendor, want) in f["tested_builtin"].as_object().unwrap() {
        let got: Vec<String> = tested_ids(vendor, None).into_iter().collect();
        assert_eq!(json!(got), *want);
    }
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn cache_rows_dates_and_files_match() {
    let f = fixture();
    for c in f["valid_cached_model"].as_array().unwrap() {
        assert_eq!(json!(valid_cached_model(&c["row"])), c["out"], "{}", c["row"]);
    }
    let d = temp_dir("reads");
    for (i, c) in f["read_cache"].as_array().unwrap().iter().enumerate() {
        let p = d.join(format!("c{i}.json"));
        std::fs::write(&p, c["text"].as_str().unwrap()).unwrap();
        let got = read_cache(&p).map(|(at, ms)| {
            let at = if at.is_finite() {
                json!(at)
            } else {
                json!(starling_brain::telemetry::float_repr(at))
            };
            json!([at, models_json(&ms)])
        });
        assert_eq!(got.unwrap_or(Value::Null), c["out"], "{}", c["text"]);
    }
    for c in f["dates"].as_array().unwrap() {
        let cat = Catalog {
            vendor: "x".into(),
            models: vec![],
            fetched_at: c[0].as_f64().unwrap(),
            source: "s".into(),
        };
        assert_eq!(json!(cat.date()), c[1], "{}", c[0]);
    }
    for c in f["cache_files"].as_array().unwrap() {
        let ms: Vec<Model> = c["models"].as_array().unwrap().iter().map(model_of).collect();
        assert_eq!(json!(cache_text(c["fetched_at"].as_f64().unwrap(), &ms)), c["text"]);
    }
    let ms = parse("openrouter", &f["parse"][0]["body"]).unwrap();
    let cat = Catalog {
        vendor: "openrouter".into(),
        models: ms,
        fetched_at: 0.0,
        source: "network".into(),
    };
    for c in f["filtered"].as_array().unwrap() {
        let ids: Vec<String> = cat
            .filtered(c["vision"].as_bool().unwrap(), c["tools"].as_bool().unwrap())
            .into_iter()
            .map(|m| m.id)
            .collect();
        assert_eq!(json!(ids), c["ids"]);
    }
    assert_eq!(to_json(&cat, &cat.filtered(true, false)), f["to_json"]);
    for c in f["catalog_url"].as_array().unwrap() {
        match catalog_url(c["vendor"].as_str().unwrap(), &Config::default()) {
            Ok(u) => assert_eq!(json!(u), c["out"]),
            Err(e) => assert_eq!(json!(e.to_string()), c["error"]),
        }
    }
    let _ = std::fs::remove_dir_all(&d);
}

fn transport(response: &str, calls: Arc<Mutex<Vec<String>>>) -> Transport {
    let response = response.to_string();
    Arc::new(move |url: String| {
        calls.lock().unwrap().push(url);
        let r = match response.as_str() {
            "ok" => Ok(HttpResponse {
                status: 200,
                body: br#"{"data": [{"id": "fresh", "architecture": {"input_modalities": ["image"]}, "supported_parameters": ["tools"]}]}"#.to_vec(),
            }),
            "404" => Ok(HttpResponse { status: 404, body: b"nope".to_vec() }),
            "503" => Ok(HttpResponse { status: 503, body: vec![] }),
            "not json" => Ok(HttpResponse { status: 200, body: b"<html>".to_vec() }),
            "no list" => Ok(HttpResponse { status: 200, body: br#"{"error": "x"}"#.to_vec() }),
            "too big" => Ok(HttpResponse { status: 200, body: vec![b' '; MAX_BYTES + 1] }),
            "connect error" => Err(HttpError { name: "ConnectError".into() }),
            "read timeout" => Err(HttpError { name: "ReadTimeout".into() }),
            other => panic!("{other}"),
        };
        Box::pin(async move { r })
    })
}

#[tokio::test]
async fn load_scenarios_match() {
    let f = fixture();
    let cases = f["load"].as_array().unwrap();
    for (i, c) in cases.iter().enumerate() {
        let d = temp_dir(&format!("load{i}"));
        let cfg = Config {
            data_dir: d.to_string_lossy().into_owned(),
            ..Config::default()
        };
        let path = cache_path(&cfg, "openrouter");
        let cache = &f["load"][i]["cache"];
        let cache_text = match cache.as_str().unwrap() {
            "none" => None,
            "fresh" => Some(
                r#"{"fetched_at": 1000.0, "models": [{"id": "saved", "name": "Saved", "vision": true, "tools": true, "context": 4096}]}"#,
            ),
            "broken" => Some(
                r#"{"fetched_at": 1000.0, "models": [{"id": "saved", "name": "Saved", "vision": "x", "tools": true, "context": 4096}]}"#,
            ),
            "empty" => Some(r#"{"fetched_at": 1000.0, "models": []}"#),
            other => panic!("{other}"),
        };
        if let Some(text) = cache_text {
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(&path, text).unwrap();
        }
        let calls = Arc::new(Mutex::new(vec![]));
        let now = c["now"].as_f64().unwrap();
        let opts = LoadOptions {
            refresh: c["refresh"].as_bool().unwrap(),
            now: Some(Arc::new(move || now)),
            transport: Some(transport(c["response"].as_str().unwrap(), calls.clone())),
            ..LoadOptions::default()
        };
        let what = format!("{} {} now={now} refresh={}", c["cache"], c["response"], c["refresh"]);
        let out = match load("openrouter", &cfg, &opts).await {
            Ok(cat) => json!({"source": cat.source, "fetched_at": cat.fetched_at, "models": models_json(&cat.models)}),
            Err(e) => json!({"error": e.to_string()}),
        };
        assert_eq!(out, c["out"], "{what}");
        let want_calls: Vec<Value> = c["calls"].as_array().unwrap().iter().map(|k| k[0].clone()).collect();
        assert_eq!(json!(*calls.lock().unwrap()), Value::Array(want_calls), "{what}");
        for k in c["calls"].as_array().unwrap() {
            assert_eq!(
                (k[1].as_str(), k[2].as_str()),
                (Some(USER_AGENT), Some("application/json"))
            );
        }
        let after = std::fs::read_to_string(&path).ok();
        assert_eq!(json!(after), c["cache_after"], "{what}");
        let _ = std::fs::remove_dir_all(&d);
    }
    assert_eq!(cases.len(), 128);
}

// ---- tests/test_catalog_cache_rows.py, test_catalog_tested_metadata.py, test_catalog_writes.py

fn saved(dir: &Path, rows: Value) -> Config {
    let cfg = Config {
        data_dir: dir.to_string_lossy().into_owned(),
        ..Config::default()
    };
    let p = cache_path(&cfg, "openrouter");
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    std::fs::write(&p, json!({"fetched_at": 100, "models": rows}).to_string()).unwrap();
    cfg
}

fn fresh(model: &str, calls: Arc<Mutex<Vec<String>>>) -> Transport {
    let body = json!({"data": [{"id": model}]}).to_string().into_bytes();
    Arc::new(move |url: String| {
        calls.lock().unwrap().push(url);
        let body = body.clone();
        Box::pin(async move { Ok(HttpResponse { status: 200, body }) })
    })
}

#[tokio::test]
async fn test_bad_cache_is_refreshed_and_repaired() {
    let model = json!({"id": "saved", "name": "Saved", "vision": true, "tools": true, "context": 4096});
    let with = |k: &str, v: Value| {
        let mut m = model.clone();
        m[k] = v;
        m
    };
    for (i, rows) in [
        json!({}),
        json!([model, with("id", json!(["bad"]))]),
        json!([with("id", json!("  "))]),
        json!([with("name", Value::Null)]),
        json!([with("vision", json!("false"))]),
        json!([with("tools", json!("false"))]),
        json!([with("context", json!(true))]),
        json!([with("context", json!(-1))]),
    ]
    .into_iter()
    .enumerate()
    {
        let d = temp_dir(&format!("bad{i}"));
        let cfg = saved(&d, rows);
        let calls = Arc::new(Mutex::new(vec![]));
        let t = fresh("fresh", calls.clone());
        let at = |now: f64| LoadOptions {
            now: Some(Arc::new(move || now)),
            transport: Some(t.clone()),
            ..LoadOptions::default()
        };
        let first = load("openrouter", &cfg, &at(101.0)).await.unwrap();
        let again = load("openrouter", &cfg, &at(102.0)).await.unwrap();
        assert!(first.source == "network" && again.source == "cache");
        assert_eq!(calls.lock().unwrap().len(), 1);
        assert_eq!(
            again.models.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(),
            ["fresh"]
        );
        assert!(again.filtered(true, true).is_empty());
        let _ = std::fs::remove_dir_all(&d);
    }
}

#[tokio::test]
async fn test_tested_metadata_never_crashes_catalog_or_marks_arbitrary_values() {
    for (i, (metadata, marked)) in [
        (json!({"models": ["example/model"]}), vec![]),
        (
            json!({"models": {"openrouter": ["example/model", 123]}}),
            vec!["example/model"],
        ),
    ]
    .into_iter()
    .enumerate()
    {
        let d = temp_dir(&format!("meta{i}"));
        let tested = d.join("tested.json");
        std::fs::write(&tested, metadata.to_string()).unwrap();
        let body = json!({"data": [{"id": "example/model"}, {"id": "123"}]})
            .to_string()
            .into_bytes();
        let t: Transport = Arc::new(move |_| {
            let body = body.clone();
            Box::pin(async move { Ok(HttpResponse { status: 200, body }) })
        });
        let cfg = Config {
            data_dir: d.to_string_lossy().into_owned(),
            ..Config::default()
        };
        let opts = LoadOptions {
            transport: Some(t),
            tested_path: Some(tested),
            ..LoadOptions::default()
        };
        let result = load("openrouter", &cfg, &opts).await.unwrap();
        assert_eq!(
            result.models.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(),
            ["123", "example/model"]
        );
        let got: Vec<&str> = result
            .models
            .iter()
            .filter(|m| m.tested)
            .map(|m| m.id.as_str())
            .collect();
        assert_eq!(got, marked);
        let _ = std::fs::remove_dir_all(&d);
    }
}

fn busy(code: i32) -> std::io::Error {
    std::io::Error::new(std::io::ErrorKind::PermissionDenied, SharingViolation(code))
}

#[tokio::test]
async fn test_transient_windows_lock_retries_publication_without_refetching() {
    for code in [5, 32] {
        let d = temp_dir(&format!("busy{code}"));
        let cfg = Config {
            data_dir: d.to_string_lossy().into_owned(),
            ..Config::default()
        };
        let attempts = Arc::new(Mutex::new(vec![]));
        let a = attempts.clone();
        let calls = Arc::new(Mutex::new(vec![]));
        let opts = LoadOptions {
            refresh: true,
            transport: Some(fresh("new", calls.clone())),
            replace: Some(Arc::new(move |src: &Path, dst: &Path| {
                let mut a = a.lock().unwrap();
                a.push(src.to_path_buf());
                if a.len() == 1 {
                    return Err(busy(code));
                }
                std::fs::rename(src, dst)
            })),
            ..LoadOptions::default()
        };
        assert_eq!(load("openrouter", &cfg, &opts).await.unwrap().source, "network");
        let attempts = attempts.lock().unwrap();
        assert!(attempts.len() == 2 && attempts[0] == attempts[1]);
        assert_eq!(calls.lock().unwrap().len(), 1);
        let saved: Value =
            serde_json::from_str(&std::fs::read_to_string(cache_path(&cfg, "openrouter")).unwrap()).unwrap();
        assert_eq!(saved["models"][0]["id"], json!("new"));
        let _ = std::fs::remove_dir_all(&d);
    }
}

#[tokio::test]
async fn test_blocked_replace_preserves_the_last_copy_and_cleans_up() {
    let d = temp_dir("blocked");
    let cfg = Config {
        data_dir: d.to_string_lossy().into_owned(),
        ..Config::default()
    };
    let calls = Arc::new(Mutex::new(vec![]));
    let refresh = |t: Transport| LoadOptions {
        refresh: true,
        transport: Some(t),
        ..LoadOptions::default()
    };
    load("openrouter", &cfg, &refresh(fresh("saved", calls.clone())))
        .await
        .unwrap();
    let target = cache_path(&cfg, "openrouter");
    let original = std::fs::read(&target).unwrap();
    let opts = LoadOptions {
        replace: Some(Arc::new(|_: &Path, _: &Path| Err(busy(5)))),
        ..refresh(fresh("new", calls.clone()))
    };
    let got = load("openrouter", &cfg, &opts).await.unwrap();
    assert_eq!(got.models[0].id, "new");
    assert_eq!(got.source, "network (cache write failed)");
    assert_eq!(std::fs::read(&target).unwrap(), original);
    let left: Vec<_> = std::fs::read_dir(target.parent().unwrap())
        .unwrap()
        .map(|e| e.unwrap().path())
        .collect();
    assert_eq!(left, std::slice::from_ref(&target));
    let offline: Transport = Arc::new(|_| {
        Box::pin(async {
            Ok(HttpResponse {
                status: 503,
                body: vec![],
            })
        })
    });
    let fallback = load("openrouter", &cfg, &refresh(offline)).await.unwrap();
    assert!(fallback.models[0].id == "saved" && fallback.source.starts_with("stale cache"));
    let _ = std::fs::remove_dir_all(&d);
}

#[tokio::test]
async fn a_cache_folder_that_is_a_file_still_lists_models() {
    // test_models_cli_can_list_models_without_a_writable_cache, without the CLI.
    let d = temp_dir("occupied");
    std::fs::write(d.join("catalog"), "occupied").unwrap();
    let cfg = Config {
        data_dir: d.to_string_lossy().into_owned(),
        ..Config::default()
    };
    let calls = Arc::new(Mutex::new(vec![]));
    let opts = LoadOptions {
        transport: Some(fresh("available", calls)),
        ..LoadOptions::default()
    };
    let got = load("openrouter", &cfg, &opts).await.unwrap();
    assert_eq!(
        (got.models[0].id.as_str(), got.source.as_str()),
        ("available", "network (cache write failed)")
    );
    assert_eq!(std::fs::read_to_string(d.join("catalog")).unwrap(), "occupied");
    let _ = std::fs::remove_dir_all(&d);
}
