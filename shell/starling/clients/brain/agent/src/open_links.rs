//! Port of src/starling/open_links.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! URL rules for open. No DNS, network calls or application lookup.
//!
//! `link_error` is Starling's own Rust port (`starling_lines::links`), re-exported. This module adds what
//! open_links.py has beyond it (`instant_link`, the `SCHEME` and `_DOMAIN` tests) and [`urlparse`]: the parts of
//! Python's `urllib.parse` (`urlsplit` with `hostname`, `port`, `username`, `password`; `unquote`) and `ipaddress`
//! that config.py and redact.py read URLs with, rule for rule.

pub use starling_lines::links::{INVALID, REFUSED, link_error};
use starling_pycompat::text::{digit_value, lower};

/// `SCHEME.match(name)`: `^[a-zA-Z][a-zA-Z0-9+.-]*:`.
pub fn scheme_match(name: &str) -> bool {
    let b = name.as_bytes();
    if !b.first().is_some_and(u8::is_ascii_alphabetic) {
        return false;
    }
    let i = 1 + b[1..]
        .iter()
        .take_while(|c| c.is_ascii_alphanumeric() || matches!(c, b'+' | b'.' | b'-'))
        .count();
    b.get(i) == Some(&b':')
}

/// `_DOMAIN.fullmatch(domain)`: `(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}`, ASCII, any case.
pub fn domain_fullmatch(domain: &str) -> bool {
    let parts: Vec<&str> = domain.split('.').collect();
    let Some((tld, labels)) = parts.split_last() else {
        return false;
    };
    if labels.is_empty() || !(2..=63).contains(&tld.len()) || !tld.bytes().all(|c| c.is_ascii_alphabetic()) {
        return false;
    }
    labels.iter().all(|l| {
        let b = l.as_bytes();
        (1..=63).contains(&b.len())
            && b.iter().all(|c| c.is_ascii_alphanumeric() || *c == b'-')
            && b[0] != b'-'
            && b[b.len() - 1] != b'-'
    })
}

/// `str.isdecimal()` (false for the empty string).
fn is_decimal(s: &str) -> bool {
    !s.is_empty() && s.chars().all(|c| digit_value(c).is_some())
}

/// Recognize explicit schemes even when invalid, so the planner never retries them; a bare web address
/// ("example.com/x") gets https://.
pub fn instant_link(name: &str) -> Option<String> {
    let host = name.split(['/', '#', '?']).next().unwrap_or("");
    let (domain, port) = host.split_once(':').unwrap_or((host, ""));
    let low = lower(domain);
    // Preserve bundle identifiers and common local names such as Notes.app.
    let mut local =
        ["com.", "org.", "net.", "io."].iter().any(|p| low.starts_with(p)) && domain.matches('.').count() >= 2;
    local |= [".app", ".exe", ".txt", ".md", ".pdf", ".docx", ".xlsx"]
        .iter()
        .any(|s| low.ends_with(s));
    if !local && domain_fullmatch(domain) && (port.is_empty() || is_decimal(port)) {
        return Some(format!("https://{name}"));
    }
    if scheme_match(name) {
        return Some(name.to_string());
    }
    None
}

/// Python's `urllib.parse.urlsplit` and `unquote`, and `ipaddress.ip_address`, for the brain's URL checks.
pub mod urlparse {
    use starling_pycompat::text::{lower, nfkc_has_url_delimiter};

    /// `urlsplit(url)`: the five parts, as strings.
    #[derive(Debug, Clone, PartialEq, Eq, Default)]
    pub struct SplitResult {
        pub scheme: String,
        pub netloc: String,
        pub path: String,
        pub query: String,
        pub fragment: String,
    }

    /// `str.partition(sep)`: (before, found, after).
    fn partition(s: &str, sep: char) -> (&str, bool, &str) {
        match s.split_once(sep) {
            Some((a, b)) => (a, true, b),
            None => (s, false, ""),
        }
    }

    /// `str.rpartition(sep)`.
    fn rpartition(s: &str, sep: char) -> (&str, bool, &str) {
        match s.rsplit_once(sep) {
            Some((a, b)) => (a, true, b),
            None => ("", false, s),
        }
    }

    impl SplitResult {
        /// `_userinfo`.
        fn userinfo(&self) -> (Option<String>, Option<String>) {
            let (userinfo, have_info, _) = rpartition(&self.netloc, '@');
            if !have_info {
                return (None, None);
            }
            let (user, have_password, password) = partition(userinfo, ':');
            (Some(user.to_string()), have_password.then(|| password.to_string()))
        }

        /// `_hostinfo`: (hostname, port) as written.
        fn hostinfo(&self) -> (String, Option<String>) {
            let (_, _, hostinfo) = rpartition(&self.netloc, '@');
            let (_, have_open_br, bracketed) = partition(hostinfo, '[');
            let (hostname, port) = if have_open_br {
                let (hostname, _, port) = partition(bracketed, ']');
                let (_, _, port) = partition(port, ':');
                (hostname, port)
            } else {
                let (hostname, _, port) = partition(hostinfo, ':');
                (hostname, port)
            };
            (hostname.to_string(), (!port.is_empty()).then(|| port.to_string()))
        }

        pub fn username(&self) -> Option<String> {
            self.userinfo().0
        }

        pub fn password(&self) -> Option<String> {
            self.userinfo().1
        }

        /// The host, lowercased (a scoped IPv6 address keeps its zone's case), or None when empty.
        pub fn hostname(&self) -> Option<String> {
            let (hostname, _) = self.hostinfo();
            if hostname.is_empty() {
                return None;
            }
            let (host, percent, zone) = partition(&hostname, '%');
            Some(format!("{}{}{zone}", lower(host), if percent { "%" } else { "" }))
        }

        /// `port`: None when the URL names none; Python's ValueError for one that is not a number 0-65535.
        pub fn port(&self) -> Result<Option<u32>, String> {
            let (_, port) = self.hostinfo();
            let Some(port) = port else { return Ok(None) };
            if !port.bytes().all(|b| b.is_ascii_digit()) || !port.is_ascii() {
                return Err(format!(
                    "Port could not be cast to integer value as {}",
                    starling_pycompat::text::repr(&port)
                ));
            }
            if port.len() > 4_300 {
                // int() refuses more than 4,300 digits (sys.int_info.default_max_str_digits).
                return Err("Exceeds the limit (4300 digits) for integer string conversion".into());
            }
            let digits = port.trim_start_matches('0');
            if digits.len() > 5 {
                return Err("Port out of range 0-65535".into());
            }
            let value: u32 = digits.parse().unwrap_or(0);
            if value > 65535 {
                return Err("Port out of range 0-65535".into());
            }
            Ok(Some(value))
        }
    }

    fn scheme_char(c: char) -> bool {
        c.is_ascii_alphanumeric() || matches!(c, '+' | '-' | '.')
    }

    /// `urllib.parse.urlsplit(url)`; Err is the ValueError's text.
    pub fn urlsplit(url: &str) -> Result<SplitResult, String> {
        // Only lstrip url as some applications rely on preserving trailing space.
        let url: String = url
            .trim_start_matches(|c: char| c <= ' ')
            .chars()
            .filter(|c| !matches!(c, '\t' | '\r' | '\n'))
            .collect();
        let mut out = SplitResult::default();
        let mut rest = url.as_str();
        if let Some(i) = rest.find(':')
            && i > 0
            && rest.as_bytes()[0].is_ascii_alphabetic()
            && rest[..i].chars().all(scheme_char)
        {
            out.scheme = rest[..i].to_ascii_lowercase();
            rest = &rest[i + 1..];
        }
        if let Some(after) = rest.strip_prefix("//") {
            let end = after.find(['/', '?', '#']).unwrap_or(after.len());
            let netloc = &after[..end];
            let (open, close) = (netloc.contains('['), netloc.contains(']'));
            if open != close {
                return Err("Invalid IPv6 URL".into());
            }
            if open && close {
                check_bracketed_netloc(netloc)?;
            }
            out.netloc = netloc.to_string();
            rest = &after[end..];
        }
        if let Some((a, b)) = rest.split_once('#') {
            out.fragment = b.to_string();
            rest = a;
        }
        if let Some((a, b)) = rest.split_once('?') {
            out.query = b.to_string();
            rest = a;
        }
        out.path = rest.to_string();
        check_netloc(&out.netloc)?;
        Ok(out)
    }

    /// `_checknetloc`: a non-ASCII netloc whose NFKC form gains a delimiter.
    fn check_netloc(netloc: &str) -> Result<(), String> {
        if netloc.is_empty() || netloc.is_ascii() {
            return Ok(());
        }
        if netloc
            .chars()
            .filter(|c| !matches!(c, '@' | ':' | '#' | '?'))
            .any(nfkc_has_url_delimiter)
        {
            return Err(format!(
                "netloc '{netloc}' contains invalid characters under NFKC normalization"
            ));
        }
        Ok(())
    }

    /// `_check_bracketed_netloc`.
    fn check_bracketed_netloc(netloc: &str) -> Result<(), String> {
        let (_, _, host_port) = rpartition(netloc, '@');
        let (before, have_open_br, bracketed) = partition(host_port, '[');
        let hostname = if have_open_br {
            if !before.is_empty() {
                return Err("Invalid IPv6 URL".into());
            }
            let (hostname, _, port) = partition(bracketed, ']');
            if !port.is_empty() && !port.starts_with(':') {
                return Err("Invalid IPv6 URL".into());
            }
            hostname
        } else {
            partition(host_port, ':').0
        };
        check_bracketed_host(hostname)
    }

    /// `_check_bracketed_host`: an IPvFuture (`\A[vV][a-fA-F0-9]+\..+\Z`), else an IPv6 address.
    fn check_bracketed_host(hostname: &str) -> Result<(), String> {
        if let Some(rest) = hostname.strip_prefix(['v', 'V']) {
            let n = rest.bytes().take_while(u8::is_ascii_hexdigit).count();
            let ok = n > 0
                && rest[n..]
                    .strip_prefix('.')
                    .is_some_and(|t| !t.is_empty() && !t.contains('\n'));
            return if ok {
                Ok(())
            } else {
                Err("IPvFuture address is invalid".into())
            };
        }
        match ip_address(hostname)? {
            IpAddress::V4(_) => Err("An IPv4 address cannot be in brackets".into()),
            IpAddress::V6 { .. } => Ok(()),
        }
    }

    /// `ipaddress.ip_address(s)`.
    #[derive(Debug, Clone, PartialEq, Eq)]
    pub enum IpAddress {
        V4(u32),
        V6 { ip: u128, scope_id: Option<String> },
    }

    impl IpAddress {
        /// `ipv4_mapped` of an IPv6 address (::ffff:a.b.c.d).
        pub fn ipv4_mapped(&self) -> Option<u32> {
            match self {
                IpAddress::V6 { ip, .. } if ip >> 32 == 0xFFFF => Some(*ip as u32),
                _ => None,
            }
        }

        /// `is_loopback` (Python 3.13: an IPv4-mapped address is loopback when its IPv4 address is).
        pub fn is_loopback(&self) -> bool {
            match self {
                IpAddress::V4(ip) => ip >> 24 == 127,
                IpAddress::V6 { ip, .. } => match self.ipv4_mapped() {
                    Some(v4) => v4 >> 24 == 127,
                    None => *ip == 1,
                },
            }
        }
    }

    /// `IPv4Address(s)`: four decimal octets, ASCII digits, no leading zeros.
    pub fn ipv4(s: &str) -> Result<u32, String> {
        if s.is_empty() {
            return Err("Address cannot be empty".into());
        }
        let octets: Vec<&str> = s.split('.').collect();
        if octets.len() != 4 {
            return Err(format!("Expected 4 octets in {}", starling_pycompat::text::repr(s)));
        }
        let mut ip = 0u32;
        for o in octets {
            let ok = !o.is_empty()
                && o.len() <= 3
                && o.bytes().all(|b| b.is_ascii_digit())
                && (o == "0" || !o.starts_with('0'));
            let v: u32 = if ok { o.parse().unwrap_or(256) } else { 256 };
            if v > 255 {
                return Err(format!("Invalid octet in {}", starling_pycompat::text::repr(s)));
            }
            ip = ip << 8 | v;
        }
        Ok(ip)
    }

    /// `IPv6Address(s)`, with an optional `%scope`.
    pub fn ipv6(s: &str) -> Result<(u128, Option<String>), String> {
        let bad = || format!("Invalid IPv6 address {}", starling_pycompat::text::repr(s));
        let (addr, scope) = match s.split_once('%') {
            None => (s, None),
            Some((a, z)) if !z.is_empty() && !z.contains('%') => (a, Some(z.to_string())),
            Some(_) => return Err(bad()),
        };
        if addr.is_empty() || addr.chars().count() > 45 {
            return Err(bad());
        }
        let mut parts: Vec<String> = addr.split(':').map(str::to_string).collect();
        if parts.len() < 3 {
            return Err(bad());
        }
        if parts.last().is_some_and(|p| p.contains('.')) {
            let v4 = ipv4(&parts.pop().unwrap_or_default()).map_err(|_| bad())?;
            parts.push(format!("{:x}", v4 >> 16 & 0xFFFF));
            parts.push(format!("{:x}", v4 & 0xFFFF));
        }
        if parts.len() > 9 {
            return Err(bad());
        }
        let mut skip = None;
        for (i, p) in parts.iter().enumerate().take(parts.len() - 1).skip(1) {
            if p.is_empty() {
                if skip.is_some() {
                    return Err(bad());
                }
                skip = Some(i);
            }
        }
        let n = parts.len();
        let (hi, lo, skipped) = match skip {
            Some(i) => {
                let (mut hi, mut lo) = (i, n - i - 1);
                if parts[0].is_empty() {
                    hi -= 1;
                    if hi > 0 {
                        return Err(bad());
                    }
                }
                if parts[n - 1].is_empty() {
                    lo -= 1;
                    if lo > 0 {
                        return Err(bad());
                    }
                }
                if hi + lo >= 8 {
                    return Err(bad());
                }
                (hi, lo, 8 - (hi + lo))
            }
            None => {
                if n != 8 || parts[0].is_empty() || parts[7].is_empty() {
                    return Err(bad());
                }
                (8, 0, 0)
            }
        };
        let hextet = |p: &str| -> Result<u128, String> {
            if p.is_empty() || p.len() > 4 || !p.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Err(bad());
            }
            u128::from_str_radix(p, 16).map_err(|_| bad())
        };
        let mut ip: u128 = 0;
        for p in &parts[..hi] {
            ip = ip << 16 | hextet(p)?;
        }
        ip = if skipped >= 8 { 0 } else { ip << (16 * skipped) };
        for p in &parts[n - lo..] {
            ip = ip << 16 | hextet(p)?;
        }
        Ok((ip, scope))
    }

    /// `ipaddress.ip_address(s)`: IPv4, else IPv6.
    pub fn ip_address(s: &str) -> Result<IpAddress, String> {
        if let Ok(v4) = ipv4(s) {
            return Ok(IpAddress::V4(v4));
        }
        if let Ok((ip, scope_id)) = ipv6(s) {
            return Ok(IpAddress::V6 { ip, scope_id });
        }
        Err(format!(
            "{} does not appear to be an IPv4 or IPv6 address",
            starling_pycompat::text::repr(s)
        ))
    }

    /// `urllib.parse.unquote(s)` (UTF-8, errors="replace"): each run of ASCII characters has its %XX escapes
    /// decoded together; other characters stay.
    pub fn unquote(s: &str) -> String {
        if !s.contains('%') {
            return s.to_string();
        }
        let mut out = String::new();
        let mut rest = s;
        while !rest.is_empty() {
            let ascii = rest.bytes().take_while(u8::is_ascii).count();
            if ascii == 0 {
                let other = rest.find(|c: char| c.is_ascii()).unwrap_or(rest.len());
                out.push_str(&rest[..other]);
                rest = &rest[other..];
                continue;
            }
            out.push_str(&String::from_utf8_lossy(&unquote_bytes(&rest[..ascii])));
            rest = &rest[ascii..];
        }
        out
    }

    fn unquote_bytes(run: &str) -> Vec<u8> {
        let mut bits = run.split('%');
        let mut out = bits.next().unwrap_or("").as_bytes().to_vec();
        for item in bits {
            let b = item.as_bytes();
            match (b.first().and_then(hex), b.get(1).and_then(hex)) {
                (Some(hi), Some(lo)) => {
                    out.push(hi << 4 | lo);
                    out.extend_from_slice(&b[2..]);
                }
                _ => {
                    out.push(b'%');
                    out.extend_from_slice(b);
                }
            }
        }
        out
    }

    fn hex(b: &u8) -> Option<u8> {
        (*b as char).to_digit(16).map(|d| d as u8)
    }
}
