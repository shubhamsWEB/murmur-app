// Murmur Cloud's tests, in plain Node: the database is SQLite standing in for D1, Sarvam and the email service are
// stand-ins too. `npm test`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import worker from "../src/index.js";
import { catalogue, MODELS } from "../src/models.js";
import { chatPaise, chatReserve, chatSize, month, nextMonthStart, PICTURE_TOKENS, rates, usageInStream, wavSeconds } from "../src/meter.js";
import { makeToken, normalEmail, readToken } from "../src/auth.js";

// D1's interface over SQLite.
function d1() {
  const db = new DatabaseSync(":memory:");
  db.exec(readFileSync(new URL("../schema.sql", import.meta.url), "utf8"));
  const statement = (sql, args = []) => ({
    sql, args,
    bind: (...a) => statement(sql, a),
    first: async () => db.prepare(sql).get(...args) ?? null,
    all: async () => ({ results: db.prepare(sql).all(...args) }),
    run: async () => db.prepare(sql).run(...args),
  });
  return { prepare: (sql) => statement(sql), batch: async (list) => { for (const s of list) await s.run(); }, raw: db };
}

function wav(seconds, rate = 16000) {
  const data = Math.round(seconds * rate) * 2;
  const b = new Uint8Array(44 + data);
  const v = new DataView(b.buffer);
  const put = (at, s) => [...s].forEach((c, i) => (b[at + i] = c.charCodeAt(0)));
  put(0, "RIFF"); v.setUint32(4, 36 + data, true); put(8, "WAVE"); put(12, "fmt ");
  v.setUint32(16, 16, true); v.setUint16(20, 1, true); v.setUint16(22, 1, true); v.setUint32(24, rate, true);
  v.setUint32(28, rate * 2, true); v.setUint16(32, 2, true); v.setUint16(34, 16, true);
  put(36, "data"); v.setUint32(40, data, true);
  return b;
}

// A Murmur Cloud with a stand-in Sarvam that records what it was sent.
function setup(vars = {}) {
  const env = { DB: d1(), DEV: "1", TOKEN_SECRET: "test-secret-test-secret", SARVAM_API_KEY: "sk_test", ...vars };
  const sent = [];
  globalThis.fetch = async (url, init = {}) => {
    sent.push({ url: String(url), init });
    if (String(url).endsWith("/speech-to-text")) return Response.json({ transcript: "namaste", language_code: "hi-IN" });
    if (String(url).endsWith("/chat/completions")) {
      const body = JSON.parse(init.body);
      if (body.stream) {
        const chunks = [
          `data: ${JSON.stringify({ choices: [{ delta: { content: "Hi" } }] })}\n\n`,
          `data: ${JSON.stringify({ choices: [], usage: { prompt_tokens: 10000, completion_tokens: 2000 } })}\n\n`,
          "data: [DONE]\n\n",
        ];
        return new Response(new ReadableStream({
          start(c) { for (const x of chunks) c.enqueue(new TextEncoder().encode(x)); c.close(); },
        }), { headers: { "content-type": "text/event-stream" } });
      }
      return Response.json({ choices: [{ message: { content: "ok" } }], usage: { prompt_tokens: 20000, completion_tokens: 1000, prompt_tokens_details: { cached_tokens: 10000 } } });
    }
    if (String(url).endsWith("/translate")) return Response.json({ translated_text: "x" });
    return new Response("no", { status: 404 });
  };
  const call = async (path, { method = "POST", json, token, form, ip = "1.2.3.4", headers: extra = {} } = {}) => {
    const headers = { "cf-connecting-ip": ip, ...extra };
    if (token) headers.authorization = `Bearer ${token}`;
    let body;
    if (json) { headers["content-type"] = "application/json"; body = JSON.stringify(json); }
    if (form) body = form;
    const waits = [];
    const response = await worker.fetch(new Request(`https://cloud.test${path}`, { method, headers, body }), env, { waitUntil: (p) => waits.push(p) });
    const text = await response.text();
    await Promise.all(waits);
    let data = null;
    try { data = JSON.parse(text); } catch { data = text; }
    return { status: response.status, data, text };
  };
  const signIn = async (email = "priya@example.com", device = "device-aaaa-1111", ip) => {
    const started = await call("/auth/start", { json: { email, device }, ip });
    assert.equal(started.status, 200, JSON.stringify(started.data));
    return call("/auth/verify", { json: { email, code: started.data.code, device }, ip });
  };
  return { env, sent, call, signIn };
}

test("a WAV's length comes from its header, anything else from its size", () => {
  assert.equal(wavSeconds(wav(2)), 2);
  assert.ok(Math.abs(wavSeconds(wav(1.5, 8000)) - 1.5) < 0.001);
  assert.equal(wavSeconds(new Uint8Array(64000)), 2);
  assert.equal(wavSeconds(new Uint8Array(10)), 1);
});

test("a chat's cost counts cached input at its own price", () => {
  const r = rates();
  const paise = chatPaise({ prompt_tokens: 20000, completion_tokens: 1000, prompt_tokens_details: { cached_tokens: 10000 } }, r);
  // 10,000 × ₹10/M + 10,000 × ₹0.25/M + 1,000 × ₹25/M = ₹0.1 + ₹0.0025 + ₹0.025 = 12.75 paise
  assert.ok(Math.abs(paise - 12.75) < 1e-9);
  assert.deepEqual(usageInStream('data: {"x":1}\n\ndata: {"usage":{"prompt_tokens":5}}\n\ndata: [DONE]\n'), { prompt_tokens: 5 });
});

test("a look at the screen: the picture is passed on, held as a picture and not by its size, and kept within limits", async () => {
  const picture = (chars) => "data:image/jpeg;base64," + "A".repeat(chars);
  const look = (address, more = []) => ({
    model: "glm5.3-flash", max_tokens: 400,
    messages: [{ role: "user", content: [{ type: "text", text: "Where is the Save button?" }, { type: "image_url", image_url: { url: address } }, ...more] }],
  });
  // What it's held as: its words, plus a picture's worth, whatever the picture's size.
  const small = chatSize(look(picture(1000)));
  assert.equal(small.pictures, 1);
  assert.ok(small.chars < 200, String(small.chars));
  assert.equal(small.inline, true);
  const r = { inputPerToken: 0.00135, outputPerToken: 0.0045 };
  assert.equal(chatReserve(look(picture(1000)), r), chatReserve(look(picture(250_000)), r));
  assert.ok(chatReserve(look(picture(250_000)), r) < PICTURE_TOKENS * r.inputPerToken + 400 * r.outputPerToken + 1);
  // Plain text is counted as before.
  assert.deepEqual(chatSize({ messages: [{ role: "user", content: "hi" }] }), { chars: 32, pictures: 0, biggest: 0, inline: true });

  const { call, signIn, sent } = setup();
  const token = (await signIn()).data.token;
  const seen = await call("/sarvam/v2/chat/completions", { token, json: look(picture(250_000)) });
  assert.equal(seen.status, 200);
  const passed = JSON.parse(sent.filter((s) => s.url.endsWith("/chat/completions")).at(-1).init.body);
  assert.equal(passed.messages[0].content[1].image_url.url.length, picture(250_000).length);
  // Too big, too many, or a link for Sarvam to fetch: refused before Sarvam is asked.
  const asked = () => sent.filter((s) => s.url.endsWith("/chat/completions")).length;
  const before = asked();
  assert.equal((await call("/sarvam/v2/chat/completions", { token, json: look(picture(800_000)) })).status, 413);
  const five = Array.from({ length: 4 }, () => ({ type: "image_url", image_url: { url: picture(100) } }));
  assert.equal((await call("/sarvam/v2/chat/completions", { token, json: look(picture(100), five) })).status, 413);
  assert.equal((await call("/sarvam/v2/chat/completions", { token, json: look("https://example.com/a.png") })).status, 400);
  assert.equal(asked(), before);
});

test("the month is India's, and renews on the 1st", () => {
  assert.equal(month(Date.parse("2026-12-31T19:00:00Z")), "2027-01"); // 00:30 IST on 1 January
  assert.equal(nextMonthStart(Date.parse("2026-12-16T00:00:00Z")), "2027-01-01");
});

test("tokens: made, read, refused when changed or old", async () => {
  const token = await makeToken("s3cret", { account: "a1", device: "d1" });
  // A token from before computers were counted stands for its install.
  assert.deepEqual(await readToken("s3cret", token), { account: "a1", device: "d1", machine: "install:d1" });
  const withMachine = await makeToken("s3cret", { account: "a1", device: "d1", machine: "m1-" + "a".repeat(64) });
  assert.equal((await readToken("s3cret", withMachine)).machine, "m1-" + "a".repeat(64));
  assert.equal(await readToken("other", token), null);
  assert.equal(await readToken("s3cret", token.slice(0, -2) + "xx"), null);
  const old = await makeToken("s3cret", { account: "a1", device: "d1", now: Date.now() - 200 * 86400e3 });
  assert.equal(await readToken("s3cret", old), null);
});

test("one inbox is one address", () => {
  assert.equal(normalEmail(" Priya.Raman+murmur@Gmail.com "), "priyaraman@gmail.com");
  assert.equal(normalEmail("a+b@company.in"), "a@company.in");
  assert.equal(normalEmail("not an email"), null);
});

test("sign in, then speech and chat are passed on and counted", async () => {
  const { call, signIn, sent, env } = setup();
  const signed = await signIn();
  assert.equal(signed.status, 200);
  assert.equal(signed.data.leftPercent, 100);
  const token = signed.data.token;

  const form = new FormData();
  form.append("file", new Blob([wav(10)], { type: "audio/wav" }), "a.wav");
  form.append("language_code", "unknown");
  const heard = await call("/sarvam/speech-to-text", { token, form });
  assert.equal(heard.status, 200);
  // Only WAV: anything else can't be measured, so it isn't passed on (or charged).
  const mp3 = new FormData();
  mp3.append("file", new Blob([new Uint8Array(4000).fill(7)], { type: "audio/mpeg" }), "a.mp3");
  const refused = await call("/sarvam/speech-to-text", { token, form: mp3 });
  assert.equal(refused.status, 415);
  assert.equal(sent.filter((s) => s.url.endsWith("/speech-to-text")).length, 1);
  assert.equal(heard.data.transcript, "namaste");
  const upstream = sent.find((s) => s.url.endsWith("/speech-to-text"));
  assert.equal(upstream.init.headers["api-subscription-key"], "sk_test");

  const answer = await call("/sarvam/v2/chat/completions", { token, json: { model: "kimi-k3.1-pro", messages: [{ role: "user", content: "hi" }] } });
  assert.equal(answer.status, 200);
  const chat = JSON.parse(sent.find((s) => s.url.endsWith("/chat/completions")).init.body);
  assert.equal(chat.model, "glm5.3-flash"); // a model not priced here gets the default
  assert.equal(chat.max_tokens, 4096);

  const streamed = await call("/sarvam/v2/chat/completions", { token, json: { model: "sarvam-105b", stream: true, messages: [{ role: "user", content: "hi" }] }, headers: { "x-murmur-model": "chosen" } });
  assert.match(streamed.text, /\[DONE\]/);

  const usage = env.DB.raw.prepare("SELECT * FROM usage").get();
  // 10 s of speech (8.167 paise) + the default GLM 5.3 Flash (10,000 × 0.00135 + 10,000 cached × 0.00025 + 1,000 ×
  // 0.0045 = 20.5 paise) + Sarvam 105B streamed (10,000 × 0.001 + 2,000 × 0.0025 = 15 paise)
  assert.ok(Math.abs(usage.paise - (10 * 0.8167 + 20.5 + 15)) < 0.01, String(usage.paise));
  assert.equal(usage.requests, 3);
  assert.equal(usage.speech_seconds, 10);

  const mine = await call("/me", { method: "GET", token });
  assert.equal(mine.data.email, "priya@example.com");
  assert.equal(mine.data.speechMinutes, 0);
});

test("a used-up allowance and the daily cap stop requests, before Sarvam is asked", async () => {
  const { call, signIn, sent, env } = setup({ ALLOWANCE_PAISE: "20" });
  const { data } = await signIn();
  const ask = () => call("/sarvam/v2/chat/completions", { token: data.token, json: { model: "sarvam-105b", messages: [{ role: "user", content: "hi" }] }, headers: { "x-murmur-model": "chosen" } });
  assert.equal((await ask()).status, 200); // 12.75 paise
  assert.equal((await ask()).status, 200); // 25.5: over, after it
  const stopped = await ask();
  assert.equal(stopped.status, 402);
  assert.equal(stopped.data.error.code, "allowance_used");
  assert.equal(sent.filter((s) => s.url.endsWith("/chat/completions")).length, 2);

  env.DB.raw.prepare("INSERT OR REPLACE INTO daily (day, paise) VALUES (?, ?)").run(new Date(Date.now() + 5.5 * 3600e3).toISOString().slice(0, 10), 1e9);
  const other = await signIn("arjun@example.com", "device-bbbb-2222", "5.6.7.8");
  const busy = await call("/sarvam/v2/chat/completions", { token: other.data.token, json: { messages: [{ role: "user", content: "hello" }] } });
  assert.equal(busy.status, 503);
  assert.equal(busy.data.error.code, "busy");
});

test("codes: wrong ones count, five wrong end it, an old one expires", async () => {
  const { call, env } = setup();
  const started = await call("/auth/start", { json: { email: "a@example.com", device: "device-1234-5678" } });
  for (let i = 0; i < 5; i++) {
    const wrong = await call("/auth/verify", { json: { email: "a@example.com", code: "000000" === started.data.code ? "111111" : "000000", device: "device-1234-5678" } });
    assert.equal(wrong.data.error.code, "code_wrong");
  }
  const locked = await call("/auth/verify", { json: { email: "a@example.com", code: started.data.code, device: "device-1234-5678" } });
  assert.equal(locked.data.error.code, "code_tries");
  await call("/auth/start", { json: { email: "b@example.com", device: "device-1234-5678" } });
  env.DB.raw.prepare("UPDATE codes SET expires = 0").run();
  const late = await call("/auth/verify", { json: { email: "b@example.com", code: "123456", device: "device-1234-5678" } });
  assert.equal(late.data.error.code, "code_expired");
});

test("throwaway inboxes, and too many codes, are refused", async () => {
  const { call } = setup();
  assert.equal((await call("/auth/start", { json: { email: "x@mailinator.com", device: "device-1234-5678" } })).data.error.code, "throwaway_email");
  for (let i = 0; i < 5; i++) await call("/auth/start", { json: { email: "c@example.com", device: "device-1234-5678" } });
  assert.equal((await call("/auth/start", { json: { email: "c@example.com", device: "device-1234-5678" } })).status, 429);
});

test("an account has three devices at most, and a device two accounts a month", async () => {
  const { signIn } = setup();
  for (const [i, ip] of [[1, "9.0.0.1"], [2, "9.0.0.2"], [3, "9.0.0.3"]]) assert.equal((await signIn("d@example.com", `device-0000-000${i}`, ip)).status, 200);
  assert.equal((await signIn("d@example.com", "device-0000-0004", "9.0.0.4")).data.error.code, "too_many_devices");
  assert.equal((await signIn("e@example.com", "device-0000-0001", "9.0.0.5")).status, 200);
  assert.equal((await signIn("f@example.com", "device-0000-0001", "9.0.0.6")).data.error.code, "device_switching");
});

test("nothing passes without a good token", async () => {
  const { call } = setup();
  assert.equal((await call("/sarvam/translate", { json: { input: "hi" } })).status, 401);
  assert.equal((await call("/sarvam/translate", { json: { input: "hi" }, token: "made.up" })).status, 401);
  assert.equal((await call("/me", { method: "GET" })).status, 401);
});

test("signing out stops this device's token at once", async () => {
  const { call, signIn } = setup();
  const { data } = await signIn();
  assert.equal((await call("/me", { method: "GET", token: data.token })).status, 200);
  assert.equal((await call("/auth/signout", { token: data.token })).status, 200);
  assert.equal((await call("/me", { method: "GET", token: data.token })).status, 401);
  assert.equal((await call("/sarvam/v2/chat/completions", { token: data.token, json: { messages: [] } })).status, 401);
  // Signing out again, or with no token, is fine (the app does it best-effort).
  assert.equal((await call("/auth/signout", { token: data.token })).status, 200);
  assert.equal((await call("/auth/signout", {})).status, 200);
});

test("deleting the account signs out every device, keeps no email, and a new sign-up doesn't get a fresh allowance", async () => {
  const { env, call, signIn } = setup({ ALLOWANCE_PAISE: "40" });
  const a = (await signIn("priya@example.com", "device-aaaa-1111")).data;
  const b = (await signIn("priya@example.com", "device-bbbb-2222")).data;
  await call("/sarvam/v2/chat/completions", { token: a.token, json: { model: "sarvam-105b", messages: [{ role: "user", content: "hi" }] } });
  const spent = (await call("/me", { method: "GET", token: a.token })).data.usedPaise;
  assert.ok(spent > 0);
  assert.equal((await call("/account/delete", { token: a.token })).status, 200);
  assert.equal((await call("/me", { method: "GET", token: a.token })).status, 401);
  assert.equal((await call("/me", { method: "GET", token: b.token })).status, 401, "every device is signed out");
  const rows = JSON.stringify([
    ...env.DB.raw.prepare("SELECT * FROM accounts").all(), ...env.DB.raw.prepare("SELECT * FROM usage").all(),
    ...env.DB.raw.prepare("SELECT * FROM devices").all(), ...env.DB.raw.prepare("SELECT * FROM codes").all(),
  ]);
  assert.ok(!rows.includes("priya"), rows);
  const again = (await signIn("priya@example.com", "device-aaaa-1111")).data;
  assert.equal(again.usedPaise, spent, "this month's spending carries over");
});

test("codes are stored keyed with the server secret, never as a plain hash", async () => {
  const { env, call } = setup();
  const started = await call("/auth/start", { json: { email: "priya@example.com", device: "device-aaaa-1111" } });
  const { hash } = env.DB.raw.prepare("SELECT hash FROM codes").get();
  const plain = Buffer.from(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`priya@example.com:${started.data.code}`)))
    .toString("base64url");
  assert.notEqual(hash, plain);
});

test("the sign-in email: code in the subject and body, text and HTML, one email per code", async () => {
  const { sent, call } = setup({ DEV: "", RESEND_API_KEY: "re_test" });
  const original = globalThis.fetch;
  globalThis.fetch = async (url, init) => {
    if (String(url).startsWith("https://api.resend.com")) { sent.push({ url: String(url), init }); return Response.json({ id: "x" }); }
    return original(url, init);
  };
  const r = await call("/auth/start", { json: { email: "Priya@Example.com ", device: "device-aaaa-1111" } });
  assert.equal(r.status, 200);
  assert.equal(r.data.code, undefined, "the code never comes back without DEV");
  const mail = sent.find((s) => s.url.startsWith("https://api.resend.com"));
  const body = JSON.parse(mail.init.body);
  const code = body.subject.slice(0, 6);
  assert.match(code, /^\d{6}$/);
  assert.ok(body.text.includes(`${code.slice(0, 3)} ${code.slice(3)}`));
  assert.ok(body.html.includes(`${code.slice(0, 3)} ${code.slice(3)}`));
  assert.ok(body.html.includes("stay on your computer"));
  assert.deepEqual(body.to, ["Priya@Example.com"]);
  assert.ok(mail.init.headers["idempotency-key"]);
});

test("a failed email leaves no usable code, and a server without its secret refuses sign-in", async () => {
  const { env, call } = setup({ DEV: "", RESEND_API_KEY: "re_test" });
  globalThis.fetch = async () => new Response("domain not verified", { status: 403 });
  const r = await call("/auth/start", { json: { email: "priya@example.com", device: "device-aaaa-1111" } });
  assert.equal(r.status, 502);
  assert.equal(r.data.error.code, "email_failed");
  assert.equal(env.DB.raw.prepare("SELECT COUNT(*) AS n FROM codes").get().n, 0);
  const bare = setup({ TOKEN_SECRET: "" });
  assert.equal((await bare.call("/auth/start", { json: { email: "priya@example.com", device: "device-aaaa-1111" } })).status, 503);
});

test("the daily clean-up removes old codes, old limits and long-unseen devices", async () => {
  const { env, signIn } = setup();
  await signIn();
  const { cleanUp } = await import("../src/index.js");
  env.DB.raw.prepare("INSERT INTO codes (email, hash, expires, tries) VALUES ('x@y.com', 'h', 1, 0)").run();
  env.DB.raw.prepare("INSERT INTO limits (key, hour, count) VALUES ('k', '2000-01-01T00', 1)").run();
  env.DB.raw.prepare("UPDATE devices SET last_seen = 1").run();
  await cleanUp(env);
  assert.equal(env.DB.raw.prepare("SELECT COUNT(*) AS n FROM codes").get().n, 0);
  assert.equal(env.DB.raw.prepare("SELECT COUNT(*) AS n FROM limits WHERE hour = '2000-01-01T00'").get().n, 0);
  assert.equal(env.DB.raw.prepare("SELECT COUNT(*) AS n FROM devices").get().n, 0);
});

// MARK: Live mode

import { audioSeconds, bridge, LiveMeter, liveParams } from "../src/meter.js";

test("Live asks Sarvam for its realtime model with Murmur's settings only", () => {
  const p = liveParams(new URLSearchParams("language_code=hi-IN&model=saarika:v9&mode=codemix&sample_rate=16000&silence_duration_ms=800&evil=1"));
  assert.equal(p.toString(), "language_code=hi-IN&model=saaras%3Av4&stream_type=fast&mode=codemix&encoding=linear16&sample_rate=16000&silence_duration_ms=800");
  const odd = liveParams(new URLSearchParams("language_code=../../x&mode=x&sample_rate=44100&silence_duration_ms=99999"));
  assert.equal(odd.get("language_code"), "hi-IN");
  assert.equal(odd.get("mode"), "codemix");
  assert.equal(odd.get("sample_rate"), "16000");
  assert.equal(odd.get("silence_duration_ms"), "800");
});

test("Live's audio is measured, charged as it goes, and stops when the allowance runs out", () => {
  const second = Buffer.alloc(32000).toString("base64"); // one second at 16 kHz, 16-bit
  assert.ok(Math.abs(audioSeconds(second, 16000) - 1) < 1e-9);
  const meter = new LiveMeter({ rate: 16000, perSecond: 0.8167, leftPaise: 50, chargeEvery: 30 });
  let charged = 0;
  let stop = null;
  let forwarded = 0;
  for (let i = 0; i < 70 && !stop; i++) {
    const r = meter.seen(JSON.stringify({ event: "audio_input", audio: second }));
    if (r.charge) charged += r.charge;
    if (r.forward) forwarded++;
    stop = r.stop || null;
  }
  // 50 paise at 0.8167 a second: 61 seconds go through, the 62nd stops it.
  assert.equal(forwarded, 61);
  assert.equal(stop.code, "allowance_used");
  assert.equal(charged + meter.finish(), 62);
  assert.deepEqual(meter.seen('{"event":"config","x":1}'), {});
  assert.deepEqual(meter.seen("not json"), {});
  assert.equal(meter.seen('{"event":"end"}').forward, '{"event":"end"}');
});

test("Murmur's own audio message goes on as it is, measured by its length; anything else is read and rewritten", () => {
  const fresh = () => new LiveMeter({ rate: 16000, perSecond: 0.8167, leftPaise: 1e9, chargeEvery: 1e9 });
  // Every padding there is (0, 1 and 2 bytes short of a full group), and nothing at all: the same seconds either way.
  for (const bytes of [0, 2, 1278, 1279, 1280, 1281, 32000]) {
    const audio = Buffer.alloc(bytes, 0xfb).toString("base64");
    const own = `{"event":"audio_input","audio":"${audio}"}`;
    const fast = fresh();
    const slow = fresh();
    assert.equal(fast.seen(own).forward, own, `${bytes} bytes: sent on untouched`);
    slow.seen(JSON.stringify({ audio, event: "audio_input" })); // the same message in another order: the slow way
    assert.ok(Math.abs(fast.seconds - slow.seconds) < 1e-12, `${bytes} bytes: ${fast.seconds} against ${slow.seconds}`);
    assert.ok(Math.abs(fast.seconds - audioSeconds(audio, 16000)) < 1e-12);
  }
  // Nothing rides along: a quote or a backslash in the audio, or a second field, is not Murmur's form. Such a message
  // is read as JSON, and only its event and audio are written out again.
  const meter = fresh();
  const sneaky = '{"event":"audio_input","audio":"AAAA","config":{"model":"other"},"x":"}';
  assert.deepEqual(meter.seen(sneaky), {}, "not JSON at all: dropped");
  const extra = meter.seen('{"event":"audio_input","audio":"AAAA","config":{"model":"other"},"x":""}').forward;
  assert.deepEqual(JSON.parse(extra), { event: "audio_input", audio: "AAAA" });
  const escaped = meter.seen('{"event":"audio_input","audio":"AA\\u0022,\\u0022event\\u0022:\\u0022end"}').forward;
  assert.deepEqual(Object.keys(JSON.parse(escaped)), ["event", "audio"]);
  assert.equal(JSON.parse(escaped).event, "audio_input");
  assert.deepEqual(meter.seen('{"event":"config","audio":"AAAA"}'), {});
  // The allowance and the length still stop it on this path.
  const short = new LiveMeter({ rate: 16000, perSecond: 0.8167, leftPaise: 1, chargeEvery: 30 });
  const two = `{"event":"audio_input","audio":"${Buffer.alloc(64000).toString("base64")}"}`;
  assert.equal(short.seen(two).stop?.code, "allowance_used");
});

test("the bridge: an idle session is closed, and one that sends isn't, without a timer set for every message", () => {
  let now = 0;
  let set = 0;
  const pending = new Map();
  const timers = {
    setTimeout: (f, ms) => { set++; pending.set(set, { f, at: now + ms }); return set; },
    clearTimeout: (id) => pending.delete(id),
  };
  const advance = (ms) => { now += ms; for (const [id, t] of [...pending]) if (t.at <= now) { pending.delete(id); t.f(); } };
  const socket = () => {
    const handlers = {};
    return { sent: [], closed: null, addEventListener: (t, f) => { handlers[t] = f; }, emit: (t, d) => handlers[t]?.(d),
      send(d) { this.sent.push(d); }, close(c) { this.closed = c; } };
  };
  const app = socket();
  const sarvam = socket();
  bridge(app, sarvam, new LiveMeter({ rate: 16000, perSecond: 0.8167, leftPaise: 1e9 }), { charge() {}, timers });
  const chunk = `{"event":"audio_input","audio":"${Buffer.alloc(1280).toString("base64")}"}`; // 40 ms, as the app sends
  const before = set;
  for (let second = 0; second < 300; second++) {
    for (let i = 0; i < 25; i++) app.emit("message", { data: chunk });
    advance(1000);
  }
  assert.equal(app.closed, null, "five minutes of audio: still open");
  assert.equal(sarvam.sent.length, 7500);
  assert.ok(set - before <= 6, `timers set for 7,500 messages: ${set - before}`);
  // The last check came as the audio stopped, so the next one, a minute on, finds it silent (at most two minutes).
  advance(59_000);
  assert.equal(app.closed, null);
  advance(2_000);
  assert.equal(app.closed, 1008, "silent for a minute: closed");
});

test("the bridge: audio up through the meter, Sarvam's words down, both closed together, the rest charged once", () => {
  const socket = () => {
    const handlers = {};
    return {
      sent: [], closed: null,
      addEventListener: (type, f) => { handlers[type] = f; },
      emit: (type, data) => handlers[type]?.(data),
      send(data) { this.sent.push(data); },
      close(code) { this.closed = code; },
    };
  };
  const app = socket();
  const sarvam = socket();
  const charges = [];
  bridge(app, sarvam, new LiveMeter({ rate: 16000, perSecond: 0.8167, leftPaise: 10000 }), { charge: (s) => charges.push(s) });
  const half = Buffer.alloc(16000).toString("base64");
  app.emit("message", { data: JSON.stringify({ event: "audio_input", audio: half, extra: "dropped" }) });
  assert.deepEqual(JSON.parse(sarvam.sent[0]), { event: "audio_input", audio: half });
  sarvam.emit("message", { data: '{"event":"transcript.final","utterance_idx":0,"text":"WhatsApp kholo"}' });
  assert.equal(app.sent[0], '{"event":"transcript.final","utterance_idx":0,"text":"WhatsApp kholo"}');
  app.emit("close", {});
  app.emit("close", {});
  assert.equal(sarvam.closed, 1000);
  assert.deepEqual(charges, [0.5]);
});

test("Live needs a WebSocket and a signed-in account", async () => {
  const { call, signIn } = setup();
  assert.equal((await call("/sarvam/live", { method: "GET" })).status, 426);
  const signed = await signIn();
  const env2 = setup();
  const noToken = await worker.fetch(new Request("https://cloud.test/sarvam/live", { headers: { upgrade: "websocket" } }), env2.env, { waitUntil() {} });
  assert.equal(noToken.status, 401);
  assert.ok(signed.data.token);
});

test("the models: listed for the apps, each charged at its own price, reasoning set as each takes it", async () => {
  const { env, sent, call, signIn } = setup();
  const list = await call("/models", { method: "GET" });
  assert.equal(list.status, 200);
  assert.equal(list.data.default, "glm5.3-flash");
  assert.deepEqual(list.data.models.map((m) => m.id), ["glm5.3-flash", "gemma4", "deepseekv4.1-flash-1214", "glm5.3", "sarvam-105b"]);
  assert.deepEqual(catalogue().models.length, MODELS.filter((m) => !m.hidden).length);

  const { data } = await signIn();
  const ask = async (json, headers = {}) => {
    sent.length = 0;
    const r = await call("/sarvam/v2/chat/completions", { token: data.token, json: { messages: [{ role: "user", content: "hi" }], ...json }, headers });
    assert.equal(r.status, 200);
    return JSON.parse(sent.find((s) => s.url.endsWith("/chat/completions")).init.body);
  };
  // An app before 1.10.2 always named Sarvam 105B: it gets the default now. A chosen one is kept.
  let up = await ask({ model: "sarvam-105b", reasoning_effort: "none", max_tokens: 600 });
  assert.equal(up.model, "glm5.3-flash");
  assert.equal(up.reasoning_effort, "low"); // GLM always thinks; "none" would be refused
  assert.equal(up.max_tokens, 600 + 1024); // room for the thinking
  up = await ask({ model: "sarvam-105b", reasoning_effort: "none", max_tokens: 600 }, { "x-murmur-model": "chosen" });
  assert.equal(up.model, "sarvam-105b");
  assert.equal(up.reasoning_effort, "none");
  assert.equal(up.max_tokens, 600);
  up = await ask({ model: "glm5.3", reasoning_effort: "none", max_tokens: 600 }, { "x-murmur-model": "chosen" });
  assert.equal(up.model, "glm5.3");
  assert.equal(up.reasoning_effort, "low"); // the big GLM always thinks too
  up = await ask({ model: "gemma4", reasoning_effort: "none" }, { "x-murmur-model": "chosen" });
  assert.equal(up.model, "gemma4");
  assert.equal(up.reasoning_effort, undefined); // Gemma takes no reasoning setting
  up = await ask({ model: "deepseekv4.1-flash-1214", reasoning_effort: "medium", max_tokens: 9000 }, { "x-murmur-model": "chosen" });
  assert.equal(up.reasoning_effort, "none"); // not one it takes: the quick one
  assert.equal(up.max_tokens, 4096);

  // Charged at the model's price: 10,000 new and 10,000 cached tokens in, 1,000 out (the stand-in's usage).
  const before = env.DB.raw.prepare("SELECT paise FROM usage").get().paise;
  await ask({ model: "glm5.3-flash" }, { "x-murmur-model": "chosen" });
  const glm = env.DB.raw.prepare("SELECT paise FROM usage").get().paise - before;
  assert.ok(Math.abs(glm - (10000 * 13.5 + 10000 * 2.5 + 1000 * 45) / 10000) < 1e-6, String(glm));
  const mid = env.DB.raw.prepare("SELECT paise FROM usage").get().paise;
  await ask({ model: "gemma4" }, { "x-murmur-model": "chosen" });
  const gemma = env.DB.raw.prepare("SELECT paise FROM usage").get().paise - mid;
  assert.ok(Math.abs(gemma - (10000 * 35 + 10000 * 10 + 1000 * 90) / 10000) < 1e-6, String(gemma));
});
