// Tokens and codes. A token is the account, the device and an expiry, signed with TOKEN_SECRET (HMAC-SHA256): the
// server keeps no session list, and a token can't be made without the secret. Codes are kept only as hashes.

const encoder = new TextEncoder();

function b64url(bytes) {
  let s = "";
  for (const b of new Uint8Array(bytes)) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function fromB64url(text) {
  const s = atob(text.replace(/-/g, "+").replace(/_/g, "/") + "===".slice((text.length + 3) % 4));
  return Uint8Array.from(s, (c) => c.charCodeAt(0));
}

async function hmac(secret, data) {
  const key = await crypto.subtle.importKey("raw", encoder.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return new Uint8Array(await crypto.subtle.sign("HMAC", key, encoder.encode(data)));
}

export async function sha256(text) {
  return b64url(await crypto.subtle.digest("SHA-256", encoder.encode(text)));
}

// A sign-in code as stored: keyed with the server's secret, so the database alone (a backup, a leak) can't be tried
// against all million six-digit codes.
export async function codeHash(secret, email, code) {
  return b64url(await hmac(secret, `code:${email}:${code}`));
}

// Two strings compared in the same time whatever they hold.
export function sameText(a, b) {
  if (typeof a !== "string" || typeof b !== "string" || a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

export async function makeToken(secret, { account, device, machine, days = 180, now = Date.now() }) {
  const claim = { a: account, d: device, e: now + days * 86400e3 };
  if (machine) claim.m = machine;
  const body = b64url(encoder.encode(JSON.stringify(claim)));
  return `${body}.${b64url(await hmac(secret, body))}`;
}

// The token's account, device and computer, or null for one that's forged, damaged or expired. A token from before
// computers were counted stands for its device's own install.
export async function readToken(secret, token, now = Date.now()) {
  if (!secret || typeof token !== "string") return null;
  const [body, sig] = token.split(".");
  if (!body || !sig) return null;
  const want = await hmac(secret, body);
  const got = fromB64url(sig);
  if (got.length !== want.length) return null;
  let diff = 0;
  for (let i = 0; i < want.length; i++) diff |= want[i] ^ got[i];
  if (diff !== 0) return null;
  try {
    const claim = JSON.parse(new TextDecoder().decode(fromB64url(body)));
    if (!claim.a || !claim.d || !(claim.e > now)) return null;
    return { account: claim.a, device: claim.d, machine: claim.m || installMachine(claim.d) };
  } catch {
    return null;
  }
}

// The computer a sign-in comes from: the app's signature of it ("m1-" and the SHA-256, in hex, of a Murmur-only prefix
// and the computer's own hardware id: the Mac's platform UUID, Windows' MachineGuid). The same computer gives the same
// signature after a reinstall, so a new email on it doesn't bring a new allowance; the hardware id itself never
// leaves the computer and can't be read back from the hash. An app too old to send one counts as its install.
export function machineOf(given, device) {
  if (typeof given === "string" && /^m1-[0-9a-f]{64}$/.test(given)) return given;
  return given === undefined || given === null || given === "" ? installMachine(device) : null;
}

export function installMachine(device) {
  return `install:${device}`;
}

export function sixDigits() {
  const n = crypto.getRandomValues(new Uint32Array(1))[0] % 1_000_000;
  return String(n).padStart(6, "0");
}

export function randomId() {
  return b64url(crypto.getRandomValues(new Uint8Array(16)));
}

// An address that looks like one, lower-cased. Plus-addressing is folded ("me+2@x.com" is "me@x.com") so one inbox
// gets one allowance; so are Gmail's dots.
export function normalEmail(text) {
  const email = String(text || "").trim().toLowerCase();
  if (!/^[^\s@]+@[^\s@]+\.[a-z]{2,}$/.test(email) || email.length > 200) return null;
  let [user, domain] = email.split("@");
  user = user.split("+")[0];
  if (domain === "gmail.com" || domain === "googlemail.com") {
    user = user.replace(/\./g, "");
    domain = "gmail.com";
  }
  return user ? `${user}@${domain}` : null;
}

// Throwaway inboxes, which would make a fresh allowance a minute each. The best known; a domain not on the list is
// still held to a few new accounts a day unless it's a big mail service (isWebmail).
const throwaway = new Set([
  "mailinator.com", "guerrillamail.com", "guerrillamail.net", "guerrillamail.org", "guerrillamailblock.com", "grr.la",
  "10minutemail.com", "10minutemail.net", "20minutemail.com", "tempmail.com", "temp-mail.org", "temp-mail.io",
  "tempmail.net", "tempmailo.com", "tempr.email", "tmpmail.org", "tmpmail.net", "tmail.ws", "yopmail.com", "yopmail.net",
  "yopmail.fr", "trashmail.com", "trashmail.de", "trashmail.net", "sharklasers.com", "getnada.com", "nada.email",
  "dispostable.com", "maildrop.cc", "fakeinbox.com", "throwawaymail.com", "mintemail.com", "mailnesia.com",
  "tempail.com", "emailondeck.com", "moakt.com", "mohmal.com", "mailcatch.com", "mailpoof.com", "spamgourmet.com",
  "spam4.me", "inboxkitten.com", "burnermail.io", "33mail.com", "anonaddy.me", "mail.tm", "mail.gw", "mailsac.com",
  "harakirimail.com", "discard.email", "discardmail.com", "emailfake.com", "fakemail.net", "luxusmail.org",
  "mytemp.email", "tempinbox.com", "tempmailaddress.com", "byom.de", "dropmail.me", "1secmail.com", "1secmail.net",
  "1secmail.org", "kzccv.com", "qiott.com", "wuuvo.com", "icznn.com", "vjuum.com", "laafd.com", "txcct.com",
  "rteet.com", "dpptd.com", "esiix.com", "xojxe.com", "yoggm.com", "cuvox.de", "dayrep.com", "einrot.com",
  "fleckens.hu", "gustr.com", "jourrapide.com", "rhyta.com", "superrito.com", "teleworm.us", "armyspy.com",
  "boximail.com", "minuteinbox.com", "emlhub.com", "emltmp.com", "spymail.one", "tempm.com", "linshiyouxiang.net",
]);

export function isThrowaway(email) {
  return throwaway.has(email.split("@")[1]);
}

// The big mail services, where one domain is millions of separate people (no daily cap per domain for these).
const webmail = new Set([
  "gmail.com", "outlook.com", "hotmail.com", "live.com", "msn.com", "yahoo.com", "yahoo.co.in", "yahoo.in", "ymail.com",
  "rocketmail.com", "icloud.com", "me.com", "mac.com", "aol.com", "proton.me", "protonmail.com", "pm.me", "zoho.com",
  "zohomail.in", "zohomail.com", "rediffmail.com", "gmx.com", "gmx.net", "gmx.de", "web.de", "mail.com", "yandex.com",
  "yandex.ru", "fastmail.com", "hey.com", "tutanota.com", "tuta.io", "qq.com", "163.com", "naver.com", "outlook.in",
]);

export function isWebmail(domain) {
  return webmail.has(domain);
}
