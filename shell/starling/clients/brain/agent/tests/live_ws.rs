//! live::ws (the tokio-tungstenite client) against an in-process WebSocket server on 127.0.0.1: the OpenAI realtime
//! backend and a Gemini Live session over the default connector, the Dexter pointer socket, and the exceptions the
//! Python's `websockets` raises (closes with their codes, a refused connection, an open timeout, a rejected
//! handshake, a message over max_size, a bad scheme). Nothing leaves the machine.

use std::future::Future;
use std::sync::{Arc, Mutex};

use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::net::{TcpListener, TcpStream};
use tokio_tungstenite::WebSocketStream;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::handshake::server::{ErrorResponse, Request, Response};
use tokio_tungstenite::tungstenite::protocol::CloseFrame;
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;

use starling_brain::live::base::{LiveBackend, LiveEvent};
use starling_brain::live::openai::{OpenAIRealtimeBackend, RealtimeOptions};
use starling_brain::live::ws::{self, DexterWs, Incoming, WsOptions};
use starling_brain::point::DexterConnect;
use starling_brain::point::wire::WsMessage;
use starling_brain::providers::gemini_live::{GeminiLiveSession, SessionOptions};

#[derive(Debug, Clone, Default)]
struct Seen {
    uri: String,
    headers: Vec<(String, String)>,
}

impl Seen {
    fn header(&self, name: &str) -> Option<String> {
        self.headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.clone())
    }
}

type Server = WebSocketStream<TcpStream>;

/// One connection on a free port: the handshake request is recorded, then `script` runs on the socket.
async fn serve<F, Fut>(script: F) -> (u16, tokio::task::JoinHandle<Seen>)
where
    F: FnOnce(Server) -> Fut + Send + 'static,
    Fut: Future<Output = ()> + Send,
{
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let task = tokio::spawn(async move {
        let (tcp, _) = listener.accept().await.unwrap();
        let seen = Arc::new(Mutex::new(Seen::default()));
        let s = seen.clone();
        let cb = move |req: &Request, resp: Response| -> Result<Response, ErrorResponse> {
            *s.lock().unwrap() = Seen {
                uri: req.uri().to_string(),
                headers: req
                    .headers()
                    .iter()
                    .map(|(k, v)| (k.to_string(), v.to_str().unwrap_or("").to_string()))
                    .collect(),
            };
            Ok(resp)
        };
        let ws = tokio_tungstenite::accept_hdr_async(tcp, cb).await.unwrap();
        script(ws).await;
        seen.lock().unwrap().clone()
    });
    (port, task)
}

async fn next_text(ws: &mut Server) -> Value {
    loop {
        match ws.next().await.unwrap().unwrap() {
            Message::Text(t) => return serde_json::from_str(t.as_str()).unwrap(),
            Message::Binary(b) => panic!("binary {b:?}"),
            _ => continue,
        }
    }
}

async fn close_with(ws: &mut Server, code: u16, reason: &str) {
    let _ = ws
        .send(Message::Close(Some(CloseFrame {
            code: CloseCode::from(code),
            reason: reason.to_string().into(),
        })))
        .await;
    // Wait for the client's answer.
    while let Some(Ok(_)) = ws.next().await {}
}

fn rt() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .unwrap()
}

#[test]
fn openai_backend_over_the_default_connector() {
    rt().block_on(async {
        let (port, server) = serve(|mut ws| async move {
            let update = next_text(&mut ws).await;
            assert_eq!(update["type"], "session.update");
            assert_eq!(update["session"]["instructions"], "Be brief.");
            ws.send(Message::text(
                json!({"type": "response.output_text.delta", "delta": "hi"}).to_string(),
            ))
            .await
            .unwrap();
            close_with(&mut ws, 4001, "bye").await;
        })
        .await;
        let base = format!("ws://127.0.0.1:{port}/v1");
        let backend = Arc::new(
            OpenAIRealtimeBackend::new("gpt-realtime", Some("sk-test"), &base, RealtimeOptions::default()).unwrap(),
        );
        backend.connect("Be brief.", &[]).await.unwrap();
        let events: Vec<LiveEvent> = backend.clone().events().map(|e| e.unwrap()).collect().await;
        let kinds: Vec<(&str, &str)> = events.iter().map(|e| (e.kind.as_str(), e.text.as_str())).collect();
        assert_eq!(
            kinds,
            [("transcript_out", "hi"), ("error", "closed (4001)"), ("closed", "")]
        );
        let seen = server.await.unwrap();
        assert_eq!(seen.uri, "/v1/realtime?model=gpt-realtime");
        assert_eq!(seen.header("authorization").as_deref(), Some("Bearer sk-test"));
        backend.close().await.unwrap();
    });
}

#[test]
fn openai_backend_bad_scheme_is_invalid_uri() {
    rt().block_on(async {
        // The Python replaces only https:// with wss://, so an http:// base fails in websockets.connect.
        let backend =
            OpenAIRealtimeBackend::new("m", Some("k"), "http://127.0.0.1:9/v1", RealtimeOptions::default()).unwrap();
        let err = backend.connect("", &[]).await.unwrap_err();
        assert_eq!(err.type_name, "InvalidURI", "{err:?}");
        assert_eq!(
            err.message,
            "http://127.0.0.1:9/v1/realtime?model=m isn't a valid URI: scheme isn't ws or wss"
        );
    });
}

#[test]
fn gemini_session_over_the_default_connector() {
    rt().block_on(async {
        let (port, server) = serve(|mut ws| async move {
            let setup = next_text(&mut ws).await;
            assert_eq!(setup["setup"]["model"], "models/gemini-4-live");
            // Gemini Live may send binary frames.
            ws.send(Message::binary(json!({"setupComplete": {}}).to_string().into_bytes()))
                .await
                .unwrap();
            let text = next_text(&mut ws).await;
            assert_eq!(text, json!({"realtimeInput": {"text": "x"}}));
            let turn = json!({"serverContent": {"outputTranscription": {"text": "hello"}, "turnComplete": true}});
            ws.send(Message::text(turn.to_string())).await.unwrap();
            ws.send(Message::binary(vec![0xffu8])).await.unwrap();
            close_with(&mut ws, 1011, "internal gk-test-123456").await;
        })
        .await;
        let opts = SessionOptions {
            base_url: format!("http://127.0.0.1:{port}/v1beta"),
            ..SessionOptions::default()
        };
        let session = GeminiLiveSession::new("gemini-4-live", "gk-test-123456", opts);
        session.connect(None).await.unwrap();
        session.send_text("x").await.unwrap();
        let out: Vec<String> = session.receive_turn(None).map(|d| d.unwrap()).collect().await;
        assert_eq!(out, ["hello"]);
        let bad = session.recv_message().await.unwrap_err();
        assert_eq!(bad.type_name, "UnicodeDecodeError");
        assert_eq!(
            bad.message,
            "'utf-8' codec can't decode byte 0xff in position 0: invalid start byte"
        );
        let closed = session.recv_message().await.unwrap_err();
        assert_eq!(closed.type_name, "ProviderError");
        assert_eq!(
            closed.message,
            "Gemini Live WebSocket closed (code=1011, reason=internal [redacted])"
        );
        let seen = server.await.unwrap();
        assert_eq!(
            seen.uri,
            "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        );
        assert_eq!(seen.header("x-goog-api-key").as_deref(), Some("gk-test-123456"));
        session.close().await;
    });
}

#[test]
fn dexter_socket_round_trip_and_close_codes() {
    rt().block_on(async {
        let (port, server) = serve(|mut ws| async move {
            match ws.next().await.unwrap().unwrap() {
                Message::Binary(b) => {
                    assert_eq!(b.as_ref(), [1u8, 2, 3]);
                    ws.send(Message::binary(b)).await.unwrap();
                }
                other => panic!("{other:?}"),
            }
            ws.send(Message::text("t")).await.unwrap();
            close_with(&mut ws, 4003, "nope").await;
        })
        .await;
        let url = format!("ws://127.0.0.1:{port}/v1/session");
        let socket = DexterWs.connect(&url, Some("dk")).await.unwrap();
        socket.send(vec![1, 2, 3]).await.unwrap();
        assert!(matches!(socket.recv().await.unwrap(), WsMessage::Binary(b) if b == [1, 2, 3]));
        assert!(matches!(socket.recv().await.unwrap(), WsMessage::Text(t) if t == "t"));
        for _ in 0..2 {
            let e = socket.recv().await.unwrap_err();
            assert_eq!((e.kind.as_str(), e.os), ("ConnectionClosedError", false));
            assert_eq!(
                e.message,
                "received 4003 (private use) nope; then sent 4003 (private use) nope"
            );
        }
        assert_eq!(socket.send(vec![9]).await.unwrap_err().kind, "ConnectionClosedError");
        socket.close().await.unwrap();
        let seen = server.await.unwrap();
        assert_eq!(seen.uri, "/v1/session");
        assert_eq!(seen.header("authorization").as_deref(), Some("Bearer dk"));
    });
}

#[test]
fn dexter_normal_close_is_ok_and_no_key_sends_no_header() {
    rt().block_on(async {
        let (port, server) = serve(|mut ws| async move { close_with(&mut ws, 1000, "").await }).await;
        let socket = DexterWs
            .connect(&format!("ws://127.0.0.1:{port}/"), None)
            .await
            .unwrap();
        let e = socket.recv().await.unwrap_err();
        assert_eq!(
            (e.kind.as_str(), e.message.as_str()),
            ("ConnectionClosedOK", "received 1000 (OK); then sent 1000 (OK)")
        );
        let seen = server.await.unwrap();
        assert_eq!(seen.header("authorization"), None);
    });
}

#[test]
fn connection_refused_is_an_os_error() {
    rt().block_on(async {
        let port = {
            let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
            l.local_addr().unwrap().port()
        };
        let e = match DexterWs.connect(&format!("ws://127.0.0.1:{port}/"), None).await {
            Err(e) => e,
            Ok(_) => panic!("connected"),
        };
        assert_eq!((e.kind.as_str(), e.os), ("ConnectionRefusedError", true));
    });
}

#[test]
fn open_timeout_and_rejected_handshake() {
    rt().block_on(async {
        // A server that accepts the TCP connection and never answers the handshake.
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let hold = tokio::spawn(async move {
            let (tcp, _) = listener.accept().await.unwrap();
            tokio::time::sleep(std::time::Duration::from_secs(5)).await;
            drop(tcp);
        });
        let opts = WsOptions {
            open_timeout: Some(0.2),
            ..WsOptions::default()
        };
        let e = match ws::connect(&format!("ws://127.0.0.1:{port}/"), &opts).await {
            Err(e) => e,
            Ok(_) => panic!("connected"),
        };
        assert_eq!(
            (e.kind.as_str(), e.message.as_str(), e.os),
            ("TimeoutError", "timed out during opening handshake", true)
        );
        hold.abort();

        // A server that refuses the upgrade with 403.
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            let (tcp, _) = listener.accept().await.unwrap();
            let cb = |_: &Request, _: Response| -> Result<Response, ErrorResponse> {
                let mut r = ErrorResponse::new(Some("no".into()));
                *r.status_mut() = tokio_tungstenite::tungstenite::http::StatusCode::FORBIDDEN;
                Err(r)
            };
            let _ = tokio_tungstenite::accept_hdr_async(tcp, cb).await;
        });
        let e = match ws::connect(&format!("ws://127.0.0.1:{port}/"), &WsOptions::default()).await {
            Err(e) => e,
            Ok(_) => panic!("connected"),
        };
        assert_eq!(
            (e.kind.as_str(), e.message.as_str()),
            ("InvalidStatus", "server rejected WebSocket connection: HTTP 403")
        );
    });
}

#[test]
fn message_over_max_size_closes_with_1009() {
    rt().block_on(async {
        let (port, server) = serve(|mut ws| async move {
            let _ = ws.send(Message::binary(vec![0u8; 2 << 20])).await;
            while let Some(Ok(_)) = ws.next().await {}
        })
        .await;
        let opts = WsOptions {
            max_size: Some(1 << 20),
            ..WsOptions::default()
        };
        let socket = ws::connect(&format!("ws://127.0.0.1:{port}/"), &opts).await.unwrap();
        let e = socket.recv().await.unwrap_err();
        assert_eq!(e.kind, "ConnectionClosedError");
        assert_eq!(e.close.as_ref().map(|c| c.0), Some(1009));
        // A text message under the limit still goes out on a fresh socket.
        socket.close().await;
        server.abort();
        let (port, server) = serve(|mut ws| async move {
            let m = ws.next().await.unwrap().unwrap();
            ws.send(m).await.unwrap();
            close_with(&mut ws, 1000, "").await;
        })
        .await;
        let socket = ws::connect(&format!("ws://127.0.0.1:{port}/"), &opts).await.unwrap();
        socket.send(Incoming::Text("é".into())).await.unwrap();
        assert_eq!(socket.recv().await.unwrap(), Incoming::Text("é".into()));
        socket.close().await;
        server.await.unwrap();
    });
}

#[test]
fn utf8_decode_matches_python() {
    let cases: [(&[u8], &str); 4] = [
        (
            b"\xff",
            "'utf-8' codec can't decode byte 0xff in position 0: invalid start byte",
        ),
        (
            b"ab\xe2\x28\xa1",
            "'utf-8' codec can't decode byte 0xe2 in position 2: invalid continuation byte",
        ),
        (
            b"\xe2\x82\x28",
            "'utf-8' codec can't decode bytes in position 0-1: invalid continuation byte",
        ),
        (
            b"x\xe2\x82",
            "'utf-8' codec can't decode bytes in position 1-2: unexpected end of data",
        ),
    ];
    for (raw, want) in cases {
        let e = ws::utf8_decode(raw).unwrap_err();
        assert_eq!((e.type_name.as_str(), e.message.as_str()), ("UnicodeDecodeError", want));
    }
    assert_eq!(ws::utf8_decode("é".as_bytes()).unwrap(), "é");
}
