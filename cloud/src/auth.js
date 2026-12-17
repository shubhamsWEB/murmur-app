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

export async function makeToken(secret, { account, device, days = 180, now = Date.now() }) {
  const body = b64url(encoder.encode(JSON.stringify({ a: account, d: device, e: now + days * 86400e3 })));
  return `${body}.${b64url(await hmac(secret, body))}`;
}

// The token's account and device, or null for one that's forged, damaged or expired.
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
    return { account: claim.a, device: claim.d };
  } catch {
    return null;
  }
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

// Throwaway inboxes, which would make a fresh allowance a minute each.
const throwaway = new Set([
  "mailinator.com", "guerrillamail.com", "10minutemail.com", "tempmail.com", "temp-mail.org", "yopmail.com",
  "trashmail.com", "sharklasers.com", "getnada.com", "dispostable.com", "maildrop.cc", "fakeinbox.com",
  "throwawaymail.com", "mintemail.com", "mailnesia.com", "tempail.com", "emailondeck.com", "moakt.com",
]);

export function isThrowaway(email) {
  return throwaway.has(email.split("@")[1]);
}
