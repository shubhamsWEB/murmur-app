//! live::ws through proxies, against a SOCKS5 proxy, an HTTP CONNECT proxy and a WebSocket server all on 127.0.0.1 in
//! the test (nothing leaves the machine). test_live.py's `test_live_uses_system_socks_proxy` (Gemini Live and OpenAI
//! Realtime dial the system SOCKS proxy, given as macOS reports it, `http://host:port`) and
//! `test_loopback_base_url_never_goes_through_the_proxy` (×3 sites ×3 loopback URLs), then the proxy paths end to end:
//! SOCKS5 with a username and a percent-encoded password, ALL_PROXY, HTTP CONNECT with Proxy-Authorization, a 407,
//! NO_PROXY, and `parse_proxy` / the Windows `ProxyServer` setting. The tests set environment variables, so each takes
//! one lock.

use std::sync::{Arc, Mutex, MutexGuard};

use futures_util::{SinkExt, StreamExt};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio_tungstenite::tungstenite::Message;

use starling_brain::live::base::LiveBackend;
use starling_brain::live::gemini::{GeminiLiveBackend, GeminiOptions};
use starling_brain::live::openai::{OpenAIRealtimeBackend, RealtimeOptions};
use starling_brain::live::proxy::{parse_proxy, system_proxy, windows_socks_setting};
use starling_brain::live::ws::{self, Incoming, WsOptions, WsProxy};
use starling_brain::providers::base::Provider;

const VARS: &[&str] = &[
    "SOCKS_PROXY",
    "socks_proxy",
    "ALL_PROXY",
    "all_proxy",
    "HTTPS_PROXY",
    "https_proxy",
    "HTTP_PROXY",
    "http_proxy",
    "NO_PROXY",
    "no_proxy",
    "WSS_PROXY",
    "wss_proxy",
    "WS_PROXY",
    "ws_proxy",
];

/// The environment lock, with every proxy variable cleared.
fn env() -> MutexGuard<'static, ()> {
    static LOCK: Mutex<()> = Mutex::new(());
    let g = LOCK.lock().unwrap_or_else(|e| e.into_inner());
    for v in VARS {
        // SAFETY: every test in this binary holds the lock while it reads or writes the environment.
        unsafe { std::env::remove_var(v) };
    }
    g
}

fn set(k: &str, v: &str) {
    // SAFETY: under env()'s lock.
    unsafe { std::env::set_var(k, v) };
}

fn rt() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .unwrap()
}

/// What a proxy saw: (host, port) asked for, and the credentials given.
#[derive(Debug, Default, Clone, PartialEq)]
struct Seen {
    target: Vec<(String, u16)>,
    auth: Vec<String>,
}

/// A SOCKS5 proxy on 127.0.0.1. `creds`: require this username/password. `refuse`: answer "connection refused".
async fn socks5_proxy(creds: Option<(&'static str, &'static str)>, refuse: bool) -> (u16, Arc<Mutex<Seen>>) {
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    let seen = Arc::new(Mutex::new(Seen::default()));
    let s = seen.clone();
    tokio::spawn(async move {
        loop {
            let Ok((mut c, _)) = l.accept().await else { return };
            let s = s.clone();
            tokio::spawn(async move {
                let mut head = [0u8; 2];
                c.read_exact(&mut head).await.unwrap();
                let mut methods = vec![0u8; head[1] as usize];
                c.read_exact(&mut methods).await.unwrap();
                if let Some((u, p)) = creds {
                    assert!(methods.contains(&2));
                    c.write_all(&[5, 2]).await.unwrap();
                    let mut v = [0u8; 2];
                    c.read_exact(&mut v).await.unwrap();
                    let mut user = vec![0u8; v[1] as usize];
                    c.read_exact(&mut user).await.unwrap();
                    let mut n = [0u8; 1];
                    c.read_exact(&mut n).await.unwrap();
                    let mut pass = vec![0u8; n[0] as usize];
                    c.read_exact(&mut pass).await.unwrap();
                    let (user, pass) = (String::from_utf8(user).unwrap(), String::from_utf8(pass).unwrap());
                    s.lock().unwrap().auth.push(format!("{user}:{pass}"));
                    let ok = user == u && pass == p;
                    c.write_all(&[1, if ok { 0 } else { 1 }]).await.unwrap();
                    if !ok {
                        return;
                    }
                } else {
                    c.write_all(&[5, 0]).await.unwrap();
                }
                let mut req = [0u8; 4];
                c.read_exact(&mut req).await.unwrap();
                let host = match req[3] {
                    1 => {
                        let mut a = [0u8; 4];
                        c.read_exact(&mut a).await.unwrap();
                        std::net::Ipv4Addr::from(a).to_string()
                    }
                    3 => {
                        let mut n = [0u8; 1];
                        c.read_exact(&mut n).await.unwrap();
                        let mut h = vec![0u8; n[0] as usize];
                        c.read_exact(&mut h).await.unwrap();
                        String::from_utf8(h).unwrap()
                    }
                    // localhost is ::1 first on some systems (GitHub's Linux).
                    4 => {
                        let mut a = [0u8; 16];
                        c.read_exact(&mut a).await.unwrap();
                        std::net::Ipv6Addr::from(a).to_string()
                    }
                    _ => panic!("atyp {}", req[3]),
                };
                let mut p = [0u8; 2];
                c.read_exact(&mut p).await.unwrap();
                let port = u16::from_be_bytes(p);
                s.lock().unwrap().target.push((host.clone(), port));
                if refuse {
                    c.write_all(&[5, 5, 0, 1, 0, 0, 0, 0, 0, 0]).await.unwrap();
                    return;
                }
                let mut up = TcpStream::connect((if host == "::1" { "127.0.0.1" } else { host.as_str() }, port)).await.unwrap();
                c.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, 0, 0]).await.unwrap();
                let _ = tokio::io::copy_bidirectional(&mut c, &mut up).await;
            });
        }
    });
    (port, seen)
}

/// An HTTP CONNECT proxy on 127.0.0.1 answering `status` (200 opens the tunnel).
async fn http_proxy(status: u16) -> (u16, Arc<Mutex<Seen>>) {
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    let seen = Arc::new(Mutex::new(Seen::default()));
    let s = seen.clone();
    tokio::spawn(async move {
        loop {
            let Ok((mut c, _)) = l.accept().await else { return };
            let s = s.clone();
            tokio::spawn(async move {
                let mut head = Vec::new();
                while !head.ends_with(b"\r\n\r\n") {
                    let mut b = [0u8; 1];
                    if c.read(&mut b).await.unwrap() == 0 {
                        return;
                    }
                    head.push(b[0]);
                }
                let text = String::from_utf8(head).unwrap();
                let target = text.lines().next().unwrap().split(' ').nth(1).unwrap().to_string();
                let (h, p) = target.rsplit_once(':').unwrap();
                s.lock().unwrap().target.push((h.to_string(), p.parse().unwrap()));
                for line in text.lines() {
                    if let Some(v) = line.strip_prefix("Proxy-Authorization: ") {
                        s.lock().unwrap().auth.push(v.to_string());
                    }
                }
                if status != 200 {
                    let _ = c
                        .write_all(format!("HTTP/1.1 {status} No\r\nContent-Length: 0\r\n\r\n").as_bytes())
                        .await;
                    return;
                }
                let mut up = TcpStream::connect((h, p.parse::<u16>().unwrap())).await.unwrap();
                c.write_all(b"HTTP/1.1 200 Connection established\r\n\r\n")
                    .await
                    .unwrap();
                let _ = tokio::io::copy_bidirectional(&mut c, &mut up).await;
            });
        }
    });
    (port, seen)
}

/// A WebSocket echo server on 127.0.0.1.
async fn echo_server() -> u16 {
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    tokio::spawn(async move {
        loop {
            let Ok((c, _)) = l.accept().await else { return };
            tokio::spawn(async move {
                let mut ws = tokio_tungstenite::accept_async(c).await.unwrap();
                while let Some(Ok(m)) = ws.next().await {
                    if m.is_text() || m.is_binary() {
                        ws.send(m).await.unwrap();
                    } else if let Message::Close(_) = m {
                        break;
                    }
                }
            });
        }
    });
    port
}

async fn round_trip(url: &str, proxy: WsProxy) -> Result<(), ws::WsFailure> {
    let opts = WsOptions {
        proxy,
        open_timeout: Some(5.0),
        ..WsOptions::default()
    };
    let s = ws::connect(url, &opts).await?;
    s.send(Incoming::Text("hi".into())).await?;
    assert_eq!(s.recv().await?, Incoming::Text("hi".into()));
    s.close().await;
    Ok(())
}

#[test]
fn test_live_uses_system_socks_proxy() {
    let _g = env();
    rt().block_on(async {
        for backend in ["gemini", "openai"] {
            let (port, seen) = socks5_proxy(None, true).await;
            // macOS reports a system SOCKS proxy with an http:// prefix.
            set("SOCKS_PROXY", &format!("http://127.0.0.1:{port}"));
            let err = if backend == "gemini" {
                GeminiLiveBackend::new(
                    "gemini-4-live",
                    Some("k"),
                    "https://live.invalid",
                    GeminiOptions::default(),
                )
                .unwrap()
                .connect("sys", &[])
                .await
                .unwrap_err()
            } else {
                OpenAIRealtimeBackend::new(
                    "gpt-realtime",
                    Some("k"),
                    "https://live.invalid",
                    RealtimeOptions::default(),
                )
                .unwrap()
                .connect("sys", &[])
                .await
                .unwrap_err()
            };
            assert_eq!(
                (err.type_name.as_str(), err.message.as_str()),
                ("ProxyError", "failed to connect to SOCKS proxy")
            );
            assert_eq!(
                seen.lock().unwrap().target,
                [("live.invalid".to_string(), 443)],
                "{backend}"
            );
        }
    });
}

#[test]
fn test_loopback_base_url_never_goes_through_the_proxy() {
    let _g = env();
    rt().block_on(async {
        let (port, seen) = socks5_proxy(None, true).await;
        // With SOCKS_PROXY set and no NO_PROXY, a local server's key and frames must not be handed to the proxy.
        set("SOCKS_PROXY", &format!("http://127.0.0.1:{port}"));
        for site in ["gemini-live", "openai-live", "openai-realtime-planner"] {
            for base in ["https://127.0.0.1:9/v1", "https://localhost:9/v1", "https://[::1]:9/v1"] {
                let err: (String, String) = match site {
                    "gemini-live" => {
                        let e = GeminiLiveBackend::new("gemini-4-live", Some("k"), base, GeminiOptions::default())
                            .unwrap()
                            .connect("sys", &[])
                            .await
                            .unwrap_err();
                        (e.type_name, e.message)
                    }
                    "openai-live" => {
                        let e = OpenAIRealtimeBackend::new("gpt-realtime", Some("k"), base, RealtimeOptions::default())
                            .unwrap()
                            .connect("sys", &[])
                            .await
                            .unwrap_err();
                        (e.type_name, e.message)
                    }
                    _ => {
                        let p = starling_brain::providers::openai_realtime::OpenAIRealtime::new(
                            "gpt-realtime",
                            Some("k".into()),
                            base,
                        );
                        let mut s = p.stream(&[], &[], &[], 800);
                        let e = s.next().await.unwrap().unwrap_err();
                        (e.type_name().to_string(), e.message())
                    }
                };
                // The direct dial to port 9 fails; the proxy never saw a request.
                assert_ne!(err.0, "ProxyError", "{site} {base}: {err:?}");
                assert!(seen.lock().unwrap().target.is_empty(), "{site} {base}");
            }
        }
    });
}

#[test]
fn socks5_with_credentials_end_to_end() {
    let _g = env();
    rt().block_on(async {
        let echo = echo_server().await;
        let (port, seen) = socks5_proxy(Some(("user", "p@ss/w")), false).await;
        // The system proxy from the environment (socks5h: the proxy resolves the name).
        set("SOCKS_PROXY", &format!("socks5h://user:p%40ss%2Fw@127.0.0.1:{port}"));
        round_trip(&format!("ws://localhost:{echo}/x"), WsProxy::System)
            .await
            .unwrap();
        assert_eq!(seen.lock().unwrap().target, [("localhost".to_string(), echo)]);
        assert_eq!(seen.lock().unwrap().auth, ["user:p@ss/w"]);
        // ALL_PROXY, as reqwest reads it; socks5 resolves the name here.
        set("SOCKS_PROXY", "");
        set("ALL_PROXY", &format!("socks5://user:p%40ss%2Fw@127.0.0.1:{port}"));
        round_trip(&format!("ws://localhost:{echo}/x"), WsProxy::System)
            .await
            .unwrap();
        let t = seen.lock().unwrap().target[1].clone();
        assert!(["127.0.0.1", "::1"].contains(&t.0.as_str()) && t.1 == echo, "{t:?}");
        // NO_PROXY sends the host directly.
        set("NO_PROXY", "localhost");
        round_trip(&format!("ws://localhost:{echo}/x"), WsProxy::System)
            .await
            .unwrap();
        assert_eq!(seen.lock().unwrap().target.len(), 2);
        // A wrong password: the SOCKS exchange fails.
        let e = round_trip(
            &format!("ws://localhost:{echo}/x"),
            WsProxy::Url(format!("socks5h://user:no@127.0.0.1:{port}")),
        )
        .await
        .unwrap_err();
        assert_eq!(
            (e.kind.as_str(), e.message.as_str()),
            ("ProxyError", "failed to connect to SOCKS proxy")
        );
    });
}

#[test]
fn http_connect_proxy_end_to_end() {
    let _g = env();
    rt().block_on(async {
        let echo = echo_server().await;
        let (port, seen) = http_proxy(200).await;
        set("HTTP_PROXY", &format!("http://u:pw@127.0.0.1:{port}"));
        round_trip(&format!("ws://127.0.0.1:{echo}/"), WsProxy::System)
            .await
            .unwrap();
        assert_eq!(seen.lock().unwrap().target, [("127.0.0.1".to_string(), echo)]);
        assert_eq!(seen.lock().unwrap().auth, ["Basic dTpwdw=="]);
        let (port, _) = http_proxy(407).await;
        let e = round_trip(
            &format!("ws://127.0.0.1:{echo}/"),
            WsProxy::Url(format!("http://127.0.0.1:{port}")),
        )
        .await
        .unwrap_err();
        assert_eq!(
            (e.kind.as_str(), e.message.as_str()),
            ("InvalidProxyStatus", "proxy rejected connection: HTTP 407")
        );
        // A proxy that is not listening: the dial's OSError.
        let dead = {
            let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
            l.local_addr().unwrap().port()
        };
        let e = round_trip("ws://127.0.0.1:1/", WsProxy::Url(format!("http://127.0.0.1:{dead}")))
            .await
            .unwrap_err();
        assert_eq!((e.kind.as_str(), e.os), ("ConnectionRefusedError", true));
    });
}

#[test]
fn which_proxy_and_parsing() {
    let _g = env();
    assert_eq!(system_proxy("example.com", 443, true).unwrap(), None);
    set("HTTPS_PROXY", "http://h:3128");
    assert_eq!(system_proxy("example.com", 443, true).unwrap().unwrap().host, "h");
    // websockets' order: SOCKS before the HTTPS proxy, a WSS_PROXY before both.
    set("SOCKS_PROXY", "socks5://s:1");
    assert_eq!(
        system_proxy("example.com", 443, true).unwrap().unwrap().scheme,
        "socks5"
    );
    set("wss_proxy", "http://w:2");
    assert_eq!(system_proxy("example.com", 443, true).unwrap().unwrap().host, "w");
    set("NO_PROXY", ".example.com,example.com");
    assert_eq!(system_proxy("example.com", 443, true).unwrap(), None);

    let p = parse_proxy("socks5h://a%3Ab:c%40d@[::1]:9").unwrap();
    assert_eq!(
        (
            p.scheme.as_str(),
            p.host.as_str(),
            p.port,
            p.username.as_deref(),
            p.password.as_deref()
        ),
        ("socks5h", "::1", 9, Some("a:b"), Some("c@d"))
    );
    assert_eq!(parse_proxy("h:8080").unwrap().scheme, "http");
    assert_eq!(parse_proxy("https://h").unwrap().port, 443);
    assert_eq!(parse_proxy("socks4a://h").unwrap().port, 1080);
    let e = parse_proxy("ftp://u:secret@h").unwrap_err();
    assert_eq!(e.kind, "InvalidProxy");
    assert!(!e.message.contains("secret"), "{}", e.message);
    assert_eq!(parse_proxy("http://user@h").unwrap_err().kind, "InvalidProxy");

    assert_eq!(
        windows_socks_setting("http=p:80;https=p:443;socks=s:1080", "*.local;<local>;10.*"),
        Some(("socks5h://s:1080".to_string(), "*.local,10.*".to_string()))
    );
    assert_eq!(windows_socks_setting("p:8080", ""), None);
}
