//! open_links.rs held to tests/fixtures/open_links.json (docs/starling-port/recorders/open_links.py, from Starling's
//! starling/open_links.py and Python 3.13's urllib.parse and ipaddress).

use starling_brain::open_links::urlparse::{IpAddress, ip_address, unquote, urlsplit};
use starling_brain::open_links::{INVALID, REFUSED, instant_link, link_error};
use serde_json::{Value, json};

fn fixture() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/open_links.json");
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

#[test]
fn instant_link_and_link_error_match() {
    let f = fixture();
    assert_eq!(f["refused"], json!(REFUSED));
    assert_eq!(f["invalid"], json!(INVALID));
    for c in f["links"].as_array().unwrap() {
        let name = c["name"].as_str().unwrap();
        assert_eq!(json!(instant_link(name)), c["instant_link"], "instant_link {name:?}");
        assert_eq!(json!(link_error(name)), c["link_error"], "link_error {name:?}");
    }
}

#[test]
fn urlsplit_matches() {
    for c in fixture()["urlsplit"].as_array().unwrap() {
        let url = c["url"].as_str().unwrap();
        match urlsplit(url) {
            Err(e) => assert!(c.get("error").is_some(), "{url:?}: Python split it, the port said {e}"),
            Ok(r) => {
                assert!(c.get("error").is_none(), "{url:?}: Python raised {}", c["error"]);
                assert_eq!(
                    json!([r.scheme, r.netloc, r.path, r.query, r.fragment]),
                    c["parts"],
                    "{url:?}"
                );
                assert_eq!(json!(r.username()), c["username"], "{url:?}");
                assert_eq!(json!(r.password()), c["password"], "{url:?}");
                assert_eq!(json!(r.hostname()), c["hostname"], "{url:?}");
                match r.port() {
                    Ok(p) => assert_eq!(json!(p), c["port"], "{url:?}"),
                    Err(_) => assert!(c.get("port_error").is_some(), "{url:?}: port {}", c["port"]),
                }
            }
        }
    }
}

#[test]
fn ip_address_matches() {
    for c in fixture()["ip_address"].as_array().unwrap() {
        let a = c["addr"].as_str().unwrap();
        match ip_address(a) {
            Err(_) => assert_eq!(c["error"], json!(true), "{a:?}"),
            Ok(ip) => {
                let (version, int, scope) = match &ip {
                    IpAddress::V4(v) => (4, format!("{v:x}"), None),
                    IpAddress::V6 { ip, scope_id } => (6, format!("{ip:x}"), scope_id.clone()),
                };
                assert_eq!(json!(version), c["version"], "{a:?}");
                assert_eq!(json!(int), c["int"], "{a:?}");
                assert_eq!(json!(scope), c["scope_id"], "{a:?}");
                assert_eq!(json!(ip.is_loopback()), c["is_loopback"], "{a:?}");
                let mapped = ip.ipv4_mapped().map(|m| format!("{m:x}"));
                assert_eq!(json!(mapped), c["ipv4_mapped"], "{a:?}");
            }
        }
    }
}

#[test]
fn unquote_matches() {
    for c in fixture()["unquote"].as_array().unwrap() {
        assert_eq!(json!(unquote(c[0].as_str().unwrap())), c[1], "{}", c[0]);
    }
}
