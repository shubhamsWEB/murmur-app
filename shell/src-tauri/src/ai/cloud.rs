//! Murmur Cloud on Windows, as the Mac's MurmurCloud: Murmur's optional free plan (cloud/ in this repo is its server).
//! Signed in with an email code, dictation can go to Sarvam's speech-to-text and commands (with dictation cleanup) to
//! Sarvam 105B through Murmur Cloud, within a free monthly allowance. Murmur works fully without it.
//!
//! Only those: what you say to dictate, and a command with what Murmur reads on the screen to carry it out. Files, the
//! search index stay on this PC and never go to Murmur Cloud (memory goes only with the screen agent's commands; meetings only while it is their chosen AI) (`Provider::allowed_for_private_work`).
//!
//! The sign-in token lives only in the Credential Manager (`TOKEN_ACCOUNT`), is sent only to `base()` (https, or
//! http://127.0.0.1 for a local test server), and is never logged.

use serde_json::{json, Value};
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

/// Where the sign-in token is kept (the Credential Manager, as keys are), and `Provider::Cloud`'s key account.
pub const TOKEN_ACCOUNT: &str = "murmur-cloud";
const EMAIL_ACCOUNT: &str = "murmur-cloud-email";
const DEVICE_ACCOUNT: &str = "murmur-cloud-device";
/// Murmur Cloud itself.
pub const PRODUCTION: &str = "https://cloud.usemurmur.live";

/// Where Murmur Cloud is (`MURMUR_CLOUD_URL` for a test server: only https, or http on this PC).
pub fn base() -> &'static str {
    static BASE: OnceLock<String> = OnceLock::new();
    BASE.get_or_init(|| resolve_base(std::env::var("MURMUR_CLOUD_URL").ok().as_deref()))
}

/// The address asked for when the token may be sent there (https with a host, or http to 127.0.0.1 or localhost for a
/// server run with `wrangler dev`), else Murmur Cloud itself: the token never goes anywhere else, or in the clear.
pub fn resolve_base(text: Option<&str>) -> String {
    let text = text.unwrap_or_default().trim().trim_end_matches('/');
    match reqwest::Url::parse(text) {
        Ok(url) if allowed(&url) => text.to_string(),
        _ => PRODUCTION.to_string(),
    }
}

fn allowed(url: &reqwest::Url) -> bool {
    let host = url.host_str().unwrap_or_default().to_ascii_lowercase();
    if host.is_empty() || !url.username().is_empty() || url.password().is_some() || url.query().is_some()
        || url.fragment().is_some() {
        return false;
    }
    match url.scheme() {
        "https" => true,
        "http" => host == "127.0.0.1" || host == "localhost",
        _ => false,
    }
}

fn leak(path: &str) -> &'static str {
    Box::leak(format!("{}/sarvam{path}", base()).into_boxed_str())
}

/// Sarvam's chat endpoint, through Murmur Cloud.
pub fn chat_url() -> &'static str {
    static URL: OnceLock<&'static str> = OnceLock::new();
    URL.get_or_init(|| leak("/v2/chat/completions"))
}

/// Sarvam's speech-to-text, through Murmur Cloud.
pub fn speech_url() -> &'static str {
    static URL: OnceLock<&'static str> = OnceLock::new();
    URL.get_or_init(|| leak("/speech-to-text"))
}

pub fn token() -> Option<String> {
    super::keys::get(TOKEN_ACCOUNT).filter(|t| !t.trim().is_empty())
}

pub fn signed_in() -> bool {
    token().is_some()
}

/// The email last signed in with (Settings shows it signed in, and fills it in to sign in again).
pub fn email() -> Option<String> {
    super::keys::get(EMAIL_ACCOUNT).filter(|e| !e.trim().is_empty())
}

/// This install's own random id (not a hardware id): Murmur Cloud counts devices per account by it.
pub fn device() -> String {
    if let Some(id) = super::keys::get(DEVICE_ACCOUNT).filter(|id| id.len() >= 8) {
        return id;
    }
    let mut bytes = [0u8; 16];
    let seed = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
    for (i, b) in bytes.iter_mut().enumerate() {
        *b = ((seed >> ((i % 8) * 8)) as u8) ^ (std::process::id() as u8).wrapping_mul(i as u8 + 31);
    }
    let id = format!("pc-{}", bytes.iter().map(|b| format!("{b:02x}")).collect::<String>());
    let _ = super::keys::set(DEVICE_ACCOUNT, &id);
    id
}

/// This computer's signature for Murmur Cloud: the SHA-256 of a Murmur-only prefix and the computer's own id
/// (Windows' MachineGuid, Linux's machine-id), so the same PC is the same computer after a reinstall or under another
/// email (the allowance is per computer as well as per account). The id itself never leaves the PC, and the hash can't
/// be turned back into it or matched with any other app's. Without one, the install's own id stands in.
pub fn machine() -> String {
    machine_signature(&hardware_id().unwrap_or_else(|| format!("install:{}", device())))
}

pub(crate) fn machine_signature(raw: &str) -> String {
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(format!("murmur-cloud-machine-v1:{raw}").as_bytes());
    format!("m1-{}", digest.iter().map(|b| format!("{b:02x}")).collect::<String>())
}

#[cfg(windows)]
fn hardware_id() -> Option<String> {
    use windows_sys::Win32::Foundation::ERROR_SUCCESS;
    use windows_sys::Win32::System::Registry::{
        RegCloseKey, RegOpenKeyExW, RegQueryValueExW, HKEY, HKEY_LOCAL_MACHINE, KEY_READ, KEY_WOW64_64KEY,
    };
    let wide = |text: &str| text.encode_utf16().chain(Some(0)).collect::<Vec<u16>>();
    unsafe {
        let mut key: HKEY = std::ptr::null_mut();
        if RegOpenKeyExW(HKEY_LOCAL_MACHINE, wide(r"SOFTWARE\Microsoft\Cryptography").as_ptr(), 0,
                         KEY_READ | KEY_WOW64_64KEY, &mut key) != ERROR_SUCCESS {
            return None;
        }
        let mut buffer = vec![0u16; 128];
        let mut size = (buffer.len() * 2) as u32;
        let status = RegQueryValueExW(key, wide("MachineGuid").as_ptr(), std::ptr::null(), std::ptr::null_mut(),
                                      buffer.as_mut_ptr() as *mut u8, &mut size);
        RegCloseKey(key);
        if status != ERROR_SUCCESS {
            return None;
        }
        let text = String::from_utf16_lossy(&buffer[..(size as usize / 2)]);
        let id = text.trim_end_matches('\0').trim().to_string();
        (!id.is_empty()).then_some(id)
    }
}

#[cfg(target_os = "linux")]
fn hardware_id() -> Option<String> {
    ["/etc/machine-id", "/var/lib/dbus/machine-id"].iter()
        .filter_map(|path| std::fs::read_to_string(path).ok())
        .map(|text| text.trim().to_string())
        .find(|id| !id.is_empty())
}

#[cfg(not(any(windows, target_os = "linux")))]
fn hardware_id() -> Option<String> {
    None
}

/// The shape of an address (Murmur Cloud checks it properly).
pub fn looks_like_email(text: &str) -> bool {
    let text = text.trim();
    let Some((user, domain)) = text.split_once('@') else { return false };
    let Some((_, top)) = domain.rsplit_once('.') else { return false };
    text.len() <= 200 && !user.is_empty() && !domain.contains('@') && !text.chars().any(char::is_whitespace)
        && !domain.starts_with('.') && top.len() >= 2 && top.chars().all(|c| c.is_ascii_alphabetic())
}

// MARK: What went wrong, in words that say what to do

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Unreachable,
    NotAvailable,
    EmailNotSetUp,
    EmailFailed,
    TooManyCodes,
    TooManyAccounts,
    ThrowawayEmail,
    BadEmail,
    UpdateNeeded,
    CodeWrong,
    CodeExpired,
    CodeTries,
    TooManyDevices,
    DeviceSwitching,
    AllowanceUsed,
    Busy,
    SignedOut,
    TooLong,
    NotFound,
    Other,
}

impl Kind {
    pub fn name(self) -> &'static str {
        match self {
            Kind::Unreachable => "unreachable",
            Kind::NotAvailable => "not_available",
            Kind::EmailNotSetUp => "email_not_set_up",
            Kind::EmailFailed => "email_failed",
            Kind::TooManyCodes => "too_many_codes",
            Kind::TooManyAccounts => "too_many_accounts",
            Kind::ThrowawayEmail => "throwaway_email",
            Kind::BadEmail => "bad_email",
            Kind::UpdateNeeded => "update_needed",
            Kind::CodeWrong => "code_wrong",
            Kind::CodeExpired => "code_expired",
            Kind::CodeTries => "code_tries",
            Kind::TooManyDevices => "too_many_devices",
            Kind::DeviceSwitching => "device_switching",
            Kind::AllowanceUsed => "allowance_used",
            Kind::Busy => "busy",
            Kind::SignedOut => "signed_out",
            Kind::TooLong => "too_long",
            Kind::NotFound => "not_found",
            Kind::Other => "other",
        }
    }
}

/// Everything Murmur Cloud can refuse or fail with, as the app says it: never a raw error or JSON. `message` for
/// Settings and answers; `brief` for the one-line pill.
#[derive(Clone, Debug, PartialEq)]
pub struct Problem {
    pub kind: Kind,
    pub message: String,
    pub brief: String,
}

const ELSEWHERE: &str = "Everything else in Murmur keeps working on this PC.";

impl Problem {
    fn new(kind: Kind, message: impl Into<String>) -> Problem {
        let message = message.into();
        Problem { kind, brief: message.clone(), message }
    }

    fn with_brief(kind: Kind, message: impl Into<String>, brief: impl Into<String>) -> Problem {
        Problem { kind, message: message.into(), brief: brief.into() }
    }

    /// No answer at all: offline, or Murmur Cloud is down or not reachable (its name doesn't resolve yet).
    pub fn unreachable() -> Problem {
        Problem::with_brief(Kind::Unreachable,
            format!("Can't reach Murmur Cloud. Check your internet connection; if you're online, Murmur Cloud may be \
                     down or not available yet, so try again later. {ELSEWHERE}"),
            "Can't reach Murmur Cloud right now")
    }

    pub fn signed_out() -> Problem {
        Problem::with_brief(Kind::SignedOut,
            "You've been signed out of Murmur Cloud, so dictation and commands are back on this PC. Sign in again in \
             Settings → Murmur Cloud to keep using it.",
            "Signed out of Murmur Cloud · using this PC")
    }

    pub fn allowance_used(renews: &str) -> Problem {
        let day = pretty(renews);
        Problem::with_brief(Kind::AllowanceUsed,
            format!("Your free Murmur Cloud allowance for this month is used up. It renews on {day}. Until then, \
                     Murmur uses the models on this PC, or your own Sarvam key if you add one."),
            format!("Murmur Cloud allowance used up until {day}"))
    }

    pub fn busy() -> Problem {
        Problem::with_brief(Kind::Busy,
            "Murmur Cloud has reached today's limit for everyone. It's back tomorrow; until then, Murmur uses the \
             models on this PC.",
            "Murmur Cloud at today's limit · back tomorrow")
    }

    /// Dictation and commands go back to this PC's models for it (rather than failing).
    pub fn falls_back_here(&self) -> bool {
        matches!(self.kind, Kind::Unreachable | Kind::NotAvailable | Kind::AllowanceUsed | Kind::Busy | Kind::SignedOut)
    }

    /// Murmur Cloud's answer (`status`, and its `{error: {code, message}}`), in the app's words.
    pub fn from(status: u16, code: Option<&str>, message: Option<&str>) -> Problem {
        match code.unwrap_or_default() {
            "email_not_set_up" => return Problem::with_brief(Kind::EmailNotSetUp,
                format!("Murmur Cloud can't send sign-in emails yet, so you can't sign in right now. Try again later. \
                         {ELSEWHERE}"),
                "Murmur Cloud sign-in isn't available yet"),
            "not_set_up" => return Problem::with_brief(Kind::NotAvailable,
                format!("Murmur Cloud isn't available yet. Try again later. {ELSEWHERE}"),
                "Murmur Cloud isn't available yet"),
            "email_failed" => return Problem::new(Kind::EmailFailed,
                "Murmur Cloud couldn't send the email just now. Wait a minute, then ask for a new code."),
            "too_many_codes" => return Problem::new(Kind::TooManyCodes,
                "Too many codes were asked for. Wait an hour, then ask for a new one."),
            "too_many_tries" => return Problem::new(Kind::CodeTries,
                "Too many sign-in tries from this network. Wait an hour, then try again."),
            "too_many_accounts" => return Problem::new(Kind::TooManyAccounts,
                "Too many new Murmur Cloud accounts were made from this network today. Try again tomorrow."),
            "throwaway_email" => return Problem::new(Kind::ThrowawayEmail,
                "Use an email address you keep: temporary inboxes can't sign in to Murmur Cloud."),
            "bad_email" => return Problem::new(Kind::BadEmail,
                "That doesn't look like an email address. Check it and try again."),
            "bad_device" => return Problem::new(Kind::UpdateNeeded, "Update Murmur to the latest version, then try again."),
            "bad_request" if status == 400 => return Problem::new(Kind::CodeWrong, "Enter the six-digit code from the email."),
            "code_wrong" => return Problem::new(Kind::CodeWrong,
                "That code isn't right. Check the latest email from Murmur and try again."),
            "code_expired" => return Problem::new(Kind::CodeExpired, "That code has expired. Ask for a new one."),
            "code_tries" => return Problem::new(Kind::CodeTries, "Too many wrong codes. Ask for a new one."),
            "too_many_devices" => return Problem::new(Kind::TooManyDevices,
                "This account is already signed in on as many devices as it allows. Sign out of Murmur Cloud on one \
                 of them, then try again."),
            "device_switching" => return Problem::new(Kind::DeviceSwitching,
                "This PC has already signed in with two Murmur Cloud accounts this month. Sign in with one of those, \
                 or wait until next month."),
            "allowance_used" => return Problem::allowance_used(&renewal()),
            "busy" => return Problem::busy(),
            "signed_out" => return Problem::signed_out(),
            "too_long" => return Problem::with_brief(Kind::TooLong,
                "That was too long to send to Murmur Cloud in one piece. Try a shorter one.",
                "Too long for Murmur Cloud · try a shorter one"),
            "not_found" => return Problem::new(Kind::NotFound,
                "Murmur Cloud doesn't offer that yet. Update Murmur, or try again later."),
            _ => {}
        }
        match status {
            401 => return Problem::signed_out(),
            402 => return Problem::allowance_used(&renewal()),
            429 => return Problem::with_brief(Kind::Other,
                "Murmur Cloud is getting too many requests right now. Wait a minute and try again.",
                "Murmur Cloud is busy · try again in a minute"),
            // The server's own refusals carry a code (above); these come from what's in front of it.
            502 | 503 | 504 | 521 | 522 | 523 | 524 | 530 => return Problem::unreachable(),
            _ => {}
        }
        // Something Murmur Cloud passed on from Sarvam: its words, when they're words.
        match message.map(str::trim).filter(|text| readable(text)) {
            Some(text) => Problem::with_brief(Kind::Other, format!("Murmur Cloud: {text}"), "Murmur Cloud couldn't do that"),
            None => Problem::with_brief(Kind::Other, "Murmur Cloud had a problem. Try again in a moment.",
                                        "Murmur Cloud had a problem · try again"),
        }
    }

    /// The problem in a reply's body, whatever shape it is.
    pub fn from_body(status: u16, body: &str) -> Problem {
        let json: Value = serde_json::from_str(body).unwrap_or(Value::Null);
        Problem::from(status, json["error"]["code"].as_str(), json["error"]["message"].as_str().or(json["error"].as_str()))
    }
}

impl std::fmt::Display for Problem {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

/// A message worth showing as it is: short plain words, not JSON, HTML or a stack.
fn readable(text: &str) -> bool {
    !text.is_empty() && text.chars().count() <= 240 && !text.starts_with(['{', '[', '<']) && !text.contains('\n')
}

/// "1 Jan" from "2027-01-01".
pub fn pretty(day: &str) -> String {
    const MONTHS: [&str; 12] = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
    let parts: Vec<&str> = day.split('-').collect();
    match (parts.get(1).and_then(|m| m.parse::<usize>().ok()), parts.get(2).and_then(|d| d.parse::<u32>().ok())) {
        (Some(month @ 1..=12), Some(date)) => format!("{date} {}", MONTHS[month - 1]),
        _ if day.is_empty() => "next month".into(),
        _ => day.to_string(),
    }
}

static LAST_RENEWS: Mutex<String> = Mutex::new(String::new());

/// When the allowance renews: as Murmur Cloud last said, else the first of next month in India's time (its months).
fn renewal() -> String {
    let known = LAST_RENEWS.lock().unwrap().clone();
    if !known.is_empty() {
        return known;
    }
    let seconds = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    next_renewal(seconds)
}

/// The first day of the month after the one `seconds` (since 1970, UTC) falls in, in India's time: "2027-01-01".
pub fn next_renewal(seconds: u64) -> String {
    let days = ((seconds + 19_800) / 86_400) as i64;
    // Days since 1970 to a civil date (Howard Hinnant's algorithm).
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + if month <= 2 { 1 } else { 0 };
    let (year, month) = if month == 12 { (year + 1, 1) } else { (year, month + 1) };
    format!("{year:04}-{month:02}-01")
}

// MARK: Signing in and out

/// Why the sign-in ended: you signed out, the token stopped working (expired, or this device was removed), or the
/// account was deleted.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ended {
    SignedOut,
    Expired,
    Deleted,
}

impl Ended {
    pub fn name(self) -> &'static str {
        match self {
            Ended::SignedOut => "signedOut",
            Ended::Expired => "expired",
            Ended::Deleted => "deleted",
        }
    }

    /// What the app tells you.
    pub fn note(self) -> String {
        match self {
            Ended::SignedOut => "Signed out of Murmur Cloud. Dictation and commands now run on this PC.".into(),
            Ended::Expired => Problem::signed_out().message,
            Ended::Deleted => "Your Murmur Cloud account is deleted. Dictation and commands now run on this PC.".into(),
        }
    }
}

type EndHook = Box<dyn Fn(Ended) + Send + Sync>;
static ON_END: OnceLock<EndHook> = OnceLock::new();
static ENDING: Mutex<()> = Mutex::new(());

/// What the app does when the sign-in ends (main.rs: dictation and commands back to this PC, and Settings told).
pub fn on_session_end(hook: impl Fn(Ended) + Send + Sync + 'static) {
    let _ = ON_END.set(Box::new(hook));
}

/// Forgets the sign-in on this PC (the token, from the Credential Manager), then lets the app move what used Murmur
/// Cloud back to this PC. A token that stopped working ends it once, however many requests found out together.
pub fn end_session(reason: Ended) {
    let had = {
        let _one = ENDING.lock().unwrap();
        let had = signed_in();
        let _ = super::keys::set(TOKEN_ACCOUNT, "");
        had
    };
    *LAST_RENEWS.lock().unwrap() = String::new();
    if had || reason != Ended::Expired {
        if let Some(hook) = ON_END.get() {
            hook(reason);
        }
    }
}

/// What every Murmur Cloud refusal passes through on its way to the user (commands, dictation, Settings): a sign-in
/// that no longer works ends here, so nothing keeps sending a dead token.
pub fn noted(problem: Problem) -> Problem {
    if problem.kind == Kind::SignedOut && signed_in() {
        end_session(Ended::Expired);
    }
    problem
}

/// One request to Murmur Cloud at `base`: JSON in and out, the token (when there is one) only ever to an allowed
/// address. Anything but a 200 is a `Problem`.
async fn request(base: &str, method: &str, path: &str, body: Option<Value>, token: Option<&str>, timeout: Duration)
    -> Result<Value, Problem> {
    let url = format!("{}/{path}", base.trim_end_matches('/'));
    if !reqwest::Url::parse(&url).map(|u| allowed(&u)).unwrap_or(false) {
        return Err(Problem::unreachable());
    }
    let client = super::client();
    let mut request = if method == "GET" { client.get(&url) } else { client.post(&url).json(&body.unwrap_or(json!({}))) };
    request = request.timeout(timeout).header("Accept", "application/json");
    if let Some(token) = token {
        request = request.header("Authorization", format!("Bearer {token}"));
    }
    let response = request.send().await.map_err(|_| Problem::unreachable())?;
    let code = response.status().as_u16();
    let text = response.text().await.unwrap_or_default();
    if code != 200 {
        let problem = Problem::from_body(code, &text);
        return Err(if token.is_some() { noted(problem) } else { problem });
    }
    Ok(serde_json::from_str(&text).unwrap_or(Value::Null))
}

pub async fn send_code(email: &str) -> Result<(), Problem> {
    if !looks_like_email(email) {
        return Err(Problem::from(400, Some("bad_email"), None));
    }
    request(base(), "POST", "auth/start", Some(json!({"email": email.trim(), "device": device(), "machine": machine()})), None,
            Duration::from_secs(20)).await.map(|_| ())
}

/// Signs in with the emailed code; this month's allowance once signed in.
pub async fn sign_in(email: &str, code: &str) -> Result<Value, Problem> {
    let digits: String = code.chars().filter(char::is_ascii_digit).collect();
    if digits.len() != 6 {
        return Err(Problem::from(400, Some("bad_request"), None));
    }
    let json = request(base(), "POST", "auth/verify",
                       Some(json!({"email": email.trim(), "code": digits, "device": device(), "machine": machine()})), None,
                       Duration::from_secs(20)).await?;
    let token = json["token"].as_str().filter(|t| !t.is_empty())
        .ok_or_else(|| Problem::new(Kind::Other, "Murmur Cloud didn't sign you in. Try again."))?;
    super::keys::set(TOKEN_ACCOUNT, token)
        .map_err(|_| Problem::new(Kind::Other, "Windows couldn't save the sign-in. Try again."))?;
    let _ = super::keys::set(EMAIL_ACCOUNT, json["email"].as_str().unwrap_or(email.trim()));
    Ok(allowance_of(&json))
}

/// Signs out: forgets the token here at once (what used Murmur Cloud goes back to this PC), then tells Murmur Cloud to
/// remove this device (best effort: offline, the token is forgotten all the same).
pub async fn sign_out() {
    sign_out_at(base()).await
}

async fn sign_out_at(base: &str) {
    let token = token();
    end_session(Ended::SignedOut);
    if let Some(token) = token {
        let _ = request(base, "POST", "auth/signout", None, Some(&token), Duration::from_secs(8)).await;
    }
}

/// Deletes the Murmur Cloud account (its devices and usage) on the server, then signs out here.
pub async fn delete_account() -> Result<(), Problem> {
    delete_account_at(base()).await
}

async fn delete_account_at(base: &str) -> Result<(), Problem> {
    let token = token().ok_or_else(Problem::signed_out)?;
    match request(base, "POST", "account/delete", None, Some(&token), Duration::from_secs(20)).await {
        Ok(_) => {
            end_session(Ended::Deleted);
            Ok(())
        }
        // The token had already stopped working: nothing to delete it with (and it's forgotten here now).
        Err(problem) if problem.kind == Kind::SignedOut => Err(Problem::new(Kind::SignedOut,
            "Your Murmur Cloud sign-in had already expired, so the account couldn't be deleted from here. Sign in \
             again, then delete it.")),
        Err(problem) => Err(problem),
    }
}

/// This month's allowance as Murmur Cloud counts it. A sign-in that stopped working ends here.
pub async fn refresh() -> Result<Value, Problem> {
    let token = token().ok_or_else(Problem::signed_out)?;
    let json = request(base(), "GET", "me", None, Some(&token), Duration::from_secs(15)).await?;
    Ok(allowance_of(&json))
}

fn allowance_of(json: &Value) -> Value {
    let renews = json["renews"].as_str().unwrap_or_default().to_string();
    if !renews.is_empty() {
        *LAST_RENEWS.lock().unwrap() = renews.clone();
    }
    let left = json["leftPercent"].as_i64().unwrap_or(100).clamp(0, 100);
    json!({
        "email": json["email"].as_str().map(String::from).or_else(email),
        "leftPercent": left,
        "usedUp": left <= 0,
        "usedPaise": json["usedPaise"].as_i64().unwrap_or(0),
        "allowancePaise": json["allowancePaise"].as_i64().unwrap_or(0),
        "speechMinutes": json["speechMinutes"].as_i64().unwrap_or(0),
        "requests": json["requests"].as_i64().unwrap_or(0),
        "renews": renews,
        "renewsOn": pretty(&renews),
    })
}

/// What Settings and setup say, the same everywhere.
pub const WHAT: &str = "Optional and free each month: no download and no API key. Murmur works fully without it.";
pub const PROMISE: &str = "Everything stays on this PC.";
pub const ONLY: &str = "Murmur Cloud does two jobs, and only the ones you turn on: it turns what you dictate into text, \
                        and it works out your commands and meeting notes. Your files, their search index and \
                        dictation history stay on this PC and never go to it. What you've told Murmur (its memory) goes \
                        with a command only when the screen agent runs on it, and meeting notes go to it only while it \
                        is the AI you chose for them.";
pub const GOES: &str = "For those two jobs, your dictation, and each command with the text on screen it needs, pass \
                        through Murmur Cloud to Sarvam in India. Murmur Cloud keeps none of it.";
pub const DICTATION: &str = "What you say goes to Sarvam's speech-to-text through Murmur Cloud. Hindi, English and 20 \
                             more Indian languages, nothing to download.";
pub const COMMANDS: &str = "Each command, with the text on screen it needs, goes to Sarvam 105B through Murmur Cloud.";
pub const FALLBACK: &str = "If the month's allowance runs out or Murmur Cloud can't be reached, Murmur uses the models \
                            on this PC and tells you.";

#[cfg(test)]
mod tests {
    use super::{Ended, Kind, Problem};
    use std::io::{Read, Write};

    /// The computer's signature: the same as the Mac makes it (MurmurCloudTests checks the same value), and never the
    /// id itself.
    #[test]
    fn the_computer_is_signed_not_named() {
        assert_eq!(super::machine_signature("abc"),
                   "m1-b5a675383c48c920c267a2ad8ac6183f81216c8910a83b3c931451b5c79b2916");
        let mine = super::machine();
        assert!(mine.starts_with("m1-") && mine.len() == 67, "{mine}");
        assert_eq!(mine, super::machine());
    }

    #[test]
    fn endpoints_go_through_murmur_cloud() {
        assert!(super::chat_url().ends_with("/sarvam/v2/chat/completions"));
        assert!(super::speech_url().ends_with("/sarvam/speech-to-text"));
        assert!(super::chat_url().starts_with(super::base()));
    }

    /// The token only ever goes to https, or to http on this PC for a local test server.
    #[test]
    fn the_token_goes_only_to_murmur_cloud() {
        assert_eq!(super::resolve_base(None), super::PRODUCTION);
        assert_eq!(super::resolve_base(Some("https://staging.example.com/")), "https://staging.example.com");
        assert_eq!(super::resolve_base(Some("http://127.0.0.1:8787")), "http://127.0.0.1:8787");
        assert_eq!(super::resolve_base(Some("http://localhost:8787/")), "http://localhost:8787");
        for bad in ["http://cloud.usemurmur.live", "http://192.168.1.5:8787", "ftp://example.com", "example.com",
                    "https://user:pass@example.com", "https://example.com?x=1", "", "javascript:alert(1)"] {
            assert_eq!(super::resolve_base(Some(bad)), super::PRODUCTION, "{bad}");
        }
        assert!(super::PRODUCTION.starts_with("https://"));
    }

    #[test]
    fn private_work_never_uses_murmur_cloud() {
        use super::super::Provider;
        assert!(!Provider::Cloud.allowed_for_private_work());
        assert!(Provider::Sarvam.allowed_for_private_work() && Provider::Local.allowed_for_private_work());
        assert_eq!(Provider::from_name("cloud"), Provider::Cloud);
    }

    #[test]
    fn every_refusal_says_what_to_do() {
        let cases = [
            (503, "email_not_set_up", Kind::EmailNotSetUp, "can't send sign-in emails yet"),
            (503, "not_set_up", Kind::NotAvailable, "isn't available yet"),
            (502, "email_failed", Kind::EmailFailed, "couldn't send the email"),
            (429, "too_many_codes", Kind::TooManyCodes, "Wait an hour"),
            (429, "too_many_tries", Kind::CodeTries, "sign-in tries from this network"),
            (429, "too_many_accounts", Kind::TooManyAccounts, "Try again tomorrow"),
            (400, "throwaway_email", Kind::ThrowawayEmail, "temporary inboxes"),
            (400, "bad_email", Kind::BadEmail, "doesn't look like an email"),
            (400, "bad_device", Kind::UpdateNeeded, "Update Murmur"),
            (400, "code_wrong", Kind::CodeWrong, "isn't right"),
            (400, "code_expired", Kind::CodeExpired, "expired"),
            (400, "code_tries", Kind::CodeTries, "Too many wrong codes"),
            (403, "too_many_devices", Kind::TooManyDevices, "Sign out of Murmur Cloud on one of them"),
            (403, "device_switching", Kind::DeviceSwitching, "two Murmur Cloud accounts"),
            (402, "allowance_used", Kind::AllowanceUsed, "used up"),
            (503, "busy", Kind::Busy, "today's limit"),
            (401, "signed_out", Kind::SignedOut, "signed out"),
        ];
        for (status, code, kind, words) in cases {
            let body = format!(r#"{{"error":{{"code":"{code}","message":"raw words"}}}}"#);
            let problem = Problem::from_body(status, &body);
            assert_eq!(problem.kind, kind, "{code}");
            assert!(problem.message.contains(words), "{code}: {}", problem.message);
            assert!(!problem.message.contains('{') && !problem.brief.contains('{'), "{code}");
            if problem.falls_back_here() {
                assert!(problem.brief.chars().count() <= 60, "{code}: {}", problem.brief);
            }
        }
        // By status alone (a proxy, or an older server); never JSON or HTML.
        assert_eq!(Problem::from(401, None, None).kind, Kind::SignedOut);
        assert_eq!(Problem::from(402, None, None).kind, Kind::AllowanceUsed);
        assert_eq!(Problem::from_body(522, "<html>error</html>").kind, Kind::Unreachable);
        assert_eq!(Problem::from_body(500, r#"{"a":1}"#).message, "Murmur Cloud had a problem. Try again in a moment.");
        assert_eq!(Problem::from_body(400, "<html><body>").message, "Murmur Cloud had a problem. Try again in a moment.");
        assert_eq!(Problem::from_body(400, r#"{"error":{"message":"Audio is too short"}}"#).message,
                   "Murmur Cloud: Audio is too short");
        // The allowance and today's limit fall back to this PC; a wrong code doesn't.
        assert!(Problem::busy().falls_back_here() && Problem::unreachable().falls_back_here());
        assert!(!Problem::from(400, Some("code_wrong"), None).falls_back_here());
    }

    #[test]
    fn murmur_cloud_errors_read_as_they_are() {
        use super::super::{is_key_problem, AiError};
        let used = Problem::allowance_used("2027-01-01");
        assert_eq!(used.brief, "Murmur Cloud allowance used up until 1 Jan");
        let error = AiError::Cloud(used.clone());
        assert_eq!(error.to_string(), used.message);
        assert!(!is_key_problem(Some(&error.to_string())), "never mistaken for a rejected key");
        assert!(!is_key_problem(Some(&Problem::signed_out().message)));
        assert!(AiError::NoKey("Murmur Cloud").to_string().starts_with("Sign in to Murmur Cloud"));
    }

    #[test]
    fn dates_read_as_murmur_cloud_counts_them() {
        assert_eq!(super::pretty("2027-01-01"), "1 Jan");
        assert_eq!(super::pretty(""), "next month");
        // Months are India's: 1 Jan 00:30 IST is still 31 Dec in UTC, and already January.
        assert_eq!(super::next_renewal(1_798_743_600), "2027-02-01");
        assert_eq!(super::next_renewal(1_798_700_000), "2027-01-01");
        assert_eq!(super::next_renewal(1_709_164_800), "2024-03-01"); // 29 Feb 2024
    }

    #[test]
    fn email_shape() {
        assert!(super::looks_like_email("name@example.com") && super::looks_like_email(" a.b+c@d.co.in "));
        for bad in ["name@example", "name example.com", "a b@c.com", "", "@x.com", "a@.com", "a@b.c1"] {
            assert!(!super::looks_like_email(bad), "{bad}");
        }
    }

    /// A one-shot server on this PC: answers one request with `status` and `body`, and hands back what it was sent.
    fn serve_once(status: u16, body: &'static str) -> (String, std::sync::mpsc::Receiver<String>) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://127.0.0.1:{}", listener.local_addr().unwrap().port());
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let Ok((mut stream, _)) = listener.accept() else { return };
            stream.set_read_timeout(Some(std::time::Duration::from_secs(5))).ok();
            let mut seen = Vec::new();
            let mut buffer = [0u8; 4096];
            while let Ok(n) = stream.read(&mut buffer) {
                if n == 0 { break; }
                seen.extend_from_slice(&buffer[..n]);
                let text = String::from_utf8_lossy(&seen);
                if let Some(end) = text.find("\r\n\r\n") {
                    let length = text.lines().find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:")
                        .and_then(|v| v.trim().parse::<usize>().ok())).unwrap_or(0);
                    if seen.len() >= end + 4 + length { break; }
                }
            }
            let reply = format!("HTTP/1.1 {status} X\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\
                                 connection: close\r\n\r\n{body}", body.len());
            let _ = stream.write_all(reply.as_bytes());
            let _ = tx.send(String::from_utf8_lossy(&seen).to_string());
        });
        (base, rx)
    }

    /// Signing out forgets the token here, tells Murmur Cloud (with the token, to this device's server only), and
    /// lets the app move what used Murmur Cloud back to this PC; a 401 elsewhere does the same, once.
    #[test]
    fn signing_out_and_a_dead_token() {
        let _keys = super::super::keys::test_lock();
        let ended = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let seen = ended.clone();
        super::on_session_end(move |reason| seen.lock().unwrap().push(reason));

        super::super::keys::set(super::TOKEN_ACCOUNT, "test-token").unwrap();
        let (base, sent) = serve_once(200, r#"{"ok":true}"#);
        super::super::blocking(super::sign_out_at(&base));
        let request = sent.recv_timeout(std::time::Duration::from_secs(5)).unwrap();
        assert!(request.starts_with("POST /auth/signout "), "{request}");
        assert!(request.to_ascii_lowercase().contains("authorization: bearer test-token"), "{request}");
        assert!(!super::signed_in());

        // Offline: signed out here all the same.
        super::super::keys::set(super::TOKEN_ACCOUNT, "test-token").unwrap();
        super::super::blocking(super::sign_out_at("http://127.0.0.1:9"));
        assert!(!super::signed_in());

        // A 401 from anything signed in ends the sign-in, once.
        super::super::keys::set(super::TOKEN_ACCOUNT, "test-token").unwrap();
        let (base, _sent) = serve_once(401, r#"{"error":{"code":"signed_out","message":"Sign in to Murmur Cloud again."}}"#);
        let error = super::super::blocking(super::request(&base, "GET", "me", None, Some("test-token"),
                                                          std::time::Duration::from_secs(5))).unwrap_err();
        assert_eq!(error.kind, Kind::SignedOut);
        assert!(!super::signed_in());
        let _ = super::noted(Problem::signed_out());

        // Deleting the account: the server's yes, then signed out here.
        super::super::keys::set(super::TOKEN_ACCOUNT, "test-token").unwrap();
        let (base, sent) = serve_once(200, r#"{"deleted":true}"#);
        super::super::blocking(super::delete_account_at(&base)).unwrap();
        assert!(sent.recv_timeout(std::time::Duration::from_secs(5)).unwrap().starts_with("POST /account/delete "));
        assert!(!super::signed_in());

        // Can't reach it: said so, and still signed in (nothing was deleted).
        super::super::keys::set(super::TOKEN_ACCOUNT, "test-token").unwrap();
        let error = super::super::blocking(super::delete_account_at("http://127.0.0.1:9")).unwrap_err();
        assert_eq!(error.kind, Kind::Unreachable);
        assert!(super::signed_in());
        super::super::keys::set(super::TOKEN_ACCOUNT, "").unwrap();

        // The token is never sent anywhere but an allowed address.
        let error = super::super::blocking(super::request("http://10.0.0.1:8787", "GET", "me", None, Some("t"),
                                                          std::time::Duration::from_secs(1))).unwrap_err();
        assert_eq!(error.kind, Kind::Unreachable);

        let ended = ended.lock().unwrap().clone();
        assert_eq!(ended, vec![Ended::SignedOut, Ended::SignedOut, Ended::Expired, Ended::Deleted]);
    }

    /// The whole way through, against a Murmur Cloud running with DEV = "1" (the sign-in code comes back in the
    /// reply), a small ALLOWANCE_PAISE, and a stand-in for Sarvam (cloud/README.md, "Testing without email or credits"):
    ///   MURMUR_CLOUD_URL=http://127.0.0.1:8787 cargo test --bin murmur-shell cloud_end_to_end -- --ignored
    #[test]
    #[ignore]
    fn cloud_end_to_end() {
        use super::super::{for_provider, verify, AiError, Config, Provider, Router, Turn};
        use std::time::Duration;
        if std::env::var("MURMUR_CLOUD_URL").is_err() {
            return;
        }
        super::super::blocking(async {
            super::sign_out().await;
            assert!(!super::signed_in());
            let email = format!("e2e-{}@example.com", std::process::id());
            let started = super::request(super::base(), "POST", "auth/start",
                                         Some(serde_json::json!({"email": email, "device": super::device()})), None,
                                         Duration::from_secs(20)).await.unwrap();
            let code = started["code"].as_str().expect("a DEV server gives the code back").to_string();
            let wrong = if code == "000000" { "111111" } else { "000000" };
            assert!(super::sign_in(&email, wrong).await.is_err(), "a wrong code signs nobody in");
            let allowance = super::sign_in(&email, &code).await.unwrap();
            assert_eq!(allowance["leftPercent"], 100);
            assert!(super::signed_in());
            assert_eq!(super::email().as_deref(), Some(email.as_str()));
            assert_eq!(verify(Provider::Cloud, &Config::default()).await, None);

            // Commands: answered, and streamed.
            let router = for_provider(Provider::Cloud, &Config::default());
            assert!(matches!(router, Router::Cloud { .. }));
            let reply = router.chat("Reply with OK.", &[Turn::User("hi".into())], &[], Duration::from_secs(20)).await.unwrap();
            assert_eq!(reply.text.trim(), "OK");
            let mut pieces = String::new();
            let streamed = router.write("Reply with OK.", "hi", None, 100, false, &mut |p: &str| pieces.push_str(p), &|| false)
                .await.unwrap();
            assert!(streamed.contains("OK") && pieces.contains("OK"), "{streamed:?} / {pieces:?}");

            // Dictation goes through Murmur Cloud; meetings never do.
            let samples: Vec<f32> = (0..16_000 * 3).map(|i| (i as f32 * 0.05).sin() * 0.3).collect();
            let choice = crate::dictation::cloud::Sarvam::default();
            let heard = crate::dictation::cloud::sarvam(&samples, 16_000, &choice, true).await.unwrap();
            assert_eq!(heard, "namaste duniya");
            assert!(crate::dictation::cloud::sarvam(&samples, 16_000, &choice, false).await.is_err());

            // It's counted; past the allowance, Murmur Cloud's refusal says so in the app's words.
            tokio::time::sleep(Duration::from_millis(500)).await;
            let after = super::refresh().await.unwrap();
            assert!(after["leftPercent"].as_i64().unwrap() < 100, "{after}");
            let _ = router.chat("Reply with OK.", &[Turn::User("again".into())], &[], Duration::from_secs(20)).await;
            tokio::time::sleep(Duration::from_millis(500)).await;
            match router.chat("Reply with OK.", &[Turn::User("more".into())], &[], Duration::from_secs(20)).await {
                Err(AiError::Cloud(problem)) => assert_eq!(problem.kind, Kind::AllowanceUsed, "{problem}"),
                other => panic!("expected the allowance to be used up, got {other:?}"),
            }

            // Signed out: commands go back to this PC, and Murmur Cloud asks to sign in.
            super::sign_out().await;
            assert!(!matches!(for_provider(Provider::Cloud, &Config::default()), Router::Cloud { .. }));
            let error = router.chat("x", &[Turn::User("x".into())], &[], Duration::from_secs(5)).await.unwrap_err();
            assert!(error.to_string().starts_with("Sign in to Murmur Cloud"), "{error}");
            assert!(!crate::dictation::cloud::sarvam_usable(true));
        });
    }
}
