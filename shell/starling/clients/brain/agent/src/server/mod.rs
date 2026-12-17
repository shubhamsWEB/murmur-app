//! Port of src/starling/server/ (Starling, MIT).
//!
//! The brain's session for one app client. The Python serves it over a WebSocket (`/v1/session`) and a control
//! socket; here the app talks to it in process over a channel ([`connection`]), with the same messages, so a client
//! drives it unchanged except for its transport. The WebSocket listener, the control socket and its endpoint file
//! (`serve`, `Hub.control`, `socket_path`) are not ported: the app owns its transport.

pub mod dispatch;
pub mod routines;
pub mod session;

use std::time::Duration;

use serde_json::{Map, Value, json};
use tokio::sync::mpsc;

use crate::config::Config;
use crate::providers::pyjson::{self, Py};
use session::{Incoming, Outgoing, Session, SessionEnv};

/// Why a connection ended without a session (the Python closes the WebSocket with code 1008 and this reason).
pub const INVALID_CREATE: &str = "invalid session.create or missing consent";

/// `Hub.websocket`: the first message must be a `session.create` (within 10 s); then every message goes to the
/// session, and a message it refuses gets an `error` event (`dry_run_only`, `missing_key`, or `bad_event`) while the
/// session stays open. Returns when the client hangs up (its sender is dropped), or Err with the close reason for a
/// bad start. The session is closed either way.
pub async fn connection(
    cfg: Config,
    env: SessionEnv,
    incoming: mpsc::UnboundedReceiver<Incoming>,
    outgoing: mpsc::UnboundedSender<Outgoing>,
) -> Result<(), String> {
    serve(Session::new(cfg, Some(outgoing), env), incoming).await
}

/// Murmur: [`connection`] for a session the app made itself (it keeps a clone, to steer the running task).
pub async fn serve(s: Session, mut incoming: mpsc::UnboundedReceiver<Incoming>) -> Result<(), String> {
    let out = run(&s, &mut incoming).await;
    s.close().await;
    out
}

async fn run(s: &Session, incoming: &mut mpsc::UnboundedReceiver<Incoming>) -> Result<(), String> {
    let first = match tokio::time::timeout(Duration::from_secs(10), incoming.recv()).await {
        Ok(Some(first)) => first,
        Ok(None) => return Ok(()), // ConnectionClosed
        Err(_) => return Err(INVALID_CREATE.into()),
    };
    let Incoming::Text(raw) = first else {
        return Err(INVALID_CREATE.into());
    };
    let data = match pyjson::loads(&raw) {
        Ok(Py::Dict(event)) => match (event.get("type"), event.get("data")) {
            (Some(Py::Str(t)), Some(d @ Py::Dict(_))) if t == "session.create" => match pyjson::to_value(d) {
                Value::Object(m) => m,
                _ => Map::new(),
            },
            _ => return Err(INVALID_CREATE.into()),
        },
        _ => return Err(INVALID_CREATE.into()),
    };
    if s.create(&data).await.is_err() {
        return Err(INVALID_CREATE.into());
    }
    while let Some(msg) = incoming.recv().await {
        if let Err(exc) = s.receive(msg).await {
            let (code, message) = match exc.name.as_str() {
                "DryRunOnly" => ("dry_run_only", exc.message),
                "MissingKey" => ("missing_key", exc.message),
                _ => ("bad_event", "Invalid event or busy session".to_string()),
            };
            let mut d = Map::new();
            d.insert("code".into(), json!(code));
            d.insert("message".into(), json!(message));
            s.emit("error", d).await;
        }
    }
    Ok(())
}
