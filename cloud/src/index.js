// Murmur Cloud: Murmur's free plan, on the credits from the Sarvam Startup Program. The app signs in with an email
// code, then sends what it would send to Sarvam here instead; this passes it on with Murmur's Sarvam key and counts
// what it cost against the account's monthly allowance. Nothing anyone said or wrote is stored: the database holds
// accounts, devices and counts only (schema.sql).
//
//   POST /auth/start   {email, device}          → a code by email
//   POST /auth/verify  {email, code, device}    → {token, ...the allowance}
//   GET  /me                                    → the allowance: used, left, when it renews
//   POST /auth/signout                          → this device signed out (its token stops working)
//   POST /account/delete                        → the account, its devices and its usage deleted
//   POST /sarvam/speech-to-text                 Sarvam's own request and reply, passed through
//   POST /sarvam/v2/chat/completions            (streamed or not)
//   POST /sarvam/translate
//   POST /sarvam/text-to-speech
//   GET  /sarvam/live (WebSocket)               Live mode: Sarvam's realtime speech-to-text, its own messages both
//                                               ways; the listening time is charged as dictation is
//
// Errors are in Sarvam's shape ({error: {code, message}}), so the app shows the message as it shows Sarvam's.

import { bridge, chatGuess, chatPaise, day, isWav, LiveMeter, liveParams, month, nextMonthStart, rates, textChars, usageInStream, wavSeconds } from "./meter.js";
import { codeHash, isThrowaway, makeToken, normalEmail, randomId, readToken, sameText, sha256, sixDigits } from "./auth.js";
import { signInEmail } from "./email.js";

// No reply is cached anywhere on the way (tokens, emails and allowances are per person).
const json = (body, status = 200, headers = {}) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json", "cache-control": "no-store", "x-content-type-options": "nosniff", ...headers },
  });
const fail = (status, code, message) => json({ error: { code, message } }, status);

const num = (env, key, fallback) => (env[key] !== undefined && env[key] !== "" ? Number(env[key]) : fallback);
const settings = (env) => ({
  allowance: num(env, "ALLOWANCE_PAISE", 15000), // ₹150 an account a month
  dailyCap: num(env, "DAILY_CAP_PAISE", 300000), // ₹3,000 a day, everyone together
  maxDevices: num(env, "MAX_DEVICES", 3),
  accountsPerDevice: num(env, "ACCOUNTS_PER_DEVICE_A_MONTH", 2),
  models: String(env.ALLOWED_MODELS || "sarvam-105b,sarvam-105b-conversations").split(",").map((m) => m.trim()),
  maxTokens: num(env, "MAX_OUTPUT_TOKENS", 4096),
  base: String(env.SARVAM_BASE || "https://api.sarvam.ai").replace(/\/$/, ""),
});

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const path = url.pathname.replace(/\/+$/, "") || "/";
    try {
      if (request.method === "OPTIONS") return new Response(null, { status: 204 });
      if (path === "/" && request.method === "GET") return json({ name: "Murmur Cloud", ok: true });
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
  ]);
}

// MARK: Signing in

async function body(request) {
  try { return await request.json(); } catch { return {}; }
}

function ipOf(request) {
  return request.headers.get("cf-connecting-ip") || "unknown";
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
  const { email: given, device } = await body(request);
  const email = normalEmail(given);
  if (!email) return fail(400, "bad_email", "That doesn't look like an email address.");
  if (isThrowaway(email)) return fail(400, "throwaway_email", "Use an email address you keep: throwaway inboxes can't sign in.");
  if (typeof device !== "string" || device.length < 8 || device.length > 100) return fail(400, "bad_device", "Update Murmur and try again.");
  if (!env.TOKEN_SECRET) return fail(503, "not_set_up", "Murmur Cloud isn't set up yet.");
  const ip = await sha256(ipOf(request));
  if (await over(env, `code:${email}`, 5) || await over(env, `code-ip:${ip}`, 20)) {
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
  const { email: given, code, device } = await body(request);
  const email = normalEmail(given);
  if (!email || typeof code !== "string" || typeof device !== "string") return fail(400, "bad_request", "Enter the six-digit code from the email.");
  if (!env.TOKEN_SECRET) return fail(503, "not_set_up", "Murmur Cloud isn't set up yet.");
  if (await over(env, `verify-ip:${await sha256(ipOf(request))}`, 60)) {
    return fail(429, "too_many_tries", "Too many tries from this network. Wait an hour and try again.");
  }
  const row = await env.DB.prepare("SELECT hash, expires, tries FROM codes WHERE email = ?1").bind(email).first();
  if (!row || row.expires < Date.now()) return fail(400, "code_expired", "That code has expired. Ask for a new one.");
  if (row.tries >= 5) return fail(400, "code_tries", "Too many wrong codes. Ask for a new one.");
  if (!sameText(row.hash, await codeHash(env.TOKEN_SECRET, email, code.trim()))) {
    await env.DB.prepare("UPDATE codes SET tries = tries + 1 WHERE email = ?1").bind(email).run();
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
  const token = await makeToken(env.TOKEN_SECRET, { account, device });
  return json({ token, email, ...(await allowance(env, account)) });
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

async function allowance(env, account) {
  const s = settings(env);
  const row = await env.DB.prepare("SELECT paise, speech_seconds, requests FROM usage WHERE account = ?1 AND month = ?2")
    .bind(account, month()).first();
  const used = row?.paise || 0;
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
  return json({ email: row.email, ...(await allowance(env, who.account)) });
}

// MARK: Passing requests on

// Whether this account may spend now: some of its allowance left, and today's cap for everyone not reached.
async function admit(env, who) {
  const s = settings(env);
  const used = await env.DB.prepare("SELECT paise FROM usage WHERE account = ?1 AND month = ?2").bind(who.account, month()).first();
  if ((used?.paise || 0) >= s.allowance) {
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
    env.DB.prepare("UPDATE devices SET last_seen = ?3 WHERE device = ?1 AND account = ?2").bind(who.device, who.account, now),
  ]);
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

async function pass(request, env, ctx, endpoint) {
  const who = await signedIn(request, env);
  if (!who) return fail(401, "signed_out", "Sign in to Murmur Cloud again (Murmur's Settings → Murmur Cloud).");
  if (!env.SARVAM_API_KEY) return fail(503, "not_set_up", "Murmur Cloud isn't set up yet.");
  const refused = await admit(env, who);
  if (refused) return refused;
  const s = settings(env);
  const r = rates(env);
  const target = `${s.base}${endpoint}`;

  if (endpoint === "/speech-to-text") {
    const length = Number(request.headers.get("content-length") || 0);
    if (length > 4_000_000) return fail(413, "too_long", "That recording is too long to send in one piece.");
    const form = await request.formData();
    const file = form.get("file");
    if (!file || typeof file === "string") return fail(400, "no_audio", "No audio was sent.");
    const bytes = new Uint8Array(await file.arrayBuffer());
    if (!isWav(bytes)) return fail(415, "not_wav", "Murmur Cloud takes recordings as WAV files.");
    const seconds = wavSeconds(bytes);
    if (seconds > 60) return fail(413, "too_long", "That recording is too long to send in one piece.");
    const response = await fetch(target, { method: "POST", headers: upstreamHeaders(env), body: form });
    if (response.ok) ctx.waitUntil(charge(env, who, Math.ceil(seconds) * r.speechPerSecond, seconds));
    return relay(response);
  }

  if (endpoint === "/v2/chat/completions" || endpoint === "/v1/chat/completions") {
    const sent = await body(request);
    if (!Array.isArray(sent.messages)) return fail(400, "bad_request", "No messages were sent.");
    // Only the models the allowance was priced for; the rest of the request as the app made it.
    if (!s.models.includes(sent.model)) sent.model = s.models[0];
    if (!(sent.max_tokens > 0) || sent.max_tokens > s.maxTokens) sent.max_tokens = s.maxTokens;
    if (sent.stream) sent.stream_options = { ...(sent.stream_options || {}), include_usage: true };
    const response = await fetch(`${s.base}/v2/chat/completions`, {
      method: "POST", headers: upstreamHeaders(env, "application/json"), body: JSON.stringify(sent),
    });
    if (!response.ok) return relay(response);
    if (!sent.stream) {
      const text = await response.text();
      let usage = null;
      try { usage = JSON.parse(text).usage; } catch { /* charged as a guess below */ }
      ctx.waitUntil(charge(env, who, usage ? chatPaise(usage, r) : chatGuess(sent, r)));
      return relay(response, text);
    }
    // Streamed: passed on as it comes, its usage (the last chunk) read on the way and charged at the end.
    const decoder = new TextDecoder();
    let seen = "";
    let done = false;
    const settle = () => {
      if (done) return;
      done = true;
      const usage = usageInStream(seen);
      ctx.waitUntil(charge(env, who, usage ? chatPaise(usage, r) : chatGuess(sent, r)));
    };
    const watch = new TransformStream({
      transform(chunk, controller) {
        seen += decoder.decode(chunk, { stream: true });
        if (seen.length > 200_000) seen = seen.slice(-50_000); // only the end carries the usage
        controller.enqueue(chunk);
      },
      flush() { settle(); },
    });
    return relay(response, response.body.pipeThrough(watch));
  }

  if (endpoint === "/translate" || endpoint === "/text-to-speech") {
    const sent = await body(request);
    const chars = textChars(sent);
    if (chars > 5000) return fail(413, "too_long", "That text is too long to send in one piece.");
    const response = await fetch(target, { method: "POST", headers: upstreamHeaders(env, "application/json"), body: JSON.stringify(sent) });
    if (response.ok) ctx.waitUntil(charge(env, who, chars * (endpoint === "/translate" ? r.translatePerChar : r.speakPerChar)));
    return relay(response);
  }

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
  const s = settings(env);
  const r = rates(env);
  const params = liveParams(url.searchParams);
  const used = (await env.DB.prepare("SELECT paise FROM usage WHERE account = ?1 AND month = ?2").bind(who.account, month()).first())?.paise || 0;
  const meter = new LiveMeter({ rate: Number(params.get("sample_rate")), perSecond: r.speechPerSecond, leftPaise: s.allowance - used });
  const upstream = await fetch(`${s.base}/speech-to-text-realtime/ws?${params}`, {
    headers: { upgrade: "websocket", "api-subscription-key": env.SARVAM_API_KEY },
  });
  const sarvam = upstream.webSocket;
  if (!sarvam) {
    console.error("live: sarvam refused", upstream.status);
    return fail(502, "live_unavailable", "Sarvam's Live speech service didn't answer. Try again in a moment.");
  }
  sarvam.accept();
  const [app, here] = Object.values(new WebSocketPair());
  here.accept();
  bridge(here, sarvam, meter, { charge: (seconds) => ctx.waitUntil(charge(env, who, seconds * r.speechPerSecond, seconds)) });
  return new Response(null, { status: 101, webSocket: app });
}

