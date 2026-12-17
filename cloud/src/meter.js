// What each request costs, in paise, at Sarvam's prices (docs.sarvam.ai/api/pricing, December 2026; set in
// wrangler.toml so a new price or the programme's plan rates need no code change). Free of Cloudflare: tested in Node.

export function rates(env = {}) {
  const n = (key, fallback) => (env[key] !== undefined && env[key] !== "" ? Number(env[key]) : fallback);
  return {
    // Speech to text: ₹0.49 a minute (pay as you go), billed by the second.
    speechPerSecond: n("PAISE_PER_SPEECH_SECOND", 49 / 60),
    // Sarvam 105B: ₹10 / ₹0.25 (cached) / ₹25 per million tokens in, cached in, out.
    inputPerToken: n("PAISE_PER_INPUT_TOKEN", 1000 / 1e6),
    cachedPerToken: n("PAISE_PER_CACHED_TOKEN", 25 / 1e6),
    outputPerToken: n("PAISE_PER_OUTPUT_TOKEN", 2500 / 1e6),
    // Translate ₹2 and text to speech ₹3 (Bulbul v3) per thousand characters.
    translatePerChar: n("PAISE_PER_TRANSLATE_CHAR", 0.2),
    speakPerChar: n("PAISE_PER_SPEAK_CHAR", 0.3),
  };
}

// How long a WAV is, from its header (the app sends 16 kHz mono 16-bit pieces). Anything else: by its size, as if it
// were that format, rounded up, so an odd file can't be free.
// Whether it's a WAV file (the apps send nothing else; anything else can't be measured, so it isn't passed on).
export function isWav(bytes) {
  const b = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  const text = (at, n) => String.fromCharCode(...b.subarray(at, at + n));
  return b.length >= 44 && text(0, 4) === "RIFF" && text(8, 4) === "WAVE";
}

export function wavSeconds(bytes) {
  const b = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  const text = (at, n) => String.fromCharCode(...b.subarray(at, at + n));
  if (b.length >= 44 && text(0, 4) === "RIFF" && text(8, 4) === "WAVE") {
    const view = new DataView(b.buffer, b.byteOffset, b.byteLength);
    let at = 12;
    let rate = 16000, channels = 1, bits = 16;
    while (at + 8 <= b.length) {
      const id = text(at, 4);
      const size = view.getUint32(at + 4, true);
      if (id === "fmt " && at + 24 <= b.length) {
        channels = view.getUint16(at + 10, true) || 1;
        rate = view.getUint32(at + 12, true) || 16000;
        bits = view.getUint16(at + 22, true) || 16;
      } else if (id === "data") {
        const length = Math.min(size, b.length - at - 8);
        return length / (rate * channels * (bits / 8));
      }
      at += 8 + size + (size % 2);
    }
  }
  return Math.max(1, b.length / 32000);
}

// A chat reply's cost from its usage ({prompt_tokens, completion_tokens, prompt_tokens_details: {cached_tokens}}).
export function chatPaise(usage, r) {
  if (!usage) return 0;
  const input = Number(usage.prompt_tokens || 0);
  const cached = Math.min(input, Number(usage.prompt_tokens_details?.cached_tokens || usage.cached_tokens || 0));
  const output = Number(usage.completion_tokens || 0);
  return (input - cached) * r.inputPerToken + cached * r.cachedPerToken + output * r.outputPerToken;
}

// A chat request with no usage in its reply (the connection dropped): what was sent, as if none of it was cached.
export function chatGuess(body, r) {
  const chars = JSON.stringify(body?.messages || []).length;
  return Math.ceil(chars / 3) * r.inputPerToken + Number(body?.max_tokens || 512) * r.outputPerToken;
}

// The characters of a translate or text-to-speech request ({input} or {inputs: [...]} or {text}).
export function textChars(body) {
  const parts = [body?.input, body?.text, ...(Array.isArray(body?.inputs) ? body.inputs : [])];
  return parts.filter((p) => typeof p === "string").reduce((n, p) => n + p.length, 0);
}

// The usage at the end of a streamed reply: the last "data:" line with a usage object.
export function usageInStream(text) {
  let found = null;
  for (const line of text.split("\n")) {
    if (!line.startsWith("data:")) continue;
    const data = line.slice(5).trim();
    if (!data || data === "[DONE]") continue;
    try {
      const chunk = JSON.parse(data);
      if (chunk.usage) found = chunk.usage;
    } catch { /* a line split across chunks: the whole text is read again at the end */ }
  }
  return found;
}

// This month ("2026-12") and today ("2026-12-16"), in India's time: the allowance renews at midnight IST on the 1st.
export function month(now = Date.now()) {
  return new Date(now + 5.5 * 3600e3).toISOString().slice(0, 7);
}
export function day(now = Date.now()) {
  return new Date(now + 5.5 * 3600e3).toISOString().slice(0, 10);
}
export function nextMonthStart(now = Date.now()) {
  const [y, m] = month(now).split("-").map(Number);
  return `${m === 12 ? y + 1 : y}-${String(m === 12 ? 1 : m + 1).padStart(2, "0")}-01`;
}

// MARK: Live (Sarvam's streaming speech-to-text, through Murmur Cloud)

// The longest one Live session may listen for; the app starts a new one after.
export const LIVE_MAX_SECONDS = 30 * 60;

// What a Live session may ask Sarvam for: its realtime model with Murmur's settings, nothing else passed through.
export function liveParams(search) {
  const p = new URLSearchParams();
  const language = search.get("language_code") || "";
  p.set("language_code", /^[a-z]{2}-IN$/.test(language) || language === "unknown" ? language : "hi-IN");
  p.set("model", "saaras:v4");
  p.set("stream_type", search.get("stream_type") === "standard" ? "standard" : "fast");
  const mode = search.get("mode") || "";
  p.set("mode", ["codemix", "transcribe", "translit", "translate", "verbatim"].includes(mode) ? mode : "codemix");
  p.set("encoding", "linear16");
  const rate = Number(search.get("sample_rate"));
  p.set("sample_rate", rate === 8000 || rate === 16000 ? String(rate) : "16000");
  const silence = Number(search.get("silence_duration_ms"));
  p.set("silence_duration_ms", String(silence >= 300 && silence <= 2000 ? Math.round(silence) : 800));
  return p;
}

// Seconds of 16-bit mono audio in a base64 piece.
export function audioSeconds(base64, rate) {
  const padding = base64.endsWith("==") ? 2 : base64.endsWith("=") ? 1 : 0;
  return Math.max(0, (base64.length * 3) / 4 - padding) / 2 / rate;
}

// What the app sends in a Live session, measured: only Sarvam's audio and end messages go on (in Murmur's own form);
// the audio is counted, charged every `chargeEvery` seconds, and stops the session when the allowance (or the
// session's length) runs out.
export class LiveMeter {
  constructor({ rate = 16000, perSecond, leftPaise, maxSeconds = LIVE_MAX_SECONDS, chargeEvery = 30 }) {
    Object.assign(this, { rate, perSecond, leftPaise, maxSeconds, chargeEvery });
    this.seconds = 0;
    this.uncharged = 0;
  }

  // One message from the app: {forward} to send on, {stop: {code, message}} to end the session, {charge} seconds due.
  seen(text) {
    if (typeof text !== "string" || text.length > 400_000) return {};
    let message;
    try { message = JSON.parse(text); } catch { return {}; }
    if (message?.event === "end") return { forward: JSON.stringify({ event: "end" }) };
    if (message?.event !== "audio_input" || typeof message.audio !== "string") return {};
    const seconds = audioSeconds(message.audio, this.rate);
    this.seconds += seconds;
    this.uncharged += seconds;
    const result = {};
    if (this.uncharged >= this.chargeEvery) {
      result.charge = this.uncharged;
      this.uncharged = 0;
    }
    if (this.seconds * this.perSecond > this.leftPaise) {
      result.stop = { code: "allowance_used", message: "Your free Murmur Cloud allowance for this month is used up. Live mode stops here." };
    } else if (this.seconds > this.maxSeconds) {
      result.stop = { code: "too_long", message: "Live mode listened for 30 minutes. Start it again to go on." };
    } else {
      result.forward = JSON.stringify({ event: "audio_input", audio: message.audio });
    }
    return result;
  }

  // What's still to charge when the session ends.
  finish() {
    const rest = this.uncharged;
    this.uncharged = 0;
    return rest;
  }
}

// The app's socket to Sarvam's and back: what Sarvam says goes to the app as it is; what the app says goes through the
// meter. Either side closing closes both, and what's left is charged once.
export function bridge(app, sarvam, meter, { charge }) {
  let ended = false;
  const end = (code = 1000, reason = "") => {
    if (ended) return;
    ended = true;
    const rest = meter.finish();
    if (rest > 0) charge(rest);
    try { app.close(code, reason); } catch { /* already closed */ }
    try { sarvam.close(1000, "done"); } catch { /* already closed */ }
  };
  app.addEventListener("message", (event) => {
    const result = meter.seen(event.data);
    if (result.charge) charge(result.charge);
    if (result.stop) {
      try { app.send(JSON.stringify({ event: "error", code: result.stop.code, is_fatal: true, message: result.stop.message })); } catch { /* gone */ }
      end(1008, result.stop.code);
      return;
    }
    if (result.forward) {
      try { sarvam.send(result.forward); } catch { end(1011, "sarvam gone"); }
    }
  });
  sarvam.addEventListener("message", (event) => {
    try { app.send(event.data); } catch { end(); }
  });
  app.addEventListener("close", () => end());
  app.addEventListener("error", () => end(1011, "app error"));
  sarvam.addEventListener("close", (event) => end(event?.code === 1000 ? 1000 : 1011, "sarvam closed"));
  sarvam.addEventListener("error", () => end(1011, "sarvam error"));
}
