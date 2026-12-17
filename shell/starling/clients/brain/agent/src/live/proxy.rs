//! The proxy half of the `websockets` client (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors):
//! `websockets.uri.get_proxy` / `parse_proxy` and `websockets.asyncio.client`'s SOCKS (python-socks) and HTTP CONNECT
//! tunnels, for [`super::ws`].
//!
//! Which proxy: `websockets` asks `urllib.request.getproxies()` for, in order, `wss` (`ws`), `socks` (an `http://`
//! value meaning `socks5h://`), `https` (then `http` for `ws://`), unless `proxy_bypass` (NO_PROXY) says the host
//! goes direct. Here the `WSS_PROXY`/`WS_PROXY`/`SOCKS_PROXY` variables are read the same way (lower case first, as
//! urllib), then Windows' system SOCKS setting, then what reqwest's `system-proxy` feature reads (hyper-util's
//! `Matcher::from_system`): `HTTPS_PROXY`/`HTTP_PROXY`/`ALL_PROXY` and `NO_PROXY`, else the Windows Internet Settings
//! (`ProxyServer`, `ProxyOverride`) or macOS's system configuration. A loopback host never gets here
//! (`config::ws_proxy`).
//!
//! Schemes: `socks5h` and `socks4a` (the proxy resolves the host), `socks5` and `socks4` (resolved here), `http` and
//! `https` (CONNECT, TLS to the proxy for `https`), with `user:password@` credentials. Errors are the Python's:
//! `InvalidProxy` for a bad proxy URL, the OSError of the dial to the proxy, `ProxyError` ("failed to connect to SOCKS
//! proxy") when the SOCKS exchange fails, `InvalidProxyStatus` ("proxy rejected connection: HTTP 407") and
//! `InvalidProxyMessage` for a CONNECT that is refused or garbled.

use std::sync::Arc;

use base64::Engine;
use hyper_util::client::proxy::matcher::{Intercept, Matcher};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio_tungstenite::tungstenite::http;

use super::ws::WsFailure;

/// A byte stream the WebSocket runs over: a TCP socket, or a tunnel through a proxy.
pub trait Io: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Io for T {}

/// A parsed proxy (`websockets.uri.Proxy`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Proxy {
    /// socks5h, socks5, socks4a, socks4, https or http
    pub scheme: String,
    pub host: String,
    pub port: u16,
    pub username: Option<String>,
    pub password: Option<String>,
}

fn invalid(url: &str, why: &str) -> WsFailure {
    // The URL may hold a password: name it without its credentials.
    let shown = match url.split_once("://") {
        Some((s, rest)) => format!("{s}://{}", rest.rsplit_once('@').map_or(rest, |(_, h)| h)),
        None => url.to_string(),
    };
    WsFailure::new("InvalidProxy", format!("{shown} isn't a valid proxy: {why}"), false)
}

fn unquote(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%'
            && i + 2 < b.len()
            && let Ok(v) = u8::from_str_radix(&s[i + 1..i + 3], 16)
        {
            out.push(v);
            i += 3;
            continue;
        }
        out.push(b[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// `websockets.uri.parse_proxy(proxy)`; a value without a scheme is an `http://` proxy (as reqwest reads it).
pub fn parse_proxy(url: &str) -> Result<Proxy, WsFailure> {
    let (scheme, rest) = match url.split_once("://") {
        Some((s, r)) => (s.to_ascii_lowercase(), r),
        None => ("http".to_string(), url),
    };
    if !matches!(
        scheme.as_str(),
        "socks5h" | "socks5" | "socks4a" | "socks4" | "https" | "http"
    ) {
        return Err(invalid(url, &format!("scheme {scheme} isn't supported")));
    }
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    let (userinfo, hostport) = match authority.rsplit_once('@') {
        Some((u, h)) => (Some(u), h),
        None => (None, authority),
    };
    let (host, port) = if let Some(inner) = hostport.strip_prefix('[') {
        let (h, after) = inner.split_once(']').ok_or_else(|| invalid(url, "bad IPv6 address"))?;
        (h.to_string(), after.strip_prefix(':'))
    } else {
        match hostport.rsplit_once(':') {
            Some((h, p)) => (h.to_string(), Some(p)),
            None => (hostport.to_string(), None),
        }
    };
    if host.is_empty() {
        return Err(invalid(url, "hostname isn't provided"));
    }
    let default = match scheme.as_str() {
        "http" => 80,
        "https" => 443,
        _ => 1080,
    };
    let port = match port {
        None | Some("") => default,
        Some(p) => p.parse::<u16>().map_err(|_| invalid(url, "bad port"))?,
    };
    let (username, password) = match userinfo {
        None => (None, None),
        Some(u) => match u.split_once(':') {
            Some((n, p)) => (Some(unquote(n)), Some(unquote(p))),
            None => return Err(invalid(url, "username provided without password")),
        },
    };
    Ok(Proxy {
        scheme,
        host,
        port,
        username,
        password,
    })
}

/// `os.environ` as urllib's `getproxies_environment` reads `<name>_proxy`: the lower-case variable wins.
fn env_proxy(name: &str) -> Option<String> {
    let var = format!("{name}_proxy");
    [var.to_ascii_lowercase(), var.to_ascii_uppercase()]
        .iter()
        .find_map(|k| std::env::var(k).ok().filter(|v| !v.is_empty()))
}

/// `proxy_bypass(host)`: NO_PROXY (curl's rules, as reqwest applies them) names the host.
fn bypassed(dst: &http::Uri, no_proxy: &str) -> bool {
    Matcher::builder()
        .http("http://bypass.check")
        .https("http://bypass.check")
        .no(no_proxy)
        .build()
        .intercept(dst)
        .is_none()
}

fn from_intercept(i: &Intercept) -> Option<Proxy> {
    let uri = i.uri();
    let scheme = uri.scheme_str()?.to_ascii_lowercase();
    let host = uri.host()?.trim_start_matches('[').trim_end_matches(']').to_string();
    let default = if scheme == "https" {
        443
    } else if scheme == "http" {
        80
    } else {
        1080
    };
    let (username, password) = match i.raw_auth() {
        Some((u, p)) => (Some(u.to_string()), Some(p.to_string())),
        None => match i
            .basic_auth()
            .and_then(|h| h.to_str().ok())
            .and_then(|h| h.strip_prefix("Basic "))
        {
            Some(b) => {
                let raw = base64::engine::general_purpose::STANDARD.decode(b).ok()?;
                let raw = String::from_utf8_lossy(&raw).into_owned();
                let (u, p) = raw.split_once(':')?;
                (Some(u.to_string()), Some(p.to_string()))
            }
            None => (None, None),
        },
    };
    Some(Proxy {
        scheme,
        host,
        port: uri.port_u16().unwrap_or(default),
        username,
        password,
    })
}

/// `websockets.uri.get_proxy(uri)` for `host:port`: the system proxy for the socket, or None to connect directly.
pub fn system_proxy(host: &str, port: u16, secure: bool) -> Result<Option<Proxy>, WsFailure> {
    let h = if host.contains(':') {
        format!("[{host}]")
    } else {
        host.to_string()
    };
    let Ok(https_dst) = format!("https://{h}:{port}/").parse::<http::Uri>() else {
        return Ok(None);
    };
    let http_dst: http::Uri = format!("http://{h}:{port}/").parse().unwrap_or(https_dst.clone());
    let no_proxy = env_proxy("no").unwrap_or_default();
    // websockets' own order: a proxy for WebSockets, then SOCKS, then the HTTPS proxy (and the HTTP one for ws://).
    for key in [if secure { "wss" } else { "ws" }, "socks"] {
        if let Some(v) = env_proxy(key) {
            if bypassed(&https_dst, &no_proxy) {
                return Ok(None);
            }
            let v = match v.strip_prefix("http://") {
                Some(rest) if key == "socks" => format!("socks5h://{rest}"),
                _ => v,
            };
            return parse_proxy(&v).map(Some);
        }
    }
    if let Some((socks, overrides)) = windows_socks() {
        let no = if no_proxy.is_empty() {
            overrides
        } else {
            no_proxy.clone()
        };
        if bypassed(&https_dst, &no) {
            return Ok(None);
        }
        return parse_proxy(&socks).map(Some);
    }
    let matcher = Matcher::from_system();
    let mut dsts = vec![https_dst];
    if !secure {
        dsts.push(http_dst);
    }
    Ok(dsts
        .iter()
        .find_map(|d| matcher.intercept(d))
        .and_then(|i| from_intercept(&i)))
}

/// Windows' Internet Settings `ProxyServer` entry `socks=host:port` as a `socks5h://` proxy, with the
/// `ProxyOverride` list as a NO_PROXY value. (hyper-util reads the http and https entries; urllib reports this one
/// as `socks://`, which websockets cannot use.)
pub fn windows_socks_setting(proxy_server: &str, proxy_override: &str) -> Option<(String, String)> {
    let socks = proxy_server
        .split(';')
        .map(str::trim)
        .find_map(|p| p.strip_prefix("socks=").map(str::trim))
        .filter(|a| !a.is_empty())?;
    let socks = match socks.split_once("://") {
        Some((_, a)) => a,
        None => socks,
    };
    let no = proxy_override
        .split(';')
        .map(str::trim)
        .filter(|e| !e.is_empty() && *e != "<local>")
        .collect::<Vec<_>>()
        .join(",");
    Some((format!("socks5h://{socks}"), no))
}

#[cfg(windows)]
fn windows_socks() -> Option<(String, String)> {
    let key = windows_registry::CURRENT_USER
        .open(r"Software\Microsoft\Windows\CurrentVersion\Internet Settings")
        .ok()?;
    if key.get_u32("ProxyEnable").ok()? == 0 {
        return None;
    }
    let server = key.get_string("ProxyServer").ok()?;
    let overrides = key.get_string("ProxyOverride").unwrap_or_default();
    windows_socks_setting(&server, &overrides)
}

#[cfg(not(windows))]
fn windows_socks() -> Option<(String, String)> {
    None
}

fn proxy_error() -> WsFailure {
    WsFailure::new("ProxyError", "failed to connect to SOCKS proxy", false)
}

async fn dial(host: &str, port: u16) -> Result<TcpStream, WsFailure> {
    let tcp = TcpStream::connect((host, port))
        .await
        .map_err(|e| super::ws::io_failure(&e))?;
    let _ = tcp.set_nodelay(true);
    Ok(tcp)
}

/// The stream to `host:port`, directly or through `proxy`. `tls` secures the hop to an `https://` proxy.
pub async fn open(
    host: &str,
    port: u16,
    proxy: Option<&Proxy>,
    tls: impl FnOnce() -> Result<Arc<rustls::ClientConfig>, WsFailure>,
) -> Result<Box<dyn Io>, WsFailure> {
    let Some(p) = proxy else {
        return Ok(Box::new(dial(host, port).await?));
    };
    let mut tcp = dial(&p.host, p.port).await?;
    match p.scheme.as_str() {
        "socks5h" | "socks5" => {
            socks5(&mut tcp, p, host, port)
                .await
                .map_err(|e| e.unwrap_or_else(proxy_error))?;
            Ok(Box::new(tcp))
        }
        "socks4a" | "socks4" => {
            socks4(&mut tcp, p, host, port)
                .await
                .map_err(|e| e.unwrap_or_else(proxy_error))?;
            Ok(Box::new(tcp))
        }
        "https" => {
            let name = rustls::pki_types::ServerName::try_from(p.host.clone())
                .map_err(|e| WsFailure::new("InvalidProxy", e.to_string(), false))?;
            let mut s = tokio_rustls::TlsConnector::from(tls()?)
                .connect(name, tcp)
                .await
                .map_err(|e| WsFailure::new("SSLError", e.to_string(), true))?;
            connect_tunnel(&mut s, p, host, port).await?;
            Ok(Box::new(s))
        }
        _ => {
            connect_tunnel(&mut tcp, p, host, port).await?;
            Ok(Box::new(tcp))
        }
    }
}

/// An exchange error: Some(an OSError of the socket), None (a protocol failure: ProxyError).
type Step<T> = Result<T, Option<WsFailure>>;

fn io(e: std::io::Error) -> Option<WsFailure> {
    if e.kind() == std::io::ErrorKind::UnexpectedEof {
        None
    } else {
        Some(super::ws::io_failure(&e))
    }
}

async fn resolve(host: &str, port: u16) -> Step<std::net::IpAddr> {
    if let Ok(ip) = host.parse() {
        return Ok(ip);
    }
    let mut addrs = tokio::net::lookup_host((host, port))
        .await
        .map_err(|e| Some(super::ws::io_failure(&e)))?;
    addrs.next().map(|a| a.ip()).ok_or(None)
}

async fn socks5<S: Io>(s: &mut S, p: &Proxy, host: &str, port: u16) -> Step<()> {
    let creds = p.username.as_deref().zip(p.password.as_deref());
    let methods: &[u8] = if creds.is_some() { &[0, 2] } else { &[0] };
    let mut hello = vec![5, methods.len() as u8];
    hello.extend_from_slice(methods);
    s.write_all(&hello).await.map_err(io)?;
    let mut reply = [0u8; 2];
    s.read_exact(&mut reply).await.map_err(io)?;
    if reply[0] != 5 {
        return Err(None);
    }
    match (reply[1], creds) {
        (0, _) => {}
        (2, Some((u, pw))) => {
            let mut auth = vec![1, u.len() as u8];
            auth.extend_from_slice(u.as_bytes());
            auth.push(pw.len() as u8);
            auth.extend_from_slice(pw.as_bytes());
            s.write_all(&auth).await.map_err(io)?;
            let mut ok = [0u8; 2];
            s.read_exact(&mut ok).await.map_err(io)?;
            if ok[1] != 0 {
                return Err(None);
            }
        }
        _ => return Err(None),
    }
    let mut req = vec![5, 1, 0];
    let remote_dns = p.scheme == "socks5h";
    match host.parse::<std::net::IpAddr>() {
        Ok(std::net::IpAddr::V4(ip)) => {
            req.push(1);
            req.extend_from_slice(&ip.octets());
        }
        Ok(std::net::IpAddr::V6(ip)) => {
            req.push(4);
            req.extend_from_slice(&ip.octets());
        }
        Err(_) if remote_dns => {
            req.push(3);
            req.push(host.len() as u8);
            req.extend_from_slice(host.as_bytes());
        }
        Err(_) => match resolve(host, port).await? {
            std::net::IpAddr::V4(ip) => {
                req.push(1);
                req.extend_from_slice(&ip.octets());
            }
            std::net::IpAddr::V6(ip) => {
                req.push(4);
                req.extend_from_slice(&ip.octets());
            }
        },
    }
    req.extend_from_slice(&port.to_be_bytes());
    s.write_all(&req).await.map_err(io)?;
    let mut head = [0u8; 4];
    s.read_exact(&mut head).await.map_err(io)?;
    if head[0] != 5 || head[1] != 0 {
        return Err(None);
    }
    let skip = match head[3] {
        1 => 4,
        4 => 16,
        3 => {
            let mut n = [0u8; 1];
            s.read_exact(&mut n).await.map_err(io)?;
            n[0] as usize
        }
        _ => return Err(None),
    };
    let mut rest = vec![0u8; skip + 2];
    s.read_exact(&mut rest).await.map_err(io)?;
    Ok(())
}

async fn socks4<S: Io>(s: &mut S, p: &Proxy, host: &str, port: u16) -> Step<()> {
    let mut req = vec![4, 1];
    req.extend_from_slice(&port.to_be_bytes());
    let ip = match host.parse::<std::net::Ipv4Addr>() {
        Ok(ip) => Some(ip),
        Err(_) if p.scheme == "socks4a" => None,
        Err(_) => match resolve(host, port).await? {
            std::net::IpAddr::V4(ip) => Some(ip),
            std::net::IpAddr::V6(_) => return Err(None),
        },
    };
    req.extend_from_slice(&ip.map_or([0, 0, 0, 1], |ip| ip.octets()));
    req.extend_from_slice(p.username.as_deref().unwrap_or("").as_bytes());
    req.push(0);
    if ip.is_none() {
        req.extend_from_slice(host.as_bytes());
        req.push(0);
    }
    s.write_all(&req).await.map_err(io)?;
    let mut reply = [0u8; 8];
    s.read_exact(&mut reply).await.map_err(io)?;
    if reply[1] != 0x5A {
        return Err(None);
    }
    Ok(())
}

/// `websockets.http11.build_host`
fn build_host(host: &str, port: u16, secure: bool, always_port: bool) -> String {
    let h = if host.contains(':') {
        format!("[{host}]")
    } else {
        host.to_string()
    };
    if always_port || port != if secure { 443 } else { 80 } {
        format!("{h}:{port}")
    } else {
        h
    }
}

/// `CONNECT host:port` through an HTTP proxy: 2xx opens the tunnel.
async fn connect_tunnel<S: Io>(s: &mut S, p: &Proxy, host: &str, port: u16) -> Result<(), WsFailure> {
    let secure = port == 443;
    let mut req = format!(
        "CONNECT {} HTTP/1.1\r\nHost: {}\r\n",
        build_host(host, port, secure, true),
        build_host(host, port, secure, false)
    );
    if let (Some(u), Some(pw)) = (&p.username, &p.password) {
        let token = base64::engine::general_purpose::STANDARD.encode(format!("{u}:{pw}"));
        req.push_str(&format!("Proxy-Authorization: Basic {token}\r\n"));
    }
    req.push_str("\r\n");
    s.write_all(req.as_bytes())
        .await
        .map_err(|e| super::ws::io_failure(&e))?;
    let garbled = || {
        WsFailure::new(
            "InvalidProxyMessage",
            "did not receive a valid HTTP response from proxy",
            false,
        )
    };
    // The response head, byte by byte so nothing of the tunnel is read past it.
    let mut head = Vec::new();
    while !head.ends_with(b"\r\n\r\n") {
        let mut b = [0u8; 1];
        match s.read(&mut b).await {
            Ok(0) => return Err(garbled()),
            Ok(_) => head.push(b[0]),
            Err(e) => return Err(super::ws::io_failure(&e)),
        }
        if head.len() > 64 * 1024 {
            return Err(garbled());
        }
    }
    let text = String::from_utf8_lossy(&head);
    let status = text
        .lines()
        .next()
        .and_then(|l| l.strip_prefix("HTTP/1."))
        .and_then(|l| l.split(' ').nth(1))
        .and_then(|c| c.parse::<u16>().ok())
        .ok_or_else(garbled)?;
    if !(200..300).contains(&status) {
        return Err(WsFailure::new(
            "InvalidProxyStatus",
            format!("proxy rejected connection: HTTP {status}"),
            false,
        ));
    }
    Ok(())
}
