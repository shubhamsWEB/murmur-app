//! mcp.rs held to tests/fixtures/mcp.json (docs/starling-port/recorders/mcp.py): the tool list, and call_tool with a
//! bridge that answers what the recorder's fake bridge answered.

use std::sync::Mutex;

use starling_brain::mcp::{self, BoxFuture, McpBridge, call_tool};
use serde_json::{Map, Value, json};

fn fixture() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/mcp.json");
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

struct Fake {
    reply: Value,
    calls: Mutex<Vec<Value>>,
}

impl McpBridge for Fake {
    fn call<'a>(&'a self, op: &'a str, args: Map<String, Value>) -> BoxFuture<'a, Result<Value, String>> {
        self.calls.lock().unwrap().push(json!([op, args]));
        let reply = self.reply.clone();
        Box::pin(async move {
            match reply.get("__raise__") {
                Some(Value::String(e)) => Err(e.clone()),
                _ => Ok(reply),
            }
        })
    }
}

#[test]
fn the_tool_list_is_the_pythons() {
    assert_eq!(Value::Array(mcp::tools()), fixture()["tools"]);
    assert_eq!(mcp::tools().len(), 9);
}

#[tokio::test]
async fn tool_calls_validate_call_and_shape_as_fastmcp() {
    let f = fixture();
    let mut reordered = 0;
    for c in f["calls"].as_array().unwrap() {
        let fake = Fake {
            reply: c["reply"].clone(),
            calls: Mutex::default(),
        };
        let got = call_tool(&fake, c["tool"].as_str().unwrap(), c["args"].as_object().unwrap()).await;
        let calls = Value::Array(fake.calls.lock().unwrap().clone());
        assert_eq!(calls, c["calls"], "{c}");
        match (got, c.get("error")) {
            (Err(e), Some(want)) => assert_eq!(e, want.as_str().unwrap(), "{c}"),
            (Ok(r), None) => {
                assert_eq!(r.structured.unwrap_or(Value::Null), c["structured"], "{c}");
                let want = c["content"].as_array().unwrap();
                assert_eq!(r.content.len(), want.len(), "{c}");
                for (g, w) in r.content.iter().zip(want) {
                    if g == w || g["type"] != "text" {
                        assert_eq!(g, w, "{c}");
                    } else {
                        // Python keeps the reply's insertion order; serde_json sorts: same JSON, other order.
                        let (gv, wv): (Value, Value) = (
                            serde_json::from_str(g["text"].as_str().unwrap()).unwrap(),
                            serde_json::from_str(w["text"].as_str().unwrap()).unwrap(),
                        );
                        assert_eq!(gv, wv, "{c}");
                        reordered += 1;
                    }
                }
            }
            (got, _) => panic!("{c}: {got:?}"),
        }
    }
    // The texts of replies whose keys Python keeps out of sorted order.
    assert_eq!(reordered, 4);
}

#[test]
fn the_http_token_and_bearer_check() {
    assert!(mcp::http_token("short").is_err());
    assert!(mcp::http_token(&"a b".repeat(20)).is_err());
    assert!(mcp::http_token(&"é".repeat(40)).is_err());
    let expected = mcp::http_token(&"x".repeat(32)).unwrap();
    assert_eq!(expected, format!("Bearer {}", "x".repeat(32)));
    let ok: &[(&[u8], &[u8])] = &[(b"Authorization", expected.as_bytes())];
    assert!(mcp::authorized(ok, &expected));
    let twice: &[(&[u8], &[u8])] = &[
        (b"authorization", expected.as_bytes()),
        (b"AUTHORIZATION", expected.as_bytes()),
    ];
    assert!(!mcp::authorized(twice, &expected));
    let wrong: &[(&[u8], &[u8])] = &[(b"authorization", b"Bearer nope")];
    assert!(!mcp::authorized(wrong, &expected));
    assert!(!mcp::authorized(&[], &expected));
    assert_eq!(mcp::http_address("127.0.0.1:8766"), Ok(("127.0.0.1".into(), 8766)));
    assert_eq!(
        mcp::http_address("0.0.0.0:8766").unwrap_err(),
        "MCP HTTP requires 127.0.0.1"
    );
}

fn quiet_config() -> starling_brain::config::Config {
    starling_brain::config::Config {
        provider: "fake".into(),
        decider: "fake".into(),
        data_dir: String::new(),
        ..starling_brain::config::Config::default()
    }
}

#[tokio::test]
async fn the_bridge_uses_the_one_connected_app_or_a_local_session() {
    use starling_brain::server::session::{Session, SessionEnv};
    use std::sync::Arc;
    let (tx, _rx) = tokio::sync::mpsc::unbounded_channel();
    let app = Session::new(quiet_config(), Some(tx), SessionEnv::default());
    app.create(
        json!({"mode": "dry-run", "modes": ["dry-run", "background"]})
            .as_object()
            .unwrap(),
    )
    .await
    .unwrap();
    let connected: Arc<Mutex<Vec<Session>>> = Arc::new(Mutex::new(vec![app.clone()]));
    let c = connected.clone();
    let bridge = mcp::Bridge::new(
        Arc::new(move || c.lock().unwrap().clone()),
        Arc::new(|| Session::new(quiet_config(), None, SessionEnv::default())),
    );
    let set = json!({"mode": "background"});
    let r = call_tool(&bridge, "starling_set_mode", set.as_object().unwrap())
        .await
        .unwrap();
    assert_eq!(
        r.content,
        vec![json!({"type": "text", "text": "{\n  \"mode\": \"background\"\n}"})]
    );
    assert_eq!(app.mode(), "background");
    let drive = json!({"mode": "drive"});
    assert_eq!(
        call_tool(&bridge, "starling_set_mode", drive.as_object().unwrap())
            .await
            .unwrap_err(),
        "Error executing tool starling_set_mode: mode unavailable on this client"
    );
    let r = call_tool(&bridge, "starling_tasks", &Map::new()).await.unwrap();
    assert_eq!(r.structured, Some(json!({"result": []})));
    connected.lock().unwrap().push(app.clone());
    assert_eq!(
        call_tool(&bridge, "starling_tasks", &Map::new()).await.unwrap_err(),
        "Error executing tool starling_tasks: connect only one app for MCP control"
    );
    connected.lock().unwrap().clear();
    // No app: a local session (dry-run only) answers.
    let bg = json!({"mode": "background"});
    assert_eq!(
        call_tool(&bridge, "starling_set_mode", bg.as_object().unwrap())
            .await
            .unwrap_err(),
        "Error executing tool starling_set_mode: mode unavailable on this client"
    );
    bridge.close().await;
}
