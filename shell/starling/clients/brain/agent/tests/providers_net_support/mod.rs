//! The reqwest transport against a local HTTP server (port of test_http_client_loops.py and the streaming parts of
//! test_provider_sse.py, over a real socket): a loopback base URL skips the proxy while a remote one uses it, SSE
//! arrives as it is written, redirects are not followed, a refused connection is a ConnectError naming the host, and
//! a read that waits too long is a ReadTimeout.
//!
//! reqwest is built with `rustls-no-provider` (as murmur-shell builds it): the app installs rustls' crypto provider
//! at start, and a test binary must too. `run(installed)` checks for one and says so when there is none.

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use starling_brain::providers::base::{Message, Provider};
use starling_brain::providers::http::{self, HttpErrorKind, ReqwestTransport, Timeout, client, post_json};
use starling_brain::providers::openai_compatible::OpenAICompatibleProvider;
use futures_util::StreamExt;
use serde_json::json;

/// Request lines the server saw (a proxied request names the absolute URL).
type Seen = Arc<Mutex<Vec<String>>>;

fn serve(listener: TcpListener, seen: Seen) {
    for stream in listener.incoming() {
        let Ok(stream) = stream else { continue };
        let seen = seen.clone();
        std::thread::spawn(move || {
            let _ = handle(stream, seen);
        });
    }
}

fn handle(mut stream: TcpStream, seen: Seen) -> std::io::Result<()> {
    let mut reader = BufReader::new(stream.try_clone()?);
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line)? == 0 {
            return Ok(());
        }
        let target = line.split_whitespace().nth(1).unwrap_or("").to_string();
        let mut length = 0usize;
        loop {
            let mut h = String::new();
            reader.read_line(&mut h)?;
            if h == "\r\n" || h.is_empty() {
                break;
            }
            if let Some(v) = h.to_ascii_lowercase().strip_prefix("content-length:") {
                length = v.trim().parse().unwrap_or(0);
            }
        }
        let mut body = vec![0u8; length];
        reader.read_exact(&mut body)?;
        seen.lock().unwrap().push(target.clone());
        let proxied = target.starts_with("http://");
        let path = if proxied {
            target
                .splitn(4, '/')
                .nth(3)
                .map(|p| format!("/{p}"))
                .unwrap_or_default()
        } else {
            target
        };
        match path.as_str() {
            "/v1/chat/completions" => {
                stream.write_all(b"HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n")?;
                for text in ["click 1 ", "2\n", "done \"ok\"\n"] {
                    let ev = json!({"choices": [{"delta": {"content": text}}]});
                    stream.write_all(format!("data: {ev}\n\n").as_bytes())?;
                    stream.flush()?;
                    std::thread::sleep(Duration::from_millis(30));
                }
                stream.write_all(b"data: [DONE]\n\n")?;
                return Ok(());
            }
            "/redirect" => {
                stream.write_all(b"HTTP/1.1 302 Found\r\nlocation: /json\r\ncontent-length: 0\r\n\r\n")?;
            }
            "/slow" => {
                std::thread::sleep(Duration::from_millis(800));
                stream.write_all(b"HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\n{}")?;
            }
            _ => {
                let body = if proxied {
                    br#"{"proxy": true}"#.to_vec()
                } else {
                    br#"{"proxy": false}"#.to_vec()
                };
                stream.write_all(
                    format!(
                        "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n",
                        body.len()
                    )
                    .as_bytes(),
                )?;
                stream.write_all(&body)?;
            }
        }
        stream.flush()?;
    }
}

fn set_env(name: &str, value: Option<&str>) {
    match value {
        Some(v) => unsafe { std::env::set_var(name, v) },
        None => unsafe { std::env::remove_var(name) },
    }
}

/// The whole check; `installed`: whether this binary installed a TLS crypto provider.
pub fn run(installed: bool) {
    if !installed {
        eprintln!(
            "providers_net: reqwest is built with rustls-no-provider and this test binary installs no crypto provider; \
             the reqwest transport is checked where one is installed (the app does it at start)"
        );
        return;
    }
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let local = format!("http://{}", listener.local_addr().unwrap());
    let seen: Seen = Arc::default();
    let s2 = seen.clone();
    std::thread::spawn(move || serve(listener, s2));
    for k in [
        "NO_PROXY",
        "no_proxy",
        "HTTPS_PROXY",
        "https_proxy",
        "ALL_PROXY",
        "all_proxy",
    ] {
        set_env(k, None);
    }
    set_env("http_proxy", Some(&local));
    set_env("HTTP_PROXY", Some(&local));
    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    rt.block_on(async {
        http::aclose_all().await;
        // A loopback base URL skips the proxy, a remote one uses it.
        let direct = post_json(&format!("{local}/chat"), &[], &json!({}), "", None)
            .await
            .unwrap();
        assert_eq!(direct, json!({"proxy": false}));
        let remote = post_json("http://model.invalid/chat", &[], &json!({}), "", None)
            .await
            .unwrap();
        assert_eq!(remote, json!({"proxy": true}));
        assert!(seen.lock().unwrap().iter().any(|t| t == "http://model.invalid/chat"));

        // SSE arrives as it is written, through an adapter.
        let p = OpenAICompatibleProvider::new("m", None, &format!("{local}/v1"), None, false, "");
        let msgs = [Message::user("go")];
        let chunks: Vec<String> = p
            .stream(&msgs, &[], &[], 50)
            .map(|c| c.unwrap().into_text())
            .collect()
            .await;
        assert_eq!(chunks, vec!["click 1 ", "2\n", "done \"ok\"\n"]);
        let t = p.timing().unwrap();
        assert!(t.headers_at.is_some() && t.first_token_at.is_some() && t.done_at.is_some());
        assert!(
            t.first_token_at.unwrap() + 0.05 < t.done_at.unwrap(),
            "the reply was read as it came"
        );

        // Redirects are not followed.
        let r = client(&local).get(&format!("{local}/redirect"), &[]).await.unwrap();
        assert_eq!(r.status_code, 302);

        // A refused connection names the host; a slow read times out.
        let err = post_json("http://127.0.0.1:9/x", &[], &json!({}), "", None)
            .await
            .unwrap_err();
        assert_eq!((err.type_name(), err.host()), ("ConnectError", Some("127.0.0.1")));
        let slow = client(&local)
            .request("GET", &format!("{local}/slow"), &[], None, Some(Timeout::all(0.2)))
            .await;
        assert_eq!(slow.unwrap_err().kind, HttpErrorKind::ReadTimeout);

        // One client per base URL in a runtime.
        assert!(client(&local).same(&client(&local)));
        http::aclose_all().await;
    });
    set_env("http_proxy", None);
    set_env("HTTP_PROXY", None);
}

/// Whether reqwest can build a client in this process (a TLS crypto provider is installed).
pub fn reqwest_ready() -> bool {
    ReqwestTransport::new(false).ready()
}
