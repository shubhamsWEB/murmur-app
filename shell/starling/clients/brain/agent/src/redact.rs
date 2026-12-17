//! Port of src/starling/redact.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Scrub credentials from text before it is shown or logged.
//!
//! Provider gateways sometimes echo the request back in an error: the key in a
//! `?key=` query, an `Authorization: Bearer ...` header, or the raw key in a
//! message. `redact` replaces every configured key value (the env vars the brain
//! reads keys from) and common token shapes with `[redacted]`, and keeps the rest
//! (status codes, error types, plain messages) so errors stay useful.
//!
//! The environment is the process's, read at each call as the Python reads `os.environ`; the `*_in` functions take
//! an explicit [`Env`] (tests, or an app that keeps its keys elsewhere). The macOS and Windows system proxy setting
//! (urllib's fallback when no `*_proxy` variable is set) is what the embedding app hands [`set_system_proxies`].

use std::collections::BTreeSet;
use std::sync::{Mutex, OnceLock};

use starling_pycompat::pattern::Flags;
use starling_pycompat::re::{PyRe, group};
use starling_pycompat::text::{len, prefix, squash, strip, suffix};

use crate::config::{DEFAULT_KEY_ENVS, Env};
use crate::open_links::urlparse::{unquote, urlsplit};

pub const MARK: &str = "[redacted]";

/// Env var names that hold keys, beyond the defaults in config.DEFAULT_KEY_ENVS.
/// Config.set_key_env adds names chosen with --key-env or a config file.
static EXTRA_ENVS: Mutex<BTreeSet<String>> = Mutex::new(BTreeSet::new());
const SECRET_SUFFIXES: [&str; 4] = ["_API_KEY", "_KEY", "_TOKEN", "_SECRET"];
/// Shorter values are not keys and would scrub ordinary words.
const MIN_SECRET_LEN: usize = 8;

/// Auth schemes beyond Bearer/Basic (compat gateways echo these back): after
/// `Authorization:` the token is the word AFTER the scheme, not the scheme itself.
const AUTH_SCHEMES: &str =
    r"(?:Token|ApiKey|API-Key|OAuth|Digest|Negotiate|Hawk|Mutual|HOBA|MAC|HMAC|AWS4-HMAC-SHA256|SCRAM-SHA-[0-9]+)";

/// redact() looks at this much of a text and drops the rest: errors are cut to
/// a few hundred characters by every caller, and a provider's whole error body
/// must not cost the brain seconds.
pub const MAX_SCAN: usize = 64 * 1024;

const LONG_PIECE: usize = 16; // a key's random part; model ids, UUIDs and dates split shorter
const BASE64_MIN: usize = 20; // alphanumerics in a base64 secret (AWS: 40, Azure AccountKey: 86)

/// The system proxy URLs the embedding app reports (macOS System Settings, Windows Internet Options).
static SYSTEM_PROXIES: Mutex<Vec<String>> = Mutex::new(Vec::new());

fn ci() -> Flags {
    Flags {
        ignore_case: true,
        ..Flags::default()
    }
}

#[derive(Clone, Copy)]
enum Repl {
    /// `\1 [redacted]`
    Group1Space,
    /// `\1[redacted]`
    Group1,
    /// `[redacted]`
    Mark,
}

struct Res {
    token: PyRe,
    patterns: Vec<(PyRe, Repl)>,
    keyish_run: PyRe,
    support_id: PyRe,
    id_label: PyRe,
    url: PyRe,
}

fn res() -> &'static Res {
    static R: OnceLock<Res> = OnceLock::new();
    R.get_or_init(|| Res {
        // `\S+` (pycompat translates the class form).
        token: PyRe::plain(r"[^\s]+"),
        patterns: vec![
            // Authorization: Bearer <token>, Basic <token>
            (PyRe::new(r"\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=\-]{6,}", ci()), Repl::Group1Space),
            // Authorization: <scheme> <token> — scrub the token, keep the scheme word, so
            // the value pattern below cannot eat the scheme and leave the token plain.
            (
                PyRe::new(
                    &format!(r#"(authorization"?\s*[:=]\s*"?{AUTH_SCHEMES}\s+)[^\s"',;&}}]{{6,}}"#),
                    ci(),
                ),
                Repl::Group1,
            ),
            // Authorization: a scheme not listed above. An unknown scheme cannot be
            // told apart from the token, so nothing of the value survives (checking
            // only the first word let a long scheme be eaten and its token stay).
            (
                PyRe::new(
                    &format!(r#"(authorization"?\s*[:=]\s*"?)(?!\s*(?:(?:Bearer|Basic)|{AUTH_SCHEMES})\b)[^\r\n"']+"#),
                    ci(),
                ),
                Repl::Group1,
            ),
            // ?key=... &api_key=... &access_token=..., and the signature of a signed
            // URL (?sig=... in Azure SAS, X-Amz-Signature / X-Goog-Signature): anyone
            // holding a signed URL can use it until it expires.
            (
                PyRe::new(
                    concat!(
                        r"([?&;](?:key|api[_-]?key|apikey|access[_-]?token|token|secret|sig|signature",
                        r"|x-amz-signature|x-amz-security-token|x-amz-credential|x-goog-signature|x-goog-credential)=)",
                        r#"[^&\s"'<>]+"#,
                    ),
                    ci(),
                ),
                Repl::Group1,
            ),
            // api-key: ..., x-api-key=..., "api_key": "...", Authorization: <raw token>
            (
                PyRe::new(
                    &format!(
                        r#"((?:x-goog-api-key|x-api-key|api[_-]?key|access[_-]?token|authorization)"?\s*[:=]\s*"?)(?!Bearer\b|Basic\b|{AUTH_SCHEMES}\b)[^\s"',;&}}]{{6,}}"#
                    ),
                    ci(),
                ),
                Repl::Group1,
            ),
            // Signature=... outside a query (AWS SigV4 "Authorization: ... Signature=<hex>"
            // quoted in a message), and Azure connection-string secrets: AccountKey=,
            // SharedAccessKey=, SharedAccessSignature=. Base64 values hold "/", "+" and
            // "=", so the value runs to the next separator, not the next non-word.
            (
                PyRe::new(
                    r#"(\b(?:signature|accountkey|sharedaccesskey|sharedaccesssignature)"?\s*=\s*"?)[^\s"',;&}]{6,}"#,
                    ci(),
                ),
                Repl::Group1,
            ),
            // OpenAI, OpenRouter, Anthropic, DashScope style: sk-..., sk-or-v1-..., sk-ant-...
            (PyRe::plain(r"\bsk-[A-Za-z0-9_\-]{8,}"), Repl::Mark),
            // Slack tokens: xoxb- (bot), xoxp- (user), xoxa-, xoxo-, xoxs-, xoxr-
            (PyRe::plain(r"\bxox[abposr]-[A-Za-z0-9\-]{8,}"), Repl::Mark),
            // Vercel AI Gateway keys
            (PyRe::plain(r"\bvck_[A-Za-z0-9_\-]{16,}"), Repl::Mark),
            // Google API keys
            (PyRe::plain(r"\bAIza[0-9A-Za-z_\-]{30,}"), Repl::Mark),
            // JWTs: three base64url segments, the first carrying the {"alg"... header (eyJ...)
            (
                PyRe::plain(r"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}"),
                Repl::Mark,
            ),
        ],
        // A run of key characters, or one with a "****" mask in it (a server echoing
        // part of a key: "gsk_ab12****************wxyz"). "+", "/" and "=" belong to
        // the run too: a base64 secret (an Azure AccountKey, an AWS secret key) must be
        // scrubbed whole, not in pieces around each "/" with half of it left visible.
        keyish_run: PyRe::plain(r"(?<![A-Za-z0-9_\-*+/=])[A-Za-z0-9_\-*+/=]{12,}(?![A-Za-z0-9_\-*+/=])"),
        // Ids a user quotes to a provider's support: never secrets, always kept.
        // OpenAI and Anthropic request ids (req_...), OpenRouter generation ids (gen-...).
        support_id: PyRe::new(r"(?:req_|gen-)[A-Za-z0-9]", ci()),
        // A value right after one of these labels is a request or trace id (cf-ray
        // "8f1a2b3c4d5e6f70-CDG", a 32-hex trace id), however random it looks.
        id_label: PyRe::new(
            concat!(
                r"\b(?:request[\s_-]?id|cf[\s_-]?ray|trace[\s_-]?id|trace|correlation[\s_-]?id)",
                r#"["']?\s*(?:[:=]|is)?\s*["'`(]?\s*$"#,
            ),
            ci(),
        ),
        // A URL runs to the next space or quote. Parentheses belong to it ("/v1/x(y)"
        // is one path) except the closing ones it did not open, which close the text
        // around it: "(see https://h/x)" keeps its ")".
        url: PyRe::plain(r#"\b[A-Za-z][A-Za-z0-9+.\-]*://[^\s'"<>]+"#),
    })
}

/// `user:password@` in a URL (a proxy URL in a connection error). The
/// password may hold "/" or "@", so scrub from the first :// to the last "@"
/// of the whitespace-free token; the host and port after it stay readable.
fn scrub_url_credentials(token: &str) -> String {
    let Some(start) = token.find("://") else {
        return token.to_string();
    };
    match token.rfind('@') {
        Some(at) if at >= start + 3 => format!("{}://{MARK}{}", &token[..start], &token[at..]),
        _ => token.to_string(),
    }
}

/// A name with a secret's suffix (`_API_KEY`, `_KEY`, `_TOKEN`, `_SECRET`), upper case.
pub fn secret_suffix(upper_name: &str) -> bool {
    SECRET_SUFFIXES.iter().any(|s| upper_name.ends_with(s))
}

/// Murmur: key values the app handed over (from its Keychain or Credential Manager, not the environment).
static APP_SECRETS: Mutex<BTreeSet<String>> = Mutex::new(BTreeSet::new());

/// Murmur: scrub `value` (a key the app handed over) from errors and logs too, as the environment's keys are.
pub fn remember_secret(value: &str) {
    let v = value.trim();
    if len(v) >= MIN_SECRET_LEN {
        APP_SECRETS
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(v.to_string());
    }
}

/// Treat env var `name` as holding a secret from now on.
pub fn remember_env(name: &str) {
    if !name.is_empty() {
        EXTRA_ENVS
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(name.to_string());
    }
}

/// Forget the names [`remember_env`] added (tests: the Python's tests clear `_extra_envs`).
#[doc(hidden)]
pub fn forget_remembered_envs() {
    EXTRA_ENVS.lock().unwrap_or_else(|e| e.into_inner()).clear();
}

/// The system proxy setting's URLs (what urllib reads on macOS and Windows when no `*_proxy` variable is set).
pub fn set_system_proxies(urls: Vec<String>) {
    *SYSTEM_PROXIES.lock().unwrap_or_else(|e| e.into_inner()) = urls;
}

fn secret_env_names(env: &Env) -> BTreeSet<String> {
    let mut names: BTreeSet<String> = DEFAULT_KEY_ENVS
        .iter()
        .flat_map(|(_, envs)| envs.iter().map(|n| n.to_string()))
        .collect();
    names.extend(EXTRA_ENVS.lock().unwrap_or_else(|e| e.into_inner()).iter().cloned());
    for k in env.names() {
        let up = k.to_uppercase();
        if SECRET_SUFFIXES.iter().any(|s| up.ends_with(s)) {
            names.insert(k.to_string());
        }
    }
    names
}

/// Longest first; equal lengths in a fixed order (Python's set order is arbitrary there).
fn longest_first(values: BTreeSet<String>) -> Vec<String> {
    let mut v: Vec<String> = values.into_iter().collect();
    v.sort_by_key(|s| std::cmp::Reverse(len(s)));
    v
}

/// Values of every key env var that is set, longest first.
pub fn configured_secrets() -> Vec<String> {
    configured_secrets_in(&Env::process())
}

pub fn configured_secrets_in(env: &Env) -> Vec<String> {
    let mut values: BTreeSet<String> = secret_env_names(env)
        .iter()
        .map(|n| env.get(n).unwrap_or("").to_string())
        .filter(|v| len(v) >= MIN_SECRET_LEN)
        .collect();
    values.extend(APP_SECRETS.lock().unwrap_or_else(|e| e.into_inner()).iter().cloned());
    longest_first(values)
}

/// `urllib.request.getproxies()`: the `*_proxy` variables (lowercase ones win), else the system setting.
pub fn getproxies_in(env: &Env) -> Vec<(String, String)> {
    let mut proxies: Vec<(String, String)> = vec![];
    let set = |proxies: &mut Vec<(String, String)>, k: String, v: String| match proxies.iter_mut().find(|p| p.0 == k) {
        Some(p) => p.1 = v,
        None => proxies.push((k, v)),
    };
    let mut environment = vec![];
    for (name, value) in env.items() {
        let chars: Vec<char> = name.chars().collect();
        let n = chars.len();
        // fast screen underscore position before more expensive case-folding
        if n > 5
            && chars[n - 6] == '_'
            && starling_pycompat::text::lower(&chars[n - 5..].iter().collect::<String>()) == "proxy"
        {
            let proxy_name = starling_pycompat::text::lower(&chars[..n - 6].iter().collect::<String>());
            environment.push((name.to_string(), value.to_string(), proxy_name.clone()));
            if !value.is_empty() {
                set(&mut proxies, proxy_name, value.to_string());
            }
        }
    }
    // CVE-2016-1000110: a CGI script forgets HTTP_PROXY (the lowercase one still counts below).
    if env.get("REQUEST_METHOD").is_some() {
        proxies.retain(|p| p.0 != "http");
    }
    for (name, value, proxy_name) in environment {
        if name.ends_with("_proxy") {
            if !value.is_empty() {
                set(&mut proxies, proxy_name, value);
            } else {
                proxies.retain(|p| p.0 != proxy_name);
            }
        }
    }
    if proxies.is_empty() && !cfg!(target_os = "linux") {
        let system = SYSTEM_PROXIES.lock().unwrap_or_else(|e| e.into_inner()).clone();
        return system.into_iter().map(|u| (String::new(), u)).collect();
    }
    proxies
}

/// Passwords in the proxies this process would use (the *_PROXY env vars,
/// else the system setting), raw and percent-decoded, so an error that
/// quotes one outside a URL is still scrubbed.
pub fn proxy_passwords() -> Vec<String> {
    proxy_passwords_in(&Env::process())
}

pub fn proxy_passwords_in(env: &Env) -> Vec<String> {
    let mut out = BTreeSet::new();
    for (_, url) in getproxies_in(env) {
        let target = if url.contains("://") {
            url.clone()
        } else {
            format!("//{url}")
        };
        let Ok(parts) = urlsplit(&target) else { continue };
        if let Some(password) = parts.password().filter(|p| !p.is_empty()) {
            out.insert(unquote(&password));
            out.insert(password);
        }
    }
    out.into_iter().collect()
}

/// `text` with configured key values, the passwords of the proxies in use,
/// `extra` values, URL credentials and token shapes scrubbed.
pub fn redact(text: &str, extra: &[&str]) -> String {
    redact_in(text, extra, &Env::process())
}

pub fn redact_in(text: &str, extra: &[&str], env: &Env) -> String {
    if text.is_empty() {
        return String::new();
    }
    let mut text = prefix(text, MAX_SCAN).to_string();
    // Longest first across ALL sources: replacing a short prefix value first
    // would leave the tail of a longer secret it prefixes visible.
    let mut values: BTreeSet<String> = configured_secrets_in(env).into_iter().collect();
    for v in proxy_passwords_in(env)
        .iter()
        .map(String::as_str)
        .chain(extra.iter().copied())
    {
        if !v.is_empty() && len(v) >= MIN_SECRET_LEN {
            values.insert(v.to_string());
        }
    }
    for value in longest_first(values) {
        if text.contains(&value) {
            text = text.replace(&value, MARK);
        }
    }
    let r = res();
    if text.contains("://") {
        text = r.token.sub(&text, 0, |c| scrub_url_credentials(group(c, 0)));
    }
    for (pattern, repl) in &r.patterns {
        text = pattern.sub(&text, 0, |c| match repl {
            Repl::Group1Space => format!("{} {MARK}", group(c, 1)),
            Repl::Group1 => format!("{}{MARK}", group(c, 1)),
            Repl::Mark => MARK.to_string(),
        });
    }
    text
}

/// A piece of a token (between "-", "_" and "*") that looks like the random
/// part of a key: long, letters and digits mixed, many distinct characters.
/// Words, numbers, dates, UUID groups and model-id parts never are.
fn looks_random(piece: &str) -> bool {
    if len(piece) < LONG_PIECE {
        return false;
    }
    // The runs scanned here are ASCII, where str.isdigit() and str.isalpha() are these.
    let digits = piece.chars().filter(char::is_ascii_digit).count();
    let letters = piece.chars().filter(char::is_ascii_alphabetic).count();
    let distinct: BTreeSet<char> = piece.chars().collect();
    digits >= 2 && letters >= 2 && distinct.len() >= 10
}

/// A run with "+", "/" or "=" that reads as one base64 secret: its letters
/// and digits together look random, and the kind of character (lower, upper,
/// digit) changes often, as it does in random base64 (about every other
/// character) and not in a path of words ("/v1beta/models/gemini-2/x").
fn looks_base64(run: &str) -> bool {
    let compact: String = run.chars().filter(char::is_ascii_alphanumeric).collect();
    if len(&compact) < BASE64_MIN || !looks_random(&compact) {
        return false;
    }
    let kinds: Vec<char> = compact
        .chars()
        .map(|c| {
            if c.is_ascii_digit() {
                'd'
            } else if c.is_ascii_uppercase() {
                'u'
            } else {
                'l'
            }
        })
        .collect();
    let switches = kinds.windows(2).filter(|w| w[0] != w[1]).count();
    switches as f64 >= 0.3 * len(&compact) as f64
}

fn is_support_id(run: &str, text: &str, start: usize) -> bool {
    let r = res();
    if r.support_id.match_(run).is_some() {
        return true;
    }
    // match.string[max(0, match.start() - 40) : match.start()], in characters.
    let head = &text[..start];
    let before = suffix(head, len(head).saturating_sub(40));
    r.id_label.is_search(before)
}

fn scrub_keyish(run: &str, text: &str, start: usize) -> String {
    if is_support_id(run, text, start) {
        return run.to_string();
    }
    if run.contains("****") && run.chars().any(|c| c.is_ascii_alphanumeric()) {
        return MARK.into(); // a masked key: what is left of it still identifies it
    }
    if run.split(['-', '_', '*', '+', '/', '=']).any(looks_random) {
        return MARK.into();
    }
    if run.contains(['+', '/', '=']) && looks_base64(run) {
        return MARK.into();
    }
    run.to_string()
}

/// `text` with key-like tokens of no known shape scrubbed: a run of
/// letters, digits, "-" and "_" holding a long random-looking piece, a base64
/// secret (with "+", "/" or "="), or a key with a "****" mask. Request and
/// trace ids a user needs for support (req_..., gen-..., the value after
/// "request id", "cf-ray" or "trace id") are kept. For text a provider wrote about a failed call, where a
/// key the patterns in `redact` do not know may be echoed whole or in part;
/// words, paths, hosts, model ids and UUIDs are left as they are.
pub fn scrub_long_tokens(text: &str) -> String {
    if text.is_empty() {
        return String::new();
    }
    let text = prefix(text, MAX_SCAN);
    res().keyish_run.sub(text, 0, |c| {
        let m = c.get(0).map_or((0, ""), |m| (m.start(), m.as_str()));
        scrub_keyish(m.1, text, m.0)
    })
}

/// `redact`, then `scrub_long_tokens`: for a provider's error message.
pub fn redact_provider_text(text: &str, extra: &[&str]) -> String {
    scrub_long_tokens(&redact(text, extra))
}

pub fn redact_provider_text_in(text: &str, extra: &[&str], env: &Env) -> String {
    scrub_long_tokens(&redact_in(text, extra, env))
}

/// Where `url` (as _URL matched it) really ends: at a ")" that closes a
/// parenthesis opened before the URL, at a "(" the URL never closes (it
/// starts the text after the URL: "https://h/v1(retry 2)"), at a "(" or
/// ")" in the host, and before trailing sentence punctuation. A byte offset.
fn url_end(url: &str) -> usize {
    let mut end = url.len();
    // A host never holds "(" or ")": "https://h:8443(proxy)" ends at the "(".
    let host_start = url.find("://").map_or(2, |i| i + 3);
    let host_end = url[host_start..].find(['/', '?', '#']).map_or(end, |j| host_start + j);
    if let Some(j) = url[host_start..host_end].find(['(', ')']) {
        end = host_start + j;
    }
    let mut open_at: Vec<usize> = vec![];
    for (i, ch) in url[..end].char_indices() {
        if ch == '(' {
            open_at.push(i);
        } else if ch == ')' && open_at.pop().is_none() {
            // closes a "(" before the URL: the URL ends here
            end = i;
            break;
        }
    }
    if let Some(&first) = open_at.first()
        && first < end
    {
        end = first;
    }
    while end > 0 && url[..end].ends_with(['.', ',', ';', ':', '!', '?']) {
        end -= 1;
    }
    end
}

/// A URL cut to scheme://host[:port]: no user, password, path or query.
/// Text after the URL's real end (a ")" it did not open) is kept as is.
fn url_origin(whole: &str) -> String {
    let end = url_end(whole);
    let (url, tail) = (&whole[..end], &whole[end..]);
    let tail = if !tail.is_empty() && tail.contains("://") {
        // The tail is outside the URL but may hold another one after a ")".
        res().url.sub(tail, 0, |c| url_origin(group(c, 0)))
    } else {
        tail.to_string()
    };
    let mut url = url.to_string();
    let scheme_end = url.find("://");
    let at = url.rfind('@');
    if let (Some(s), Some(a)) = (scheme_end, at)
        && a > s
    {
        // user:password@ (already scrubbed by redact) is dropped
        url = format!("{}{}", &url[..s + 3], &url[a + 1..]);
    }
    let Ok(parts) = urlsplit(&url) else {
        return format!("[url]{tail}");
    };
    let (Some(host), Ok(port)) = (parts.hostname(), parts.port()) else {
        return format!("[url]{tail}");
    };
    let rest = if !parts.path.trim_matches('/').is_empty() || !parts.query.is_empty() || !parts.fragment.is_empty() {
        "/…"
    } else {
        ""
    };
    let port = match port {
        Some(p) if p != 0 => format!(":{p}"),
        _ => String::new(),
    };
    format!("{}://{host}{port}{rest}{tail}", parts.scheme)
}

/// The default `limit` of [`error_text`].
pub const ERROR_TEXT_LIMIT: usize = 300;

/// One line that names what went wrong, safe to show and log. `name` is the exception's type name (Python's
/// `type(exc).__name__`: "ConnectError", "ReadTimeout", "ProviderError", "JSONDecodeError" ...), `message` its text
/// (`str(exc)`), `request_host` the host of the request it carries, if any.
///
/// Keys, proxy passwords and token shapes are scrubbed (`redact`) before the
/// text is cut, so a key is never left half visible at the limit; every URL is
/// cut to its scheme and host, so a path or query that carries a key never
/// shows; a network error that names no host gets the host it was talking to;
/// a reply that was not JSON says so. Line breaks become spaces.
pub fn error_text(name: &str, message: &str, request_host: Option<&str>, limit: usize) -> String {
    error_text_in(name, message, request_host, limit, &Env::process())
}

pub fn error_text_in(name: &str, message: &str, request_host: Option<&str>, limit: usize, env: &Env) -> String {
    let mut detail = strip(message).to_string();
    if name == "JSONDecodeError" {
        detail = format!("the reply was not valid JSON ({detail})");
    }
    let mut text = if name == "ProviderError" && !detail.is_empty() {
        detail.clone()
    } else if !detail.is_empty() {
        format!("{name}: {detail}")
    } else {
        name.to_string()
    };
    if let Some(host) = request_host.filter(|h| !h.is_empty())
        && !detail.contains(host)
    {
        text.push_str(&format!(" ({host})"));
    }
    let text = res()
        .url
        .sub(&redact_in(&text, &[], env), 0, |c| url_origin(group(c, 0)));
    prefix(&squash(&text), limit).to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn url_ends_and_origins() {
        assert_eq!(url_origin("https://h/x)"), "https://h/…)");
        assert_eq!(url_origin("https://h:8443(proxy)"), "https://h:8443(proxy)");
        assert_eq!(
            url_origin("https://api.example.com/v1/x?key=abc"),
            "https://api.example.com/…"
        );
        assert_eq!(url_origin("https://user:pw@api.example.com"), "https://api.example.com");
        assert_eq!(url_origin("https://h:99999/x"), "[url]");
    }
}
