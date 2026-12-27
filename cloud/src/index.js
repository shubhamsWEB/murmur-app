// Murmur Cloud: Murmur's free plan, on the credits from the Sarvam Startup Program. The app signs in with an email
// code, then sends what it would send to Sarvam here instead; this passes it on with Murmur's Sarvam key and counts
// what it cost against the account's monthly allowance. Nothing anyone said or wrote is stored: the database holds
// accounts, devices and counts only (schema.sql).
//
//   POST /auth/start   {email, device, machine}        → a code by email
//   POST /auth/verify  {email, code, device, machine}  → {token, ...the allowance}
//
// `machine` is the app's signature of the computer (auth.js machineOf): the allowance is per account and per computer,
// so a second email on the same computer shares what's left instead of bringing a new ₹600.
//   GET  /me                                    → the allowance: used, left, when it renews
//   POST /auth/signout                          → this device signed out (its token stops working)
//   POST /account/delete                        → the account, its devices and its usage deleted
//   POST /sarvam/speech-to-text                 Sarvam's own request and reply, passed through
//   POST /sarvam/v2/chat/completions            (streamed or not)
//   GET  /sarvam/live (WebSocket)               Live mode: Sarvam's realtime speech-to-text, its own messages both
//                                               ways; the listening time is charged as dictation is
//
// Errors are in Sarvam's shape ({error: {code, message}}), so the app shows the message as it shows Sarvam's.

import { bridge, chatPaise, chatReserve, chatSize, day, LiveMeter, liveParams, month, nextMonthStart, rates, usageInStream, wavInfo } from "./meter.js";
import { codeHash, isThrowaway, isWebmail, machineOf, makeToken, normalEmail, randomId, readToken, sameText, sha256, sixDigits } from "./auth.js";
import { signInEmail } from "./email.js";
import { catalogue, CHOSEN_HEADER, modelFor, modelRates, reasoningFor, THINKING_ROOM } from "./models.js";

// No reply is cached anywhere on the way (tokens, emails and allowances are per person).
const json = (body, status = 200, headers = {}) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json", "cache-control": "no-store", "x-content-type-options": "nosniff", ...headers },
  });
const fail = (status, code, message) => json({ error: { code, message } }, status);

const num = (env, key, fallback) => (env[key] !== undefined && env[key] !== "" ? Number(env[key]) : fallback);
const settings = (env) => ({
  allowance: num(env, "ALLOWANCE_PAISE", 60000), // ₹600 an account a month
  dailyCap: num(env, "DAILY_CAP_PAISE", 300000), // ₹3,000 a day, everyone together
  maxDevices: num(env, "MAX_DEVICES", 3),
  accountsPerDevice: num(env, "ACCOUNTS_PER_DEVICE_A_MONTH", 2),
  accountsPerMachine: num(env, "ACCOUNTS_PER_MACHINE_A_MONTH", 2),
  // "1": an app that doesn't send its computer's signature (older than 1.10.1) can't sign in.
  requireMachine: env.REQUIRE_MACHINE === "1",
  maxTokens: num(env, "MAX_OUTPUT_TOKENS", 4096),
  base: String(env.SARVAM_BASE || "https://api.sarvam.ai").replace(/\/$/, ""),
  liveSessions: num(env, "LIVE_SESSIONS", 2),
  // New accounts a day on one domain that isn't a big mail service (a domain of one's own takes any address).
  accountsPerDomain: num(env, "ACCOUNTS_PER_DOMAIN_A_DAY", 5),
  maxChatChars: num(env, "MAX_CHAT_CHARS", 400_000),
  // Pictures in a chat request (a screenshot Murmur looks at): how many, and the characters of each (about 520 KB).
  maxPictures: num(env, "MAX_PICTURES", 4),
  maxPictureChars: num(env, "MAX_PICTURE_CHARS", 700_000),
});

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const path = url.pathname.replace(/\/+$/, "") || "/";
    try {
      if (request.method === "OPTIONS") return new Response(null, { status: 204 });
      if (path === "/" && request.method === "GET") return json({ name: "Murmur Cloud", ok: true });
      // The chat models the apps can offer (no sign-in needed: it's the same for everyone).
      if (path === "/models" && request.method === "GET") return json(catalogue());
      if (path === "/auth/start" && request.method === "POST") return await start(request, env);
      if (path === "/auth/verify" && request.method === "POST") return await verify(request, env);
      if (path === "/me" && request.method === "GET") return await me(request, env);
      if (path === "/auth/signout" && request.method === "POST") return await signOut(request, env);
      if (path === "/account/delete" && request.method === "POST") return await deleteAccount(request, env);
      if (path === "/sarvam/live" && request.method === "GET") return await live(request, env, ctx, url);
      if (path.startsWith("/sarvam/") && request.method === "POST") return await pass(request, env, ctx, path.slice(7));
      return fail(404, "not_found", "There's nothing here.");
    } catch (error) {
      console.error(error);
      return fail(500, "server_error", "Murmur Cloud had a problem. Try again in a moment.");
    }
  },

  // Daily (wrangler.toml's cron): sign-in codes past their ten minutes, rate-limit counts older than two days, and
  // devices not seen for a year (their tokens have long expired) are deleted.
  async scheduled(_event, env) {
    await cleanUp(env);
  },
};

export async function cleanUp(env, now = Date.now()) {
  const twoDaysAgo = new Date(now - 2 * 86400e3).toISOString().slice(0, 13);
  await env.DB.batch([
    env.DB.prepare("DELETE FROM codes WHERE expires < ?1").bind(now),
    env.DB.prepare("DELETE FROM limits WHERE hour < ?1").bind(twoDaysAgo),
    env.DB.prepare("DELETE FROM devices WHERE last_seen < ?1").bind(now - 365 * 86400e3),
    env.DB.prepare("DELETE FROM usage WHERE account LIKE 'gone:%' AND month < ?1").bind(new Date(now + 5.5 * 3600e3).toISOString().slice(0, 7)),
    env.DB.prepare("DELETE FROM live WHERE until < ?1").bind(now),
    env.DB.prepare("DELETE FROM machines WHERE month < ?1").bind(lastMonth(now)),
    env.DB.prepare("DELETE FROM machine_usage WHERE month < ?1").bind(lastMonth(now)),
  ]);
}

function lastMonth(now) {
  return month(now - 31 * 86400e3);
}

// MARK: Signing in

async function body(request) {
  try { return await request.json(); } catch { return {}; }
}

// The network a request came from: the address, or for IPv6 its /64 (one connection gets a whole /64, so counting
// single IPv6 addresses would let one network look like millions).
export function ipOf(request) {
  const ip = request.headers.get("cf-connecting-ip") || "unknown";
  if (!ip.includes(":")) return ip;
  const [head] = ip.split("::");
  const groups = ip.includes("::")
    ? [...head.split(":").filter(Boolean), ...Array(8).fill("0")].slice(0, 4)
    : ip.split(":").slice(0, 4);
  return `${groups.map((g) => g.toLowerCase().replace(/^0+(?=.)/, "")).join(":")}::/64`;
}

// Counts something for this hour (or day) and says whether it's over the limit.
async function over(env, key, limit, period = "hour") {
  const now = new Date().toISOString();
  const slot = period === "day" ? now.slice(0, 10) : now.slice(0, 13);
  const row = await env.DB.prepare(
    "INSERT INTO limits (key, hour, count) VALUES (?1, ?2, 1) ON CONFLICT (key, hour) DO UPDATE SET count = count + 1 RETURNING count",
  ).bind(key, slot).first();
  return (row?.count || 0) > limit;
}

async function start(request, env) {
  const { email: given, device, machine: givenMachine } = await body(request);
  const email = normalEmail(given);
  if (!email) return fail(400, "bad_email", "That doesn't look like an email address.");
  if (isThrowaway(email)) return fail(400, "throwaway_email", "Use an email address you keep: throwaway inboxes can't sign in.");
  if (typeof device !== "string" || device.length < 8 || device.length > 100) return fail(400, "bad_device", "Update Murmur and try again.");
  const machine = machineOf(givenMachine, device);
  if (!machine || (settings(env).requireMachine && machine.startsWith("install:"))) {
    return fail(400, "bad_device", "Update Murmur and try again.");
  }
  if (!env.TOKEN_SECRET) return fail(503, "not_set_up", "Murmur Cloud isn't set up yet.");
  const ip = await sha256(ipOf(request));
  if (await over(env, `code:${email}`, 5) || await over(env, `code-ip:${ip}`, 20) || await over(env, `code-machine:${machine}`, 10)) {
    return fail(429, "too_many_codes", "Too many codes asked for. Wait an hour and try again.");
  }
  const code = sixDigits();
  await env.DB.prepare(
    "INSERT INTO codes (email, hash, expires, tries) VALUES (?1, ?2, ?3, 0) ON CONFLICT (email) DO UPDATE SET hash = ?2, expires = ?3, tries = 0",
  ).bind(email, await codeHash(env.TOKEN_SECRET, email, code), Date.now() + 10 * 60e3).run();
  if (env.RESEND_API_KEY) {
    const mail = signInEmail(code);
    const sent = await fetch("https://api.resend.com/emails", {
      method: "POST",
      headers: {
        authorization: `Bearer ${env.RESEND_API_KEY}`,
        "content-type": "application/json",
        // A retry of the same request (a timeout on the way back) sends one email, not two.
        "idempotency-key": `signin-${await sha256(`${email}:${code}`)}`,
      },
      body: JSON.stringify({
        from: env.EMAIL_FROM || "Murmur <signin@usemurmur.live>",
        to: [String(given).trim()],
        subject: mail.subject,
        text: mail.text,
        html: mail.html,
        // Each code its own message (mail apps otherwise fold them into one thread with the old codes).
        headers: { "X-Entity-Ref-ID": randomId() },
        tags: [{ name: "kind", value: "signin" }],
      }),
    });
    if (!sent.ok) {
      // The reason goes to the Worker's log (wrangler tail), never the address or the code.
      console.error("resend failed", sent.status, (await sent.text()).slice(0, 300));
      await env.DB.prepare("DELETE FROM codes WHERE email = ?1").bind(email).run();
      return fail(502, "email_failed", "Couldn't send the email just now. Try again in a minute.");
    }
    return json({ sent: true });
  }
  // No email service set up: only on a test server (DEV = "1") is the code given back.
  if (env.DEV === "1") return json({ sent: true, code });
  return fail(503, "email_not_set_up", "Sign-in isn't set up yet.");
}

async function verify(request, env) {
  const { email: given, code, device, machine: givenMachine } = await body(request);
  const email = normalEmail(given);
  if (!email || typeof code !== "string" || typeof device !== "string") return fail(400, "bad_request", "Enter the six-digit code from the email.");
  const machine = machineOf(givenMachine, device);
  if (!machine || (settings(env).requireMachine && machine.startsWith("install:"))) {
    return fail(400, "bad_device", "Update Murmur and try again.");
  }
  if (!env.TOKEN_SECRET) return fail(503, "not_set_up", "Murmur Cloud isn't set up yet.");
  if (await over(env, `verify-ip:${await sha256(ipOf(request))}`, 60)) {
    return fail(429, "too_many_tries", "Too many tries from this network. Wait an hour and try again.");
  }
  // A try is taken before the code is compared, in one step, so guesses sent all at once still get five in all.
  const row = await env.DB.prepare("UPDATE codes SET tries = tries + 1 WHERE email = ?1 AND expires >= ?2 AND tries < 5 RETURNING hash")
    .bind(email, Date.now()).first();
  if (!row) {
    const left = await env.DB.prepare("SELECT expires FROM codes WHERE email = ?1").bind(email).first();
    if (!left || left.expires < Date.now()) return fail(400, "code_expired", "That code has expired. Ask for a new one.");
    return fail(400, "code_tries", "Too many wrong codes. Ask for a new one.");
  }
  if (!sameText(row.hash, await codeHash(env.TOKEN_SECRET, email, code.trim()))) {
    return fail(400, "code_wrong", "That code isn't right. Check the email and try again.");
  }
  await env.DB.prepare("DELETE FROM codes WHERE email = ?1").bind(email).run();
  const s = settings(env);
  const now = Date.now();
  let account = (await env.DB.prepare("SELECT id FROM accounts WHERE email = ?1").bind(email).first())?.id;
  if (!account) {
    if (await over(env, `new-ip:${await sha256(ipOf(request))}`, 3, "day")) {
      return fail(429, "too_many_accounts", "Too many new accounts from this network today. Try again tomorrow.");
    }
    const domain = email.split("@")[1];
    if (!isWebmail(domain) && await over(env, `new-domain:${domain}`, s.accountsPerDomain, "day")) {
      return fail(429, "too_many_accounts", "Too many new accounts from this email domain today. Try again tomorrow.");
    }
    account = randomId();
    await env.DB.prepare("INSERT INTO accounts (id, email, created) VALUES (?1, ?2, ?3)").bind(account, email, now).run();
    // An account deleted this month and made again: it carries on with what that one spent.
    await env.DB.prepare("UPDATE usage SET account = ?1 WHERE account = ?2 AND month = ?3")
      .bind(account, await gone(env, email), month(now)).run();
  }
  const known = await env.DB.prepare("SELECT 1 FROM devices WHERE device = ?1 AND account = ?2").bind(device, account).first();
  if (!known) {
    const devices = await env.DB.prepare("SELECT COUNT(*) AS n FROM devices WHERE account = ?1").bind(account).first();
    if ((devices?.n || 0) >= s.maxDevices) {
      return fail(403, "too_many_devices", `This account is already signed in on ${s.maxDevices} devices.`);
    }
    const accounts = await env.DB.prepare("SELECT COUNT(*) AS n FROM devices WHERE device = ?1 AND month = ?2")
      .bind(device, month(now)).first();
    if ((accounts?.n || 0) >= s.accountsPerDevice) {
      return fail(403, "device_switching", "This device has used two accounts this month. Sign in with one of them.");
    }
    await env.DB.prepare("INSERT INTO devices (device, account, month, created, last_seen) VALUES (?1, ?2, ?3, ?4, ?4)")
      .bind(device, account, month(now), now).run();
  }
  // The computer: two accounts a month at most, whatever devices (installs) they came through.
  const onMachine = await env.DB.prepare("SELECT 1 FROM machines WHERE machine = ?1 AND account = ?2 AND month = ?3")
    .bind(machine, account, month(now)).first();
  if (!onMachine) {
    const others = await env.DB.prepare("SELECT COUNT(*) AS n FROM machines WHERE machine = ?1 AND month = ?2").bind(machine, month(now)).first();
    if ((others?.n || 0) >= s.accountsPerMachine) {
      return fail(403, "device_switching", "This computer has used two Murmur Cloud accounts this month. Sign in with one of them.");
    }
    await env.DB.prepare("INSERT OR IGNORE INTO machines (machine, account, month, created) VALUES (?1, ?2, ?3, ?4)")
      .bind(machine, account, month(now), now).run();
  }
  const token = await makeToken(env.TOKEN_SECRET, { account, device, machine });
  return json({ token, email, ...(await allowance(env, { account, machine })) });
}

// The account and device of a valid token whose device is still signed in (signing out or deleting the account
// removes the device, and its token stops working at once).
async function signedIn(request, env) {
  const header = request.headers.get("authorization") || "";
  const token = header.startsWith("Bearer ") ? header.slice(7) : request.headers.get("api-subscription-key");
  const who = await readToken(env.TOKEN_SECRET, token);
  if (!who) return null;
  const known = await env.DB.prepare("SELECT 1 FROM devices WHERE device = ?1 AND account = ?2").bind(who.device, who.account).first();
  return known ? who : null;
}

async function signOut(request, env) {
  const who = await signedIn(request, env);
  if (who) await env.DB.prepare("DELETE FROM devices WHERE device = ?1 AND account = ?2").bind(who.device, who.account).run();
  return json({ signedOut: true });
}

// What a deleted account's counts are kept under: a keyed hash of its email, never the email. Deleting the account
// and signing up again in the same month must not bring a fresh allowance, nor reset a device's account count.
async function gone(env, email) {
  return `gone:${await codeHash(env.TOKEN_SECRET, email, "deleted")}`;
}

// The account and its email are deleted, and every device signed in to it is signed out. What's kept has no email in
// it: this month's spending and the devices' sign-in counts, under `gone`.
async function deleteAccount(request, env) {
  const who = await signedIn(request, env);
  if (!who) return fail(401, "signed_out", "Sign in to Murmur Cloud again.");
  const email = (await env.DB.prepare("SELECT email FROM accounts WHERE id = ?1").bind(who.account).first())?.email;
  if (!email) return fail(401, "signed_out", "Sign in to Murmur Cloud again.");
  const tomb = await gone(env, email);
  await env.DB.batch([
    env.DB.prepare("UPDATE devices SET account = ?2 WHERE account = ?1").bind(who.account, tomb),
    env.DB.prepare("DELETE FROM usage WHERE account = ?1 AND month <> ?2").bind(who.account, month()),
    env.DB.prepare(
      "INSERT INTO usage (account, month, paise, speech_seconds, requests) SELECT ?2, month, paise, 0, 0 FROM usage " +
      "WHERE account = ?1 AND month = ?3 ON CONFLICT (account, month) DO UPDATE SET paise = paise + excluded.paise",
    ).bind(who.account, tomb, month()),
    env.DB.prepare("DELETE FROM usage WHERE account = ?1").bind(who.account),
    env.DB.prepare("DELETE FROM accounts WHERE id = ?1").bind(who.account),
    env.DB.prepare("DELETE FROM codes WHERE email = ?1").bind(email),
  ]);
  return json({ deleted: true });
}

// What's left this month: the account's, or the computer's if that's less (a second email on the same computer shares
// the computer's allowance).
async function allowance(env, who) {
  const s = settings(env);
  const row = await env.DB.prepare("SELECT paise, speech_seconds, requests FROM usage WHERE account = ?1 AND month = ?2")
    .bind(who.account, month()).first();
  const machine = await env.DB.prepare("SELECT paise FROM machine_usage WHERE machine = ?1 AND month = ?2").bind(who.machine, month()).first();
  const used = Math.max(row?.paise || 0, machine?.paise || 0);
  return {
    month: month(),
    usedPaise: Math.round(used),
    allowancePaise: s.allowance,
    leftPercent: Math.max(0, Math.round(100 * (1 - used / s.allowance))),
    speechMinutes: Math.round((row?.speech_seconds || 0) / 60),
    requests: row?.requests || 0,
    renews: nextMonthStart(),
  };
}

async function me(request, env) {
  const who = await signedIn(request, env);
  if (!who) return fail(401, "signed_out", "Sign in to Murmur Cloud again.");
  const row = await env.DB.prepare("SELECT email FROM accounts WHERE id = ?1").bind(who.account).first();
  if (!row) return fail(401, "signed_out", "Sign in to Murmur Cloud again.");
  return json({ email: row.email, ...(await allowance(env, who)) });
}

// MARK: Passing requests on

// Whether this account may spend now: some of its allowance left, and today's cap for everyone not reached.
async function admit(env, who) {
  const s = settings(env);
  const used = await env.DB.prepare("SELECT paise FROM usage WHERE account = ?1 AND month = ?2").bind(who.account, month()).first();
  const machine = await env.DB.prepare("SELECT paise FROM machine_usage WHERE machine = ?1 AND month = ?2").bind(who.machine, month()).first();
  if ((used?.paise || 0) >= s.allowance || (machine?.paise || 0) >= s.allowance) {
    return fail(402, "allowance_used", `Your free Murmur Cloud allowance for this month is used up. It renews on ${nextMonthStart()}. Until then, download Murmur's free models (they run on your computer) or add your own Sarvam key.`);
  }
  const today = await env.DB.prepare("SELECT paise FROM daily WHERE day = ?1").bind(day()).first();
  if ((today?.paise || 0) >= s.dailyCap) {
    return fail(503, "busy", "Murmur Cloud has reached today's limit for everyone. It's back tomorrow; meanwhile Murmur's free models on your computer work as always.");
  }
  return null;
}

async function charge(env, who, paise, speechSeconds = 0) {
  const now = Date.now();
  await env.DB.batch([
    env.DB.prepare(
      "INSERT INTO usage (account, month, paise, speech_seconds, requests) VALUES (?1, ?2, ?3, ?4, 1) " +
      "ON CONFLICT (account, month) DO UPDATE SET paise = paise + ?3, speech_seconds = speech_seconds + ?4, requests = requests + 1",
    ).bind(who.account, month(now), paise, speechSeconds),
    env.DB.prepare("INSERT INTO daily (day, paise) VALUES (?1, ?2) ON CONFLICT (day) DO UPDATE SET paise = paise + ?2").bind(day(now), paise),
    env.DB.prepare("INSERT INTO machine_usage (machine, month, paise) VALUES (?1, ?2, ?3) ON CONFLICT (machine, month) DO UPDATE SET paise = paise + ?3")
      .bind(who.machine, month(now), paise),
    env.DB.prepare("UPDATE devices SET last_seen = ?3 WHERE device = ?1 AND account = ?2").bind(who.device, who.account, now),
  ]);
}

// Holds what a request may cost before it's passed on, in one step per count, so requests sent all at once can't all
// see the allowance (or today's cap) unspent: each one that gets through has already taken its share. Settled when
// the real cost is known. Returns a refusal, or null.
async function reserve(env, who, paise) {
  const s = settings(env);
  const m = month();
  const mine = await env.DB.prepare(
    "INSERT INTO usage (account, month, paise, speech_seconds, requests) VALUES (?1, ?2, ?3, 0, 0) " +
    "ON CONFLICT (account, month) DO UPDATE SET paise = paise + ?3 WHERE usage.paise < ?4 RETURNING paise",
  ).bind(who.account, m, paise, s.allowance).first();
  if (!mine) {
    return fail(402, "allowance_used", `Your free Murmur Cloud allowance for this month is used up. It renews on ${nextMonthStart()}. Until then, download Murmur's free models (they run on your computer) or add your own Sarvam key.`);
  }
  const computer = await env.DB.prepare(
    "INSERT INTO machine_usage (machine, month, paise) VALUES (?1, ?2, ?3) " +
    "ON CONFLICT (machine, month) DO UPDATE SET paise = paise + ?3 WHERE machine_usage.paise < ?4 RETURNING paise",
  ).bind(who.machine, m, paise, s.allowance).first();
  if (!computer) {
    await env.DB.prepare("UPDATE usage SET paise = paise - ?3 WHERE account = ?1 AND month = ?2").bind(who.account, m, paise).run();
    return fail(402, "allowance_used", `This computer's free Murmur Cloud allowance for this month is used up, whichever account it signs in with. It renews on ${nextMonthStart()}. Until then, download Murmur's free models (they run on your computer) or add your own Sarvam key.`);
  }
  const all = await env.DB.prepare(
    "INSERT INTO daily (day, paise) VALUES (?1, ?2) ON CONFLICT (day) DO UPDATE SET paise = paise + ?2 WHERE daily.paise < ?3 RETURNING paise",
  ).bind(day(), paise, s.dailyCap).first();
  if (!all) {
    await env.DB.batch([
      env.DB.prepare("UPDATE usage SET paise = paise - ?3 WHERE account = ?1 AND month = ?2").bind(who.account, m, paise),
      env.DB.prepare("UPDATE machine_usage SET paise = paise - ?3 WHERE machine = ?1 AND month = ?2").bind(who.machine, m, paise),
    ]);
    return fail(503, "busy", "Murmur Cloud has reached today's limit for everyone. It's back tomorrow; meanwhile Murmur's free models on your computer work as always.");
  }
  return null;
}

// A reserved request's real cost: the difference from what was held, and the request counted (none of it, if Sarvam
// refused it).
async function settle(env, who, held, cost, { speechSeconds = 0, counted = true } = {}) {
  const delta = cost - held;
  const now = Date.now();
  await env.DB.batch([
    env.DB.prepare("UPDATE usage SET paise = paise + ?3, speech_seconds = speech_seconds + ?4, requests = requests + ?5 WHERE account = ?1 AND month = ?2")
      .bind(who.account, month(), delta, speechSeconds, counted ? 1 : 0),
    env.DB.prepare("UPDATE daily SET paise = paise + ?2 WHERE day = ?1").bind(day(), delta),
    env.DB.prepare("UPDATE machine_usage SET paise = paise + ?3 WHERE machine = ?1 AND month = ?2").bind(who.machine, month(), delta),
    env.DB.prepare("UPDATE devices SET last_seen = ?3 WHERE device = ?1 AND account = ?2").bind(who.device, who.account, now),
  ]);
}

// Whether the account, or everyone today, has spent what they may (a Live session checks as it goes).
async function spentOut(env, who) {
  const s = settings(env);
  const mine = await env.DB.prepare("SELECT paise FROM usage WHERE account = ?1 AND month = ?2").bind(who.account, month()).first();
  const computer = await env.DB.prepare("SELECT paise FROM machine_usage WHERE machine = ?1 AND month = ?2").bind(who.machine, month()).first();
  const all = await env.DB.prepare("SELECT paise FROM daily WHERE day = ?1").bind(day()).first();
  return (mine?.paise || 0) >= s.allowance || (computer?.paise || 0) >= s.allowance || (all?.paise || 0) >= s.dailyCap;
}

function upstreamHeaders(env, contentType) {
  const headers = { "api-subscription-key": env.SARVAM_API_KEY, authorization: `Bearer ${env.SARVAM_API_KEY}` };
  if (contentType) headers["content-type"] = contentType;
  return headers;
}

// Sarvam's reply, as it came (its errors too, so the app sees what Sarvam said).
function relay(response, bodyOverride) {
  const headers = new Headers();
  const type = response.headers.get("content-type");
  if (type) headers.set("content-type", type);
  return new Response(bodyOverride ?? response.body, { status: response.status, headers });
}

// What Sarvam's speech-to-text is asked, from what the apps send: the file and these fields only (no paid extras).
const SPEECH_FIELDS = {
  model: (v) => ["saaras:v4", "saaras:v3"].includes(v),
  mode: (v) => ["transcribe", "translit", "translate", "codemix", "verbatim"].includes(v),
  language_code: (v) => /^[a-z]{2}-IN$/.test(v) || v === "unknown",
  keyterms: (v) => v.length <= 2000,
};
// And of a chat request, the parts passed on; anything else (n, extra services, other limits) is dropped.
const CHAT_FIELDS = ["model", "messages", "max_tokens", "temperature", "top_p", "stream", "stream_options", "tools",
  "tool_choice", "reasoning_effort", "stop", "response_format", "seed", "frequency_penalty", "presence_penalty"];

async function pass(request, env, ctx, endpoint) {
  const who = await signedIn(request, env);
  if (!who) return fail(401, "signed_out", "Sign in to Murmur Cloud again (Murmur's Settings → Murmur Cloud).");
  if (!env.SARVAM_API_KEY) return fail(503, "not_set_up", "Murmur Cloud isn't set up yet.");
  const s = settings(env);
  const r = rates(env);

  if (endpoint === "/speech-to-text") {
    const length = Number(request.headers.get("content-length") || 0);
    if (length > 4_000_000) return fail(413, "too_long", "That recording is too long to send in one piece.");
    let form;
    try { form = await request.formData(); } catch { return fail(400, "no_audio", "No audio was sent."); }
    const file = form.get("file");
    if (!file || typeof file === "string") return fail(400, "no_audio", "No audio was sent.");
    if (file.size > 4_000_000) return fail(413, "too_long", "That recording is too long to send in one piece.");
    const bytes = new Uint8Array(await file.arrayBuffer());
    const wav = wavInfo(bytes);
    if (wav.error) return fail(415, "not_wav", "Murmur Cloud takes recordings as plain WAV files.");
    if (wav.seconds > 60) return fail(413, "too_long", "That recording is too long to send in one piece.");
    const out = new FormData();
    out.append("file", new Blob([bytes], { type: "audio/wav" }), "audio.wav");
    for (const [name, ok] of Object.entries(SPEECH_FIELDS)) {
      const value = form.get(name);
      if (typeof value === "string" && ok(value)) out.append(name, value);
    }
    const seconds = Math.max(1, Math.ceil(wav.seconds));
    const cost = seconds * r.speechPerSecond;
    const refused = await reserve(env, who, cost);
    if (refused) return refused;
    let response;
    try {
      response = await fetch(`${s.base}/speech-to-text`, { method: "POST", headers: upstreamHeaders(env), body: out });
    } catch (error) {
      ctx.waitUntil(settle(env, who, cost, 0, { counted: false }));
      throw error;
    }
    ctx.waitUntil(response.ok ? settle(env, who, cost, cost, { speechSeconds: wav.seconds }) : settle(env, who, cost, 0, { counted: false }));
    return relay(response);
  }

  if (endpoint === "/v2/chat/completions" || endpoint === "/v1/chat/completions") {
    const given = await body(request);
    if (!Array.isArray(given.messages)) return fail(400, "bad_request", "No messages were sent.");
    const sent = {};
    for (const key of CHAT_FIELDS) if (given[key] !== undefined) sent[key] = given[key];
    // Only the models the allowance was priced for (models.js), each charged at its own price; the reply's length
    // capped (whichever name it was asked under), with room added for a model that always thinks.
    const model = modelFor(sent.model, request.headers.get(CHOSEN_HEADER) === "chosen");
    sent.model = model.id;
    const effort = reasoningFor(model, sent.reasoning_effort);
    if (effort === undefined) delete sent.reasoning_effort;
    else sent.reasoning_effort = effort;
    const asked = Number(given.max_tokens ?? given.max_completion_tokens);
    const wanted = asked > 0 ? Math.floor(asked) + (model.reasoning.thinks ? THINKING_ROOM : 0) : s.maxTokens;
    sent.max_tokens = Math.min(wanted, s.maxTokens);
    if (sent.stream) sent.stream_options = { include_usage: true };
    else delete sent.stream_options;
    // Its words within the limit; and its pictures (a look at the screen) few, inline and not huge.
    const size = chatSize(sent);
    if (size.chars > s.maxChatChars) {
      return fail(413, "too_long", "That request is too long to send in one piece.");
    }
    if (size.pictures > s.maxPictures || size.biggest > s.maxPictureChars) {
      return fail(413, "too_long", "That picture is too big to send in one piece.");
    }
    if (!size.inline) return fail(400, "bad_request", "Pictures are sent with the request, not as links.");
    const mr = modelRates(model, r);
    const held = chatReserve(sent, mr);
    const refused = await reserve(env, who, held);
    if (refused) return refused;
    let response;
    try {
      response = await fetch(`${s.base}/v2/chat/completions`, {
        method: "POST", headers: upstreamHeaders(env, "application/json"), body: JSON.stringify(sent),
      });
    } catch (error) {
      ctx.waitUntil(settle(env, who, held, 0, { counted: false }));
      throw error;
    }
    if (!response.ok) {
      ctx.waitUntil(settle(env, who, held, 0, { counted: false }));
      return relay(response);
    }
    if (!sent.stream) {
      const text = await response.text();
      let usage = null;
      try { usage = JSON.parse(text).usage; } catch { /* the held amount stands */ }
      ctx.waitUntil(settle(env, who, held, usage ? chatPaise(usage, mr) : held));
      return relay(response, text);
    }
    // Streamed: passed on as it comes, its usage (the last chunk) read on the way and settled at the end. A stream
    // the app drops before then keeps what was held.
    const decoder = new TextDecoder();
    const reader = response.body.getReader();
    let seen = "";
    let done = false;
    const finish = () => {
      if (done) return;
      done = true;
      const usage = usageInStream(seen);
      ctx.waitUntil(settle(env, who, held, usage ? chatPaise(usage, mr) : held));
    };
    const stream = new ReadableStream({
      async pull(controller) {
        let chunk;
        try { chunk = await reader.read(); } catch (error) { finish(); controller.error(error); return; }
        if (chunk.done) { finish(); controller.close(); return; }
        seen += decoder.decode(chunk.value, { stream: true });
        if (seen.length > 200_000) seen = seen.slice(-50_000); // only the end carries the usage
        controller.enqueue(chunk.value);
      },
      cancel(reason) {
        finish();
        return reader.cancel(reason);
      },
    });
    return relay(response, stream);
  }

  // Translation and text to speech aren't used by the apps, so they aren't passed on (nothing to abuse).
  return fail(404, "not_found", "Murmur Cloud doesn't pass that on.");
}

// MARK: Live mode

// A Live session: the app's WebSocket joined to Sarvam's realtime speech-to-text with Murmur's key. Only audio and
// "end" go up (LiveMeter), everything Sarvam says comes back as it is. Charged as dictation is, every 30 s of audio and
// at the end; it stops when the allowance runs out or after 30 minutes. Nothing said is stored.
async function live(request, env, ctx, url) {
  if ((request.headers.get("upgrade") || "").toLowerCase() !== "websocket") {
    return fail(426, "upgrade_required", "Live mode connects with a WebSocket.");
  }
  const who = await signedIn(request, env);
  if (!who) return fail(401, "signed_out", "Sign in to Murmur Cloud again (Murmur's Settings → Murmur Cloud).");
  if (!env.SARVAM_API_KEY) return fail(503, "not_set_up", "Murmur Cloud isn't set up yet.");
  const refused = await admit(env, who);
  if (refused) return refused;
  if (await over(env, `live:${who.account}`, 60)) {
    return fail(429, "too_many_live", "Live mode was started too many times this hour. Wait a little and try again.");
  }
  const session = await liveStart(env, who);
  if (session.refused) return session.refused;
  const s = settings(env);
  const r = rates(env);
  const params = liveParams(url.searchParams);
  const used = Math.max(
    (await env.DB.prepare("SELECT paise FROM usage WHERE account = ?1 AND month = ?2").bind(who.account, month()).first())?.paise || 0,
    (await env.DB.prepare("SELECT paise FROM machine_usage WHERE machine = ?1 AND month = ?2").bind(who.machine, month()).first())?.paise || 0,
  );
  const meter = new LiveMeter({ rate: Number(params.get("sample_rate")), perSecond: r.speechPerSecond, leftPaise: s.allowance - used });
  let upstream;
  try {
    upstream = await fetch(`${s.base}/speech-to-text-realtime/ws?${params}`, {
      headers: { upgrade: "websocket", "api-subscription-key": env.SARVAM_API_KEY },
    });
  } catch (error) {
    await liveEnd(env, who, session.id);
    throw error;
  }
  const sarvam = upstream.webSocket;
  if (!sarvam) {
    console.error("live: sarvam refused", upstream.status);
    await liveEnd(env, who, session.id);
    return fail(502, "live_unavailable", "Sarvam's Live speech service didn't answer. Try again in a moment.");
  }
  sarvam.accept();
  const [app, here] = Object.values(new WebSocketPair());
  here.accept();
  // Charged every 30 s of audio; after each, the account and today's total are looked at again, so other requests
  // (or another Live window) spending the allowance meanwhile end this one too.
  const handle = bridge(here, sarvam, meter, {
    // Each charge also keeps the session's place: one that dropped without saying so frees it within minutes.
    charge: (seconds) => ctx.waitUntil(liveAlive(env, who, session.id).then(() => charge(env, who, seconds * r.speechPerSecond, seconds)).then(async () => {
      if (await spentOut(env, who)) handle.stop("allowance_used", "Your free Murmur Cloud allowance for this month is used up. Live mode stops here.");
    })),
    onEnd: () => ctx.waitUntil(liveEnd(env, who, session.id)),
  });
  return new Response(null, { status: 101, webSocket: app });
}

// At most LIVE_SESSIONS Live sessions an account at once (each listens on its own; more would spend the allowance
// several times over before the meters noticed). A session's place is held 3 minutes, and every 30 s of audio holds it
// 3 minutes more (liveAlive): one that ended without saying so (the Mac slept, the app quit, the network dropped) frees
// its place within minutes, instead of refusing the next start for half an hour (22 Dec).
export async function liveStart(env, who, now = Date.now()) {
  const s = settings(env);
  // A computer has one Live session: starting again from the same one takes over its own place, whatever became of
  // the last. (27 Dec: the connection dropped twice in eight seconds, neither end was noticed here, and the two
  // places they held kept the same Mac out of Live for three minutes, with Live looking as if it were listening.)
  const tag = String(who.machine || "").replace(/[^A-Za-z0-9]/g, "").slice(0, 24);
  const id = (tag ? `${tag}.` : "") + randomId();
  await env.DB.prepare("DELETE FROM live WHERE account = ?1 AND until < ?2").bind(who.account, now).run();
  if (tag) await env.DB.prepare("DELETE FROM live WHERE account = ?1 AND id LIKE ?2").bind(who.account, `${tag}.%`).run();
  const placed = await env.DB.prepare(
    "INSERT INTO live (account, id, until) SELECT ?1, ?2, ?3 WHERE (SELECT COUNT(*) FROM live WHERE account = ?1) < ?4 RETURNING id",
  ).bind(who.account, id, now + LIVE_HOLD, s.liveSessions).first();
  if (!placed) {
    // 409, not 429: the app tells this apart from "started too many times this hour".
    return { refused: fail(409, "live_already_on", "Live mode is already on for this account in another window. Stop it there first, or wait a minute.") };
  }
  return { id };
}

const LIVE_HOLD = 3 * 60e3;

export async function liveAlive(env, who, id, now = Date.now()) {
  await env.DB.prepare("UPDATE live SET until = ?3 WHERE account = ?1 AND id = ?2").bind(who.account, id, now + LIVE_HOLD).run();
}

export async function liveEnd(env, who, id) {
  await env.DB.prepare("DELETE FROM live WHERE account = ?1 AND id = ?2").bind(who.account, id).run();
}

