// Ways someone might try to get more out of Murmur Cloud than their allowance, each tried for real against the Worker
// with stand-ins for D1 (SQLite), Sarvam and the email service. `npm test`. SRC=<folder> runs them against another
// copy of src/ (to show what an older Worker let through).
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";

const SRC = process.env.SRC || new URL("../src/", import.meta.url).pathname;
const worker = (await import(`${SRC}/index.js`)).default;
const index = await import(`${SRC}/index.js`);
const meter = await import(`${SRC}/meter.js`);
const SCHEMA = process.env.SCHEMA || new URL("../schema.sql", import.meta.url).pathname;

function d1() {
  const db = new DatabaseSync(":memory:");
  db.exec(readFileSync(SCHEMA, "utf8"));
  // Every statement waits a moment, as a real database does, so requests sent together really overlap.
  const tick = () => new Promise((r) => setTimeout(r, 1));
  const statement = (sql, args = []) => ({
    sql, args,
    bind: (...a) => statement(sql, a),
    first: async () => { await tick(); return db.prepare(sql).get(...args) ?? null; },
    all: async () => { await tick(); return { results: db.prepare(sql).all(...args) }; },
    run: async () => { await tick(); return db.prepare(sql).run(...args); },
  });
  return { prepare: (sql) => statement(sql), batch: async (list) => { await tick(); for (const s of list) db.prepare(s.sql).run(...s.args); }, raw: db };
}

export function wav(seconds, rate = 16000, { declared } = {}) {
  const data = Math.round(seconds * rate) * 2;
  const b = new Uint8Array(44 + data);
  const v = new DataView(b.buffer);
  const put = (at, s) => [...s].forEach((c, i) => (b[at + i] = c.charCodeAt(0)));
  put(0, "RIFF"); v.setUint32(4, 36 + data, true); put(8, "WAVE"); put(12, "fmt ");
  v.setUint32(16, 16, true); v.setUint16(20, 1, true); v.setUint16(22, 1, true); v.setUint32(24, rate, true);
  v.setUint32(28, rate * 2, true); v.setUint16(32, 2, true); v.setUint16(34, 16, true);
  put(36, "data"); v.setUint32(40, declared ?? data, true);
  return b;
}

function setup(vars = {}, { slow = 30 } = {}) {
  const env = { DB: d1(), DEV: "1", TOKEN_SECRET: "test-secret-test-secret", SARVAM_API_KEY: "sk_test", ...vars };
  const sent = [];
  globalThis.fetch = async (url, init = {}) => {
    sent.push({ url: String(url), init });
    await new Promise((r) => setTimeout(r, slow)); // Sarvam takes a while to answer
    if (String(url).endsWith("/speech-to-text")) return Response.json({ transcript: "namaste" });
    if (String(url).endsWith("/chat/completions")) {
      const body = JSON.parse(init.body);
      // As a real model counts: about four characters a token in, a thousand tokens out.
      const usage = { prompt_tokens: Math.ceil(JSON.stringify(body.messages).length / 4), completion_tokens: 1000 };
      if (body.stream) {
        const enc = new TextEncoder();
        let i = 0;
        const parts = [`data: ${JSON.stringify({ choices: [{ delta: { content: "Hi" } }] })}\n\n`,
          `data: ${JSON.stringify({ choices: [], usage })}\n\n`, "data: [DONE]\n\n"];
        return new Response(new ReadableStream({
          async pull(c) {
            await new Promise((r) => setTimeout(r, 5));
            if (i < parts.length) c.enqueue(enc.encode(parts[i++])); else c.close();
          },
        }), { headers: { "content-type": "text/event-stream" } });
      }
      return Response.json({ choices: [{ message: { content: "ok" } }], usage });
    }
    return Response.json({ ok: true });
  };
  const waits = [];
  const ctx = { waitUntil: (p) => waits.push(p) };
  const call = async (path, { method = "POST", json, token, form, ip = "1.2.3.4", read = true } = {}) => {
    const headers = { "cf-connecting-ip": ip };
    if (token) headers.authorization = `Bearer ${token}`;
    let body;
    if (json) { headers["content-type"] = "application/json"; body = JSON.stringify(json); }
    if (form) body = form;
    const response = await worker.fetch(new Request(`https://cloud.test${path}`, { method, headers, body }), env, ctx);
    if (!read) return response;
    const text = await response.text();
    let data = null;
    try { data = JSON.parse(text); } catch { data = text; }
    return { status: response.status, data, text };
  };
  const settled = async () => { while (waits.length) await Promise.all(waits.splice(0)); };
  const signIn = async (email = "priya@example.com", device = "device-aaaa-1111", ip = "1.2.3.4", machine) => {
    const started = await call("/auth/start", { json: { email, device, machine }, ip });
    assert.equal(started.status, 200, JSON.stringify(started.data));
    const v = await call("/auth/verify", { json: { email, code: started.data.code, device, machine }, ip });
    assert.equal(v.status, 200, JSON.stringify(v.data));
    return v.data.token;
  };
  // Signing in without asserting it worked (for the refusals).
  const trySignIn = async (email, device, ip, machine) => {
    const started = await call("/auth/start", { json: { email, device, machine }, ip });
    if (started.status !== 200) return started;
    return call("/auth/verify", { json: { email, code: started.data.code, device, machine }, ip });
  };
  const spent = () => env.DB.raw.prepare("SELECT COALESCE(SUM(paise), 0) AS p FROM usage").get().p;
  const toSarvam = (end) => sent.filter((s) => s.url.endsWith(end));
  return { env, sent, call, signIn, trySignIn, settled, spent, toSarvam };
}

// A long prompt (about 10,000 tokens): each of these costs about 12.5 paise.
const chat = (extra = {}) => ({ model: "sarvam-105b", messages: [{ role: "user", content: "x".repeat(40_000) }], ...extra });

test("abuse: 100 requests sent at once can't spend past the allowance", async () => {
  const { call, signIn, settled, spent, toSarvam } = setup({ ALLOWANCE_PAISE: "100" });
  const token = await signIn();
  const replies = await Promise.all(Array.from({ length: 100 }, () => call("/sarvam/v2/chat/completions", { token, json: chat() })));
  await settled();
  const passed = replies.filter((r) => r.status === 200).length;
  // 100 paise allows a handful of these at once (the last may go over by its own cost), never dozens.
  assert.ok(toSarvam("/chat/completions").length <= 8, `${toSarvam("/chat/completions").length} reached Sarvam`);
  assert.ok(passed <= 8, `${passed} passed`);
  assert.ok(spent() <= 100 + 31, `spent ${spent()} of 100`);
});

test("abuse: requests at once from many accounts can't spend past today's cap", async () => {
  const { call, signIn, settled, env } = setup({ DAILY_CAP_PAISE: "100", ACCOUNTS_PER_DOMAIN_A_DAY: "50" });
  const tokens = [];
  for (let i = 0; i < 10; i++) tokens.push(await signIn(`user${i}@example.com`, `device-${i}-xxxxxxxx`, `10.0.0.${i}`));
  await Promise.all(tokens.flatMap((token) => Array.from({ length: 10 }, () => call("/sarvam/v2/chat/completions", { token, json: chat() }))));
  await settled();
  const today = env.DB.raw.prepare("SELECT paise FROM daily").get().paise;
  assert.ok(today <= 100 + 31, `today ${today} of 100`);
});

test("abuse: a streamed chat dropped before its end is still charged", async () => {
  const { call, signIn, settled, spent, toSarvam } = setup();
  const token = await signIn();
  for (let i = 0; i < 5; i++) {
    const response = await call("/sarvam/v2/chat/completions", { token, json: chat({ stream: true }), read: false });
    const reader = response.body.getReader();
    await reader.read(); // the first words, then the app hangs up
    await reader.cancel();
  }
  await settled();
  assert.equal(toSarvam("/chat/completions").length, 5);
  assert.ok(spent() > 0, "five dropped streams were free");
});

test("abuse: a WAV whose header understates its audio is charged for all of it", async () => {
  const { call, signIn, settled, env } = setup();
  const token = await signIn();
  const lies = wav(50, 16000, { declared: 0 }); // 50 s of audio that says it has none
  const form = new FormData();
  form.append("file", new Blob([lies], { type: "audio/wav" }), "a.wav");
  const r = await call("/sarvam/speech-to-text", { token, form });
  await settled();
  const row = env.DB.raw.prepare("SELECT speech_seconds, paise FROM usage").get();
  if (r.status === 200) assert.ok(row.speech_seconds >= 49, `charged ${row?.speech_seconds} s for 50 s`);
  else assert.equal(r.status, 415);
});

test("abuse: a WAV that claims a huge sample rate can't pass as a second", async () => {
  const { call, signIn, settled, env } = setup();
  const token = await signIn();
  const b = wav(50);
  new DataView(b.buffer).setUint32(24, 4_000_000_000, true); // "4 GHz": 1.6 MB would be 0.0002 s
  const form = new FormData();
  form.append("file", new Blob([b], { type: "audio/wav" }), "a.wav");
  const r = await call("/sarvam/speech-to-text", { token, form });
  await settled();
  const row = env.DB.raw.prepare("SELECT speech_seconds FROM usage").get();
  assert.ok(r.status === 415 || (row?.speech_seconds || 0) >= 49, `status ${r.status}, charged ${row?.speech_seconds} s`);
});

test("abuse: speech-to-text passes on only the fields the apps use", async () => {
  const { call, signIn, toSarvam } = setup();
  const token = await signIn();
  const form = new FormData();
  form.append("file", new Blob([wav(2)], { type: "audio/wav" }), "a.wav");
  form.append("model", "saaras:v4");
  form.append("language_code", "hi-IN");
  form.append("with_diarization", "true");
  form.append("num_speakers", "8");
  form.append("model_override", "premium");
  await call("/sarvam/speech-to-text", { token, form });
  const forwarded = toSarvam("/speech-to-text")[0].init.body;
  const names = [...forwarded.keys()].sort();
  assert.deepEqual(names, ["file", "language_code", "model"]);
});

test("abuse: a chat can't ask for more answers, a longer reply under another name, or extras", async () => {
  const { call, signIn, toSarvam } = setup();
  const token = await signIn();
  await call("/sarvam/v2/chat/completions", { token, json: chat({ n: 8, max_completion_tokens: 100000, wiki_grounding: true, max_tokens: undefined }) });
  const body = JSON.parse(toSarvam("/chat/completions")[0].init.body);
  assert.equal(body.n, undefined);
  assert.equal(body.wiki_grounding, undefined);
  assert.equal(body.max_completion_tokens, undefined);
  assert.ok(body.max_tokens <= 4096);
});

test("abuse: an enormous chat request is refused before Sarvam", async () => {
  const { call, signIn, toSarvam } = setup();
  const token = await signIn();
  const r = await call("/sarvam/v2/chat/completions", { token, json: chat({ messages: [{ role: "user", content: "x".repeat(2_000_000) }] }) });
  assert.equal(r.status, 413);
  assert.equal(toSarvam("/chat/completions").length, 0);
});

test("abuse: translation and text to speech (unused by the apps) aren't passed on", async () => {
  const { call, signIn, toSarvam } = setup();
  const token = await signIn();
  const a = await call("/sarvam/translate", { token, json: { source: "x".repeat(4000) } });
  const b = await call("/sarvam/text-to-speech", { token, json: { prompt: "x".repeat(4000), model: "bulbul:v3-pro" } });
  assert.equal(a.status, 404);
  assert.equal(b.status, 404);
  assert.equal(toSarvam("/translate").length + toSarvam("/text-to-speech").length, 0);
});

test("abuse: guessing a code with 300 tries sent at once still gets five", async () => {
  const { call, env } = setup();
  const email = "victim@example.com";
  const started = await call("/auth/start", { json: { email, device: "device-victim-1" } });
  assert.equal(started.status, 200);
  const right = started.data.code;
  const guesses = Array.from({ length: 300 }, (_, i) => String((Number(right) + 1 + i) % 1_000_000).padStart(6, "0"));
  guesses[250] = right; // the right one, after 250 wrong ones
  const replies = await Promise.all(guesses.map((code, i) =>
    call("/auth/verify", { json: { email, code, device: "device-attacker" }, ip: `9.9.${i >> 8}.${i & 255}` })));
  const compared = replies.filter((r) => r.data?.error?.code === "code_wrong" || r.status === 200).length;
  assert.ok(compared <= 5, `${compared} guesses were checked`);
  assert.notEqual(replies[250].status, 200, "the account was taken over");
});

test("abuse: one network can't make accounts on a domain of its own all day", async () => {
  const { call } = setup();
  let made = 0;
  for (let i = 0; i < 20; i++) {
    const email = `farm${i}@my-own-domain.dev`;
    const ip = `203.0.113.${i}`;
    const s = await call("/auth/start", { json: { email, device: `device-farm-${i}-xx` }, ip });
    if (s.status !== 200) continue;
    const v = await call("/auth/verify", { json: { email, code: s.data.code, device: `device-farm-${i}-xx` }, ip });
    if (v.status === 200) made++;
  }
  assert.ok(made <= 5, `${made} accounts made on one domain in a day`);
});

test("abuse: addresses in one IPv6 network count as one network", async () => {
  const { call } = setup();
  let made = 0;
  for (let i = 0; i < 10; i++) {
    const email = `person${i}@gmail.com`;
    const ip = `2001:db8:abcd:12::${(i + 1).toString(16)}`;
    const s = await call("/auth/start", { json: { email, device: `device-v6-${i}-xxxx` }, ip });
    if (s.status !== 200) continue;
    const v = await call("/auth/verify", { json: { email, code: s.data.code, device: `device-v6-${i}-xxxx` }, ip });
    if (v.status === 200) made++;
  }
  assert.ok(made <= 3, `${made} accounts from one /64`);
});

test("abuse: a well-known throwaway inbox can't sign up", async () => {
  const { call } = setup();
  for (const domain of ["yopmail.com", "mail.tm", "1secmail.com", "guerrillamail.net", "burnermail.io"]) {
    const s = await call("/auth/start", { json: { email: `x@${domain}`, device: "device-throw-1" } });
    assert.equal(s.status, 400, domain);
  }
});

test("abuse: an account can't run many Live sessions at once", async () => {
  if (!index.liveStart) assert.fail("there's no limit on Live sessions at once");
  const { env, signIn } = setup();
  await signIn();
  const who = { account: env.DB.raw.prepare("SELECT id FROM accounts").get().id, device: "device-aaaa-1111" };
  const tries = await Promise.all(Array.from({ length: 10 }, () => index.liveStart(env, who)));
  const on = tries.filter((t) => t.id);
  assert.equal(on.length, 2);
  await index.liveEnd(env, who, on[0].id);
  assert.ok((await index.liveStart(env, who)).id, "a place freed when a session ends");
  // A session that ended without saying so frees its place within minutes (it isn't kept alive by its audio).
  assert.ok((await index.liveStart(env, who, Date.now() + 4 * 60e3)).id);
  // One that's still sending audio keeps its place.
  const kept = await index.liveStart(env, who, Date.now() + 8 * 60e3);
  await index.liveAlive(env, who, kept.id, Date.now() + 10 * 60e3);
  assert.ok((await index.liveStart(env, who, Date.now() + 12 * 60e3)).id);
  const full = await index.liveStart(env, who, Date.now() + 12 * 60e3);
  assert.equal(full.refused?.status, 409, "two at once, the kept one among them: the third is refused as already on");
});

test("a computer that dropped out of Live gets back in at once: its new session takes over its own place", async () => {
  const { env, signIn } = setup();
  await signIn();
  const account = env.DB.raw.prepare("SELECT id FROM accounts").get().id;
  const places = () => env.DB.raw.prepare("SELECT COUNT(*) AS n FROM live").get().n;
  const mac = { account, machine: "mac:9f2c-ABCD-1234" };
  // The connection drops twice without the ends being noticed here; each time the Mac connects again.
  const first = await index.liveStart(env, mac);
  const second = await index.liveStart(env, mac);
  const third = await index.liveStart(env, mac);
  assert.ok(first.id && second.id && third.id, "never refused as already on");
  assert.equal(places(), 1, "one computer holds one place");
  // Another computer on the account still takes a place of its own, and a third is one too many.
  assert.ok((await index.liveStart(env, { account, machine: "mac:other-0001" })).id);
  assert.equal((await index.liveStart(env, { account, machine: "mac:third-0002" })).refused?.status, 409);
  // The session is still kept alive and ended by its id.
  await index.liveAlive(env, mac, third.id);
  await index.liveEnd(env, mac, third.id);
  assert.equal(places(), 1);
});

function fakeTimers() {
  let now = 0;
  const pending = new Map();
  let next = 1;
  return {
    setTimeout: (f, ms) => { const id = next++; pending.set(id, { f, at: now + ms }); return id; },
    clearTimeout: (id) => pending.delete(id),
    advance(ms) {
      now += ms;
      for (const [id, t] of [...pending]) if (t.at <= now) { pending.delete(id); t.f(); }
    },
  };
}
function socket() {
  const handlers = {};
  return {
    sent: [], closed: null,
    addEventListener: (type, f) => { handlers[type] = f; },
    emit: (type, data) => handlers[type]?.(data),
    send(data) { this.sent.push(data); },
    close(code) { this.closed = code; },
  };
}

test("abuse: a Live session left open without audio is closed", () => {
  const timers = fakeTimers();
  const app = socket(), sarvam = socket();
  let ended = false;
  meter.bridge(app, sarvam, new meter.LiveMeter({ rate: 16000, perSecond: 0.8167, leftPaise: 10000 }),
    { charge() {}, onEnd: () => { ended = true; }, timers });
  timers.advance(59_000);
  assert.equal(app.closed, null);
  timers.advance(2_000);
  assert.equal(app.closed, 1008, "an idle session stayed open");
  assert.ok(ended);
});

test("abuse: a Live session can't stay open past its length, audio or not", () => {
  const timers = fakeTimers();
  const app = socket(), sarvam = socket();
  meter.bridge(app, sarvam, new meter.LiveMeter({ rate: 16000, perSecond: 0.8167, leftPaise: 1e9 }), { charge() {}, timers });
  const tick = Buffer.alloc(320).toString("base64"); // 10 ms of audio, sent now and then: never "too long" by audio
  for (let i = 0; i < 70; i++) { timers.advance(30_000); app.emit("message", { data: JSON.stringify({ event: "audio_input", audio: tick }) }); }
  assert.equal(app.closed, 1008, "the session ran 35 minutes");
});

test("abuse: Live stops when the allowance is spent elsewhere meanwhile", () => {
  const timers = fakeTimers();
  const app = socket(), sarvam = socket();
  const handle = meter.bridge(app, sarvam, new meter.LiveMeter({ rate: 16000, perSecond: 0.8167, leftPaise: 1e9 }), { charge() {}, timers });
  assert.ok(handle?.stop, "nothing can stop a running session");
  handle.stop("allowance_used", "used up");
  assert.equal(app.closed, 1008);
  assert.match(app.sent.at(-1), /allowance_used/);
});

// The same computer (its signature as the apps make it) with new emails and new installs.
const MAC = "m1-" + "ab".repeat(32);

test("abuse: a new email on the same computer doesn't bring a new allowance", async () => {
  const { call, signIn, settled } = setup({ ALLOWANCE_PAISE: "40", ACCOUNTS_PER_MACHINE_A_MONTH: "5" });
  const first = await signIn("first@example.com", "install-one-1111", "1.1.1.1", MAC);
  while ((await call("/sarvam/v2/chat/completions", { token: first, json: chat() })).status === 200) await settled();
  await settled();
  // A reinstall (new device id), a new email, another network: still this computer.
  const second = await signIn("second@example.org", "install-two-2222", "2.2.2.2", MAC);
  const r = await call("/sarvam/v2/chat/completions", { token: second, json: chat() });
  assert.equal(r.status, 402, `the second email got ${r.status}`);
  assert.match(r.data.error.message, /This computer's free Murmur Cloud allowance/);
  const me = await call("/me", { method: "GET", token: second });
  assert.equal(me.data.leftPercent, 0);
  // Another computer with that second email is its own computer.
  const elsewhere = await signIn("second@example.org", "install-three-33", "3.3.3.3", "m1-" + "cd".repeat(32));
  assert.equal((await call("/sarvam/v2/chat/completions", { token: elsewhere, json: chat() })).status, 200);
});

test("abuse: one computer signs in to two accounts a month at most, whatever its installs", async () => {
  const { trySignIn } = setup();
  const results = [];
  for (let i = 0; i < 4; i++) results.push((await trySignIn(`acct${i}@example.com`, `install-${i}-abcdefgh`, `4.4.4.${i}`, MAC)).status);
  assert.deepEqual(results, [200, 200, 403, 403]);
});

test("abuse: a made-up computer signature is refused, and apps that send none can be required to", async () => {
  const { call } = setup();
  const odd = await call("/auth/start", { json: { email: "a@example.com", device: "install-odd-1111", machine: "my-mac" } });
  assert.equal(odd.status, 400);
  const { call: strict } = setup({ REQUIRE_MACHINE: "1" });
  const old = await strict("/auth/start", { json: { email: "a@example.com", device: "install-old-1111" } });
  assert.equal(old.status, 400);
  assert.equal(old.data.error.code, "bad_device");
  const now = await strict("/auth/start", { json: { email: "a@example.com", device: "install-new-1111", machine: MAC } });
  assert.equal(now.status, 200);
});

test("abuse: Live counts against the computer too", async () => {
  if (!index.liveStart) return;
  const { env, signIn, call, settled } = setup({ ALLOWANCE_PAISE: "40", ACCOUNTS_PER_MACHINE_A_MONTH: "5" });
  const first = await signIn("first@example.com", "install-one-1111", "1.1.1.1", MAC);
  while ((await call("/sarvam/v2/chat/completions", { token: first, json: chat() })).status === 200) await settled();
  await settled();
  const second = await signIn("second@example.org", "install-two-2222", "2.2.2.2", MAC);
  const r = await worker.fetch(new Request("https://cloud.test/sarvam/live", { headers: { upgrade: "websocket", authorization: `Bearer ${second}` } }), env, { waitUntil() {} });
  assert.equal(r.status, 402);
});
