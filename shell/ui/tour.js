// A walk around Murmur's window with the starling as the guide, as the Mac's (Sources/MurmurApp/Tour.swift). The page
// dims; the bird flies to the part being explained (tapping the page's name in the sidebar on the way when it's on
// another page), the spotlight opens around it, and a card unfolds out of the bird: what it is and how it works. Next
// folds the card back into the bird and it flies on. Three things are done for real (talk into the box on the card,
// rewrite its text by voice, press the search keys), and the card waits until Murmur sees you do it; each can be
// skipped. At the end the bird flies down towards the tray, where Murmur lives.
//
// The bird says each stop aloud as its card opens, in Murmur's own voice, made on this PC (`script`). The speaker on the
// card mutes it, for this tour and the next; the tour goes on all the same.
//
// It never asks for something that can't work yet (the Mac's TourPlan): while the speech model downloads, the tour shows
// what's missing first, with Murmur Cloud (nothing to download) next, and keeps the stops done by voice until Murmur
// can hear.
//
// Starts once, the first time the window is in front after this version is installed (or right after setup), and
// again from About & Help. With reduced motion it doesn't fly: each card simply appears.
(() => {
"use strict";

const tauri = window.__TAURI__;
const invoke = (command, args) => tauri.core.invoke(command, args);
const $ = (id) => document.getElementById(id);
const SEEN = "murmur.tourSeen", MUTED = "murmur.tourMuted";
const still = () => window.matchMedia("(prefers-reduced-motion: reduce)").matches;
const wait = (ms) => new Promise((done) => setTimeout(done, ms));

const BIRD = `<svg viewBox="10 26 82 62" aria-hidden="true">
  <path d="M30 58 L12 47 L16 67 Z" fill="#E2554A"/>
  <ellipse cx="48" cy="60" rx="24" ry="19" fill="#FF6F61"/>
  <circle cx="66" cy="42" r="13" fill="#FF6F61"/>
  <path d="M78 40.5 L89 44 L78 47.5 Z" fill="#FBF7F2"/>
  <circle cx="69" cy="39" r="2.6" fill="#221E1C"/>
  <path class="wave" d="M31 60 q4.5 -8 9 0 t9 0 t9 0" stroke="#FFF6EF" stroke-width="3.6" stroke-linecap="round" fill="none"/>
</svg>`;

// MARK: The stops

/// The stops, with the talk key and the search shortcut as they're set. `page`: the page shown; `via`: the page's
/// name in the sidebar, which the bird taps on its way; `target`: what the spotlight opens around (none: the card in
/// the middle); `open`: what's in the spotlight can be clicked; `wait`: what the stop waits for before Next ("dictate", "command", "search"); `script`: what the bird says.
function stops(key, search) {
  const row = (id) => () => $(id)?.closest(".srow");
  const hold = said(key);
  return [
    { id: "hello", page: "home", title: "Hi, I'm Murmur",
      body: "I live in your system tray and work in every app. Let me show you around. It takes a few minutes.",
      script: "Hi, I'm Murmur. I live in your system tray and work in every app. Let me show you around. It takes a few minutes. "
        + "If you'd rather read, press the speaker on this card and I'll stay quiet.",
      button: "Show me around" },
    needsStop(false),
    { id: "talk", page: "home", target: () => $("live-key")?.closest(".card"),
      title: `Hold ${key} and talk`,
      body: "Let go, and I type it where your cursor is, in any app.",
      script: `Hold ${said(key)} and talk. Let go, and I type it where your cursor is, in any app. Try it now: click the box, `
        + "hold the keys, and say something.",
      wait: "dictate", tryIt: `Click the box, hold ${key} and say something.`,
      done: "That's it. It works the same in Outlook, Slack, anywhere." },
    askStop(key, hold, true),
    { id: "find", page: "home", target: () => document.querySelector('.sidebar [data-page="search"]'),
      title: "Find any file by describing it",
      body: `Press ${search} anywhere: “the rent agreement from last year”. Enter opens it.`,
      script: `Find any file by describing it. Press ${said(search)} in any app, and say what you remember, like, the rent `
        + `agreement from last year. Try it: press ${said(search)}.`,
      wait: "search", tryIt: `Press ${search}.`, done: "That's the search panel. Esc closes it." },
    { id: "offer", page: "meetings", via: "meetings", target: row("meeting-offers"),
      title: "When a call starts, I offer to take notes",
      body: "Once Teams, Zoom, Meet in your browser or another call app turns on your microphone, a small card asks "
        + "whether to take notes. Ignore it and it goes away.",
      script: "When a call starts, I offer to take notes. A small card appears a few seconds after the call turns on your "
        + "microphone. If you ignore it, it goes away." },
    { id: "live", page: "meetings", target: row("meeting-start"),
      title: "Live: what to say, as they ask",
      body: "I hear both sides of the call and keep notes, a transcript and who said what. When they finish a "
        + "question, an answer appears in the panel, ready to read out. Ctrl+Alt+Enter answers at once. Nobody on "
        + "the call sees the panel: it's left out of screen sharing.",
      script: "I hear both sides of the call, and keep notes, a transcript, and who said what. When someone finishes a "
        + "question, an answer appears in the panel, ready for you to read out. Nobody on the call sees it." },
    { id: "ended", page: "meetings", target: () => $("meetings-search"),
      title: "Afterwards, it's all here",
      body: "When the call ends, its notes and transcript are saved on this page and in Documents › Murmur "
        + "Meetings. Search them by a name, a decision or a number.",
      script: "Afterwards, it's all here. When the call ends, its notes and transcript are saved on this page. Search them "
        + "by a name, a decision, or a number." },
    { id: "models", page: "settings", via: "settings", target: row("ai-provider"),
      title: "On your PC, or in the cloud",
      body: "Pick the AI that does commands, tidies dictation and writes meeting notes. On this PC runs Murmur's "
        + "own model (one download, nothing else to install) or one of Ollama's: free and private, a little "
        + "slower. Murmur Cloud is faster, free each month, and needs only your email. Claude, OpenAI and Sarvam use "
        + "your own key.",
      script: "Choose where I think. On this PC is free and private, and a little slower. Murmur Cloud is faster, free each "
        + "month, and needs only your email. Claude, OpenAI and Sarvam use your own key.", open: true },
    cloudStop("signedOut", false),
    { id: "cloud", page: "settings", target: row("ai-provider"),
      title: "What a cloud model sees",
      body: "Only what the task needs: a command's words, the app in front and text you select; a meeting's "
        + "transcript for its notes. With On this PC, nothing leaves. Your keys stay in Windows' Credential Manager.",
      script: "A cloud model sees only what the task needs: your words, the app in front, and text you select. With On this "
        + "PC, nothing leaves. Your keys stay in the Windows Credential Manager." },
    { id: "speech", page: "settings", target: row("speech-model"),
      title: "Your voice, turned to text here",
      body: "Speech to text runs on this PC, offline: English, Hindi with English, or 25 European languages. Sarvam "
        + "adds more Indian languages from the cloud, with your key or Murmur Cloud: then your recordings go to Sarvam.",
      script: "Your voice is turned into text on this PC, offline. Choose English, Hindi with English, or one of twenty five "
        + "European languages. Sarvam adds more Indian languages. For those, your recordings go to Sarvam.", open: true },
    { id: "talksBack", page: "settings", target: row("ai-speaks"),
      title: "And I can talk back",
      body: "Turn this on and I read the answers to your commands out, in this voice. English is "
        + "spoken on this PC; Hindi and Hinglish use Sarvam with your key. Or just tell me: “start speaking”, “don't "
        + "speak from now on”. Esc quiets me.",
      script: "And this is my voice. Turn this on, and I read the answers to your commands out to you. Or just tell me. Say, "
        + "start speaking. Or, don't speak from now on. Press Escape to quiet me.", open: true },
    { id: "yours", page: "settings", target: row("ai-grammar"),
      title: "Make me yours",
      body: "Change the talk key, pick your microphone, and turn on Fix grammar. You can ask, too: “turn on grammar fixing”.",
      script: "Make me yours. Change the talk key, pick your microphone, or turn on Fix grammar. You can ask for that, too. "
        + "Just say, turn on grammar fixing.", open: true },
    byeStop(key, hold, "ready"),
  ];
}

/// Only when something is missing: what it is, how far along, and what to press (`renderNeeds` draws it).
function needsStop(cloudNext) {
  const later = "Carry on with the tour, and we'll come back to try it when it's ready. ";
  const hearing = { ready: "I can hear you already. ", off: "First, dictation is off, so I can't hear you. You can turn it on right here. ",
    failed: "The part of me that hears you didn't load. You can try again right here. " }[now.speech]
    || `I'm still getting ready to hear you. The speech model is on its way. ${later}`;
  const thinking = now.commands === "ready" ? "" : now.commands === "coming" ? "The model for longer commands is on its way too. "
    : "Simple commands, like open Notepad, work without a model. Longer ones, like summarise this, need one. ";
  return { id: "needs", page: "home", title: now.speech === "ready" ? "One thing I could use" : "First, what I need",
    body: "The tour goes on while things download. We'll try them once they're here."
      + (cloudNext ? " Or skip the downloads with Murmur Cloud, next." : ""),
    script: hearing + thinking + (cloudNext ? "Or skip the downloads, with Murmur Cloud. That's next." : ""),
    button: "Carry on" };
}

/// Rewriting needs a model; opening an app doesn't, so without one that's what there is to try.
function askStop(key, hold, model) {
  const step = { id: "ask", page: "home", target: () => $("live-key")?.closest(".card"), title: "Or tell me what to do", wait: "command" };
  if (!model) return { ...step,
    body: "“Open Spotify”, “volume 30”: simple ones work now. “Summarise this” and rewriting your text need a model: "
      + "Murmur Cloud, or one on this PC.",
    script: "Or tell me what to do. Simple things, like opening an app, work right now. Longer ones, like, summarise this, "
      + `need a model. Try a simple one: hold ${hold} and Alt, and say, open Notepad.`,
    tryIt: `Hold ${key} + Alt and say “open Notepad”.`, done: "That's it. Come back to Murmur to go on." };
  return { ...step,
    body: "“Open Spotify”, “summarise this”. Select some text first and I rewrite it right where it is.",
    script: "Or tell me what to do. Say, open Spotify, or, summarise this. If you select some text first, I rewrite it right "
      + `where it is. Try it: select the text in the box, hold ${hold} and Alt, and say, make it polite.`,
    tryIt: `Select the text, hold ${key} + Alt and say “make it polite”.`,
    practice: "hey can u send me the slides from yesterdays meeting when ur free", done: "Rewritten in place." };
}

/// Murmur Cloud, on its own part of Settings: signing in there works while the card is open.
function cloudStop(cloud, fly) {
  const words = {
    signedOut: ["Murmur Cloud: nothing to download",
      "Optional, and free each month. Sign in here with your email, no password or key, and dictation and commands work at "
        + "once. What you say goes to Sarvam in India; your files and memory stay on this PC.",
      "This is Murmur Cloud. It's optional, and free each month. Sign in here with your email, and dictation and commands work "
        + "right away, with nothing to download. What you say goes to Sarvam, in India. Your files and memory stay on this PC. "
        + "If you'd rather keep everything here, just press Next."],
    signedIn: ["You're signed in",
      "Nothing uses Murmur Cloud until you turn it on: for dictation, for commands, or both, in the rows shown here.",
      "You're signed in. Nothing uses Murmur Cloud until you turn it on. Turn on dictation, commands, or both, right here."],
    inUse: ["Murmur Cloud is on",
      "What's left of this month is shown here. When it runs out, I use the models on this PC and tell you, so it's worth "
        + "having them too. Turn it off here any time.",
      "Murmur Cloud is on. You can see what's left of this month here. If it runs out, I use the models on this PC, and tell "
        + "you. You can turn it off here, any time."],
  }[cloud];
  return { id: "murmurCloud", page: "settings", via: fly ? "settings" : undefined, open: true, title: words[0], body: words[1], script: words[2],
    target: () => together("cloud-signed-out", "cloud-other-row", "cloud-signed-in", "cloud-use-dictation-row", "cloud-use-commands-row") };
}

function byeStop(key, hold, speech) {
  const [body, script] = speech === "ready"
    ? [`Hold ${key} in any app to start. I'm down in the system tray if you need me.`,
       `That's everything. Hold ${hold} in any app to start. I'm down in the system tray if you need me.`]
    : speech === "coming"
      ? [`The speech model is still on its way: Home shows how far it is. Once it's here, hold ${key} in any app and talk.`,
         `That's everything. The speech model is still on its way, and Home shows how far it is. Once it's here, hold ${hold} in any app, and talk.`]
      : [`Before you can talk to me, finish setting up speech in Settings, or with Murmur Cloud. Then hold ${key} in any app.`,
         `That's everything. Before you can talk to me, finish setting up speech, in Settings, or with Murmur Cloud. Then hold ${hold} in any app.`];
  return { id: "bye", page: "home", title: "That's everything", body, script, button: "Done" };
}

/// Several rows of the page as one place for the spotlight: those showing now.
function together(...ids) {
  const showing = () => ids.map($).filter((element) => element && element.getClientRects().length);
  return {
    scrollIntoView: (options) => showing()[0]?.scrollIntoView(options),
    getBoundingClientRect() {
      const boxes = showing().map((element) => element.getBoundingClientRect());
      if (!boxes.length) return new DOMRect();
      const left = Math.min(...boxes.map((b) => b.left)), top = Math.min(...boxes.map((b) => b.top));
      return new DOMRect(left, top, Math.max(...boxes.map((b) => b.right)) - left, Math.max(...boxes.map((b) => b.bottom)) - top);
    },
  };
}

// MARK: What's ready

/// What Murmur can do now: speech "ready", "coming" (percent), "failed" or "off"; commands "ready", "coming" or "missing";
/// cloud "signedOut", "signedIn" or "inUse". Looked at every second while the tour is on.
let now = { speech: "ready", percent: null, commands: "ready", commandPercent: null, ownModel: false, size: "2.8 GB", cloud: "signedOut" };
let keyTitle = "", keySaid = "", looker = null;
const SPOKEN = ["talk", "ask"];

let heardFrom = null;      // dictation's state, as the app last sent it (it says so whenever it changes)
let ollama = null, askedOllama = 0;

/// Whether the model chosen for commands is in Ollama (asked every few seconds; true until it answers).
function inOllama(model) {
  if (Date.now() - askedOllama > 4000) {
    askedOllama = Date.now();
    invoke("ollama_models").then((models) => { ollama = models || []; }, () => { ollama = []; });
  }
  return ollama === null || ollama.some((name) => name === model || name === `${model}:latest`);
}

const share = (part) => (part && part.total > 0 ? Math.min(100, Math.floor((100 * (part.bytes || 0)) / part.total)) : null);

async function look() {
  const info = await invoke("assistant_info").catch(() => null);
  const dictation = heardFrom;
  const next = { ...now };
  if (dictation) {
    const model = dictation.modelState || {};
    next.speech = dictation.enabled === false ? "off" : { ready: "ready", failed: "failed", missing: "failed" }[model.state]
      || (model.state ? "coming" : "ready");
    next.percent = model.state === "downloading" ? share(model) : null;
  }
  if (info) {
    const cloud = info.cloud || {}, own = info.builtIn || {}, keys = info.keys || {};
    next.cloud = !cloud.signedIn ? "signedOut" : cloud.dictation || info.provider === "cloud" ? "inUse" : "signedIn";
    next.ownModel = info.provider === "local" && !info.usingBuiltIn;
    next.size = own.size || next.size;
    const coming = ["downloading", "copying", "checking", "waiting"].includes(own.state);
    next.commandPercent = own.state === "downloading" ? share(own) : null;
    next.commands = info.provider === "cloud" ? (cloud.signedIn ? "ready" : "missing")
      : info.provider !== "local" ? (keys[info.provider] ? "ready" : "missing")
      : info.usingBuiltIn ? "ready" : coming ? "coming"
      : info.ollamaInstalled && inOllama(info.localModel || info.defaults?.local || "") ? "ready" : "missing";
  }
  const before = now;
  now = next;
  return before;
}

/// The stop that's open follows what has changed.
async function lookAgain() {
  const before = await look();
  if (!on || card.classList.contains("folding") || root.classList.contains("leaving")) return;
  const step = steps[index], open = card.classList.contains("open");
  if (step.id === "needs" || (SPOKEN.includes(step.id) && !didStep)) renderNeeds(step);
  if (SPOKEN.includes(step.id) && !didStep && now.speech === "ready" && before.speech !== "ready") {
    refresh();
    if (open) say(steps[index].script);
  } else if (step.id === "murmurCloud" && now.cloud !== before.cloud) {
    refresh();
    if (open) say(steps[index].script);
  } else if (step.id === "bye" && now.speech !== before.speech) {
    refresh();
  }
  // The page may have changed under the spotlight (signed in: other rows).
  if (open && step.open) settle();
}

/// The stops still ahead, in the order that works with what's ready (the Mac's TourPlan).
function plan() {
  const last = steps.length - 1;
  if (index === 0) {
    if (now.speech === "ready" && now.commands === "ready") steps = steps.filter((step) => step.id !== "needs");
    else if (now.cloud !== "inUse") {
      const cloud = steps.find((step) => step.id === "murmurCloud");
      steps = steps.filter((step) => step !== cloud);
      steps.splice(steps.findIndex((step) => step.id === "needs") + 1, 0, cloud);
    }
  }
  if (now.speech !== "ready" && index + 1 < last && SPOKEN.includes(steps[index + 1]?.id)) {
    const ahead = steps.slice(index + 1, -1), moving = ahead.filter((step) => SPOKEN.includes(step.id));
    steps = [...steps.slice(0, index + 1), ...ahead.filter((step) => !moving.includes(step)), ...moving, steps.at(-1)];
  }
}

/// The stop that's open, in the words that are true now.
function adapt() {
  const id = steps[index].id;
  if (id === "needs") steps[index] = needsStop(steps[index + 1]?.id === "murmurCloud");
  if (id === "murmurCloud") steps[index] = cloudStop(now.cloud, steps[index - 1]?.page !== "settings");
  if (id === "ask") steps[index] = askStop(keyTitle, keySaid, now.commands === "ready");
  if (id === "bye") steps[index] = byeStop(keyTitle, keySaid, now.speech);
}

/// Its card again, where it is.
function refresh() {
  adapt();
  fill(steps[index]);
  settle();
}

/// The spotlight and the card around what's there now, without flying.
function settle() {
  const box = steps[index].target?.()?.getBoundingClientRect();
  const shape = JSON.stringify([box && [box.left, box.top, box.width, box.height].map(Math.round), card.offsetHeight]);
  if (shape === settled) return;
  settled = shape;
  const spot = cardSpot(spotlight(steps[index].target?.()));
  card.style.left = spot.x + "px";
  card.style.top = spot.y + "px";
  place(bird, spot.x + 34, spot.y + 2);
}
let settled = "";

/// What's missing, on the card: a tick for what's here, else how far it is or what to press.
function renderNeeds(step) {
  const list = card.querySelector(".tour-needs");
  const blocked = SPOKEN.includes(step.id) && now.speech !== "ready" && !didStep;
  list.hidden = step.id !== "needs" && !blocked;
  card.querySelector(".tour-try").hidden = !step.wait || blocked;
  if (list.hidden) return;
  const rows = [{
    ready: { done: true, title: "I can hear you" },
    coming: { title: now.percent != null ? "Downloading the speech model" : "Getting ready to hear you…", percent: now.percent,
      detail: now.percent != null ? `${now.percent}% · ${blocked ? "you can try this the moment it's here" : "it goes on while we look around"}` : "" },
    failed: { title: "The speech model isn't here", button: "Try Again", press: () => invoke("download_speech_model") },
    off: { title: "Dictation is off", button: "Turn It On", press: () => invoke("set_dictation", { choice: "enabled", value: true }) },
  }[now.speech]];
  if (step.id === "needs") rows.push({
    ready: { done: true, title: "I can do longer commands" },
    coming: { title: "Downloading the command model", percent: now.commandPercent, detail: now.commandPercent != null ? `${now.commandPercent}%` : "" },
    missing: { title: "For longer commands", detail: "“Open Notepad” works without a model. “Summarise this” needs one.",
      button: now.ownModel ? `Download Mine · ${now.size}` : "", press: async () => {
        await invoke("set_assistant", { choice: "localModel", value: "murmur-agent" });
        await invoke("download_agent_model");
      } },
  }[now.commands]);
  // Drawn again only when something changed: a button being pressed isn't replaced under the pointer.
  const key = JSON.stringify([step.id, rows.map(({ press, ...rest }) => rest)]);
  if (list.dataset.key === key) return;
  list.dataset.key = key;
  list.replaceChildren(...rows.map((row) => {
    const make = (tag, name, text) => Object.assign(document.createElement(tag), { className: name, textContent: text || "" });
    const item = make("div", `tour-need${row.done ? " done" : ""}`);
    item.append(make("b", "", row.title));
    if (row.percent != null) {
      const bar = make("div", "tour-need-bar"), fillBar = make("i", "");
      fillBar.style.width = `${row.percent}%`;
      bar.append(fillBar);
      item.append(bar);
    }
    if (row.detail) item.append(make("span", "", row.detail));
    if (row.button) {
      const button = make("button", "", row.button);
      button.onclick = async () => { button.disabled = true; await Promise.resolve(row.press()).catch(() => {}); lookAgain(); };
      item.append(button);
    }
    return item;
  }));
  settle();
}

/// Keys as they're said: "Ctrl + Windows" → "Control and Windows".
function said(keys) {
  const names = { ctrl: "Control", win: "Windows", esc: "Escape", "⊞": "Windows" };
  const each = keys.split("+").map((key) => names[key.trim().toLowerCase()] || key.trim()).filter(Boolean);
  return each.length > 1 ? `${each.slice(0, -1).join(", ")} and ${each.at(-1)}` : each.join("");
}

// MARK: The voice

let muted = false;
try { muted = localStorage.getItem(MUTED) === "1"; } catch { /* it speaks */ }

/// Says a stop's words (Murmur's voice, in the shell: voice.rs). Whatever it says now ends.
function say(words) {
  if (on && !muted && words) invoke("tour_say", { words }).catch(() => {});
}
/// The words for a stop: what's still missing while it can't be tried.
function words(step) {
  if (didStep && step.done) return step.done;
  if (!SPOKEN.includes(step.id) || now.speech === "ready") return step.script;
  return { off: "To try this, dictation needs to be on. You can turn it on here.",
    failed: "The part of me that hears you didn't load. You can try again here." }[now.speech]
    || "I'm still getting ready to hear you. Wait here a moment, or skip this one.";
}
function hush() { invoke("tour_say", { words: "" }).catch(() => {}); }

function toggleMute() {
  muted = !muted;
  try { localStorage.setItem(MUTED, muted ? "1" : "0"); } catch { /* for this tour, then */ }
  showMuted();
  const step = steps[index];
  if (muted) hush(); else say(words(step));
}
function showMuted() {
  const button = card.querySelector(".tour-mute");
  button.classList.toggle("muted", muted);
  button.title = muted ? "Hear the tour" : "Mute the tour's voice; the tour goes on";
  button.setAttribute("aria-label", muted ? "Unmute the tour" : "Mute the tour");
}

// MARK: The overlay

let root = null, hole, bird, card;
let steps = [], index = 0, generation = 0, on = false, didStep = false;
let at = { x: 0, y: 0 };          // where the bird is
let unlisten = [];

function build() {
  root = document.createElement("div");
  root.className = "tour";
  root.innerHTML = `<div class="tour-shade"></div><div class="tour-hole none"></div>
    <div class="tour-card" role="dialog" aria-live="polite">
      <div class="tour-count"></div><h2></h2><p class="tour-body"></p>
      <div class="tour-needs" hidden></div>
      <div class="tour-try" hidden><b></b><textarea spellcheck="false"></textarea><div class="tour-done"></div></div>
      <div class="tour-buttons"><button class="tour-end">Skip tour</button>
        <button class="tour-mute"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 9.5 H8 L13 5 V19 L8 14.5 H4 Z"/>
          <path class="on" d="M16.5 9 a4.5 4.5 0 0 1 0 6 M19 6.5 a8 8 0 0 1 0 11"/><path class="off" d="M17 9.5 L22 14.5 M22 9.5 L17 14.5"/></svg></button>
        <span class="spacer"></span>
        <button class="tour-skip-step" hidden>Skip</button><button class="tour-next">Next</button></div>
    </div>
    <div class="tour-bird">${BIRD}</div>`;
  document.body.appendChild(root);
  hole = root.querySelector(".tour-hole");
  bird = root.querySelector(".tour-bird");
  card = root.querySelector(".tour-card");
  card.querySelector(".tour-next").addEventListener("click", next);
  card.querySelector(".tour-skip-step").addEventListener("click", next);
  card.querySelector(".tour-end").addEventListener("click", finish);
  card.querySelector(".tour-mute").addEventListener("click", toggleMute);
  showMuted();
  card.querySelector("textarea").addEventListener("input", check);
  // Clicks on the dimmed page do nothing while the tour is on.
  root.addEventListener("mousedown", (event) => { if (!event.target.closest(".tour-card")) event.preventDefault(); });
}

function place(element, x, y) {
  at = { x, y };
  element.style.transform = `translate(${Math.round(x)}px, ${Math.round(y)}px)`;
}

/// The bird flies to (x, y) along a shallow arc, slow, quick, slow.
async function fly(x, y, seconds) {
  const from = { ...at };
  if (still() || (Math.abs(x - from.x) < 2 && Math.abs(y - from.y) < 2)) return place(bird, x, y);
  bird.classList.toggle("left", x < from.x - 4);
  bird.classList.add("flying");
  const lift = Math.min(90, 30 + Math.hypot(x - from.x, y - from.y) * 0.18);
  const middle = { x: (from.x + x) / 2, y: Math.min(from.y, y) - lift };
  const ease = (t) => (t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2);
  const frames = [];
  for (let i = 0; i <= 24; i++) {
    const t = ease(i / 24), u = 1 - t;
    const px = u * u * from.x + 2 * u * t * middle.x + t * t * x;
    const py = u * u * from.y + 2 * u * t * middle.y + t * t * y;
    frames.push({ transform: `translate(${px.toFixed(1)}px, ${py.toFixed(1)}px)`, offset: i / 24 });
  }
  const flight = bird.animate(frames, { duration: seconds * 1000, easing: "linear" });
  place(bird, x, y);
  await flight.finished.catch(() => {});
  bird.classList.remove("flying", "left");
}

/// The spotlight around `element` (none: the whole window dimmed).
function spotlight(element) {
  const box = element?.getBoundingClientRect();
  if (!box || !box.width) {
    hole.classList.add("none");
    Object.assign(hole.style, { left: innerWidth / 2 + "px", top: innerHeight / 2 + "px", width: "0px", height: "0px" });
    shade(null);
    return null;
  }
  hole.classList.remove("none");
  const frame = { left: box.left - 8, top: box.top - 8, width: box.width + 16, height: box.height + 16 };
  Object.assign(hole.style, { left: frame.left + "px", top: frame.top + "px", width: frame.width + "px", height: frame.height + "px" });
  shade(steps[index]?.open ? box : null);
  return { ...frame, right: frame.left + frame.width, bottom: frame.top + frame.height };
}

/// What stops clicks on the dimmed page: everywhere but `box`, the spotlight of a stop that can be used while its card
/// is open (signing in, a switch).
function shade(box) {
  root.querySelector(".tour-shade").style.clipPath = !box ? "" : "path(evenodd, \"M0 0H" + innerWidth + "V" + innerHeight + "H0Z "
    + `M${box.left} ${box.top}H${box.right}V${box.bottom}H${box.left}Z\")`;
}

/// Where the card goes: beside the spotlight where there's room (right, left, below, above), else the middle.
function cardSpot(frame) {
  const width = card.offsetWidth, height = card.offsetHeight, gap = 20, edge = 14;
  const clampX = (x) => Math.max(edge, Math.min(x, innerWidth - width - edge));
  const clampY = (y) => Math.max(edge + 30, Math.min(y, innerHeight - height - edge));
  if (!frame) return { x: clampX((innerWidth - width) / 2), y: clampY((innerHeight - height) / 2) };
  if (frame.right + gap + width <= innerWidth - edge) return { x: frame.right + gap, y: clampY(frame.top) };
  if (frame.left - gap - width >= edge) return { x: frame.left - gap - width, y: clampY(frame.top) };
  if (frame.bottom + gap + 30 + height <= innerHeight - edge) return { x: clampX(frame.left), y: frame.bottom + gap + 30 };
  if (frame.top - gap - height >= edge + 30) return { x: clampX(frame.left), y: frame.top - gap - height };
  return { x: clampX((innerWidth - width) / 2), y: clampY(innerHeight - height - edge) };
}

function fill(step) {
  const middle = steps.length - 2;
  card.querySelector(".tour-count").textContent = index > 0 && index <= middle ? `${index} of ${middle}` : "";
  card.querySelector("h2").textContent = step.title;
  card.querySelector(".tour-body").textContent = step.body;
  const tryIt = card.querySelector(".tour-try"), box = card.querySelector("textarea");
  tryIt.querySelector("b").textContent = step.tryIt || "";
  box.hidden = step.wait === "search" || (step.wait === "command" && !step.practice);
  box.value = step.practice || "";
  box.placeholder = step.wait === "dictate" ? "Click here, then talk" : "";
  card.querySelector(".tour-done").textContent = step.done || "";
  card.classList.remove("did");
  const nextButton = card.querySelector(".tour-next");
  nextButton.textContent = step.button || "Next";
  nextButton.disabled = !!step.wait;
  card.querySelector(".tour-skip-step").hidden = !step.wait;
  card.querySelector(".tour-end").textContent = index === 0 ? "Later" : "Skip tour";
  card.querySelector(".tour-end").hidden = index === steps.length - 1;
  renderNeeds(step);
}

async function go(to) {
  const run = ++generation;
  index = to;
  didStep = false;
  settled = "";
  commandsBefore = null;
  adapt();
  const step = steps[index];
  card.classList.remove("open", "folding");
  // Another page: the bird taps its name in the sidebar on the way, and the page changes.
  if (step.via && !still()) {
    const item = document.querySelector(`.sidebar [data-page="${step.via}"]`);
    const box = item?.getBoundingClientRect();
    if (box) {
      await fly(box.left + box.width - 18, box.top + box.height / 2 + 8, 0.75);
      if (run !== generation) return;
      bird.classList.add("tapping");
      item.classList.add("tour-tapped");
      await wait(160);
      window.murmurPage(step.page);
      await wait(180);
      bird.classList.remove("tapping");
      item.classList.remove("tour-tapped");
    }
  }
  if (run !== generation) return;
  window.murmurPage(step.page);
  const target = step.target?.();
  target?.scrollIntoView({ block: "center" });
  fill(step);
  const frame = spotlight(target);
  const spot = cardSpot(frame);
  card.style.left = spot.x + "px";
  card.style.top = spot.y + "px";
  await fly(spot.x + 34, spot.y + 2, index === 0 ? 1.1 : step.via ? 0.8 : 0.95);
  if (run !== generation) return;
  card.classList.add("open");
  say(words(steps[index]));
  if (step.wait === "dictate" || step.wait === "command") {
    const box = card.querySelector("textarea");
    box.focus();
    if (step.wait === "command") box.select();
  } else {
    card.querySelector(".tour-next").focus({ preventScroll: true });
  }
}

/// A command with no text to change (without a model): done once one has been carried out.
async function heardCommand() {
  const step = steps[index], run = generation;
  if (step?.wait !== "command" || step.practice || didStep || now.speech !== "ready") return;
  const count = (await invoke("assistant_info").catch(() => null))?.commands;
  if (run !== generation || count == null) return;
  if (commandsBefore != null && count > commandsBefore) markDone(); else commandsBefore ??= count;
}
let commandsBefore = null;

/// The stop's try-it is done: the dictation landed in the box, the box's text was rewritten, or the search panel opened.
function check() {
  const step = steps[index];
  if (!on || didStep || !step?.wait || step.wait === "search") return;
  const text = card.querySelector("textarea").value.trim();
  if (step.wait === "dictate" ? text !== "" : text !== "" && text !== step.practice) markDone();
}

function markDone() {
  if (didStep) return;
  didStep = true;
  card.classList.add("did");
  card.querySelector(".tour-next").disabled = false;
  card.querySelector(".tour-skip-step").hidden = true;
  say(steps[index].done);
}

async function next() {
  if (!on || card.classList.contains("folding")) return;
  hush();
  const run = generation;
  if (!still()) {
    card.classList.add("folding");
    card.classList.remove("open");
    await wait(300);
    if (run !== generation) return;
  }
  await look();
  if (run !== generation || !on) return;
  plan();
  if (index + 1 < steps.length) return go(index + 1);
  // The end: down towards the tray, then gone.
  root.classList.add("leaving");
  await fly(innerWidth - 40, innerHeight + 60, 0.9);
  finish();
}

/// Ends it now (Skip tour, Later, Esc, the last stop).
function finish() {
  if (!on) return;
  on = false;
  hush();
  generation++;
  clearInterval(looker);
  for (const stop of unlisten) stop();
  unlisten = [];
  root.remove();
  root = null;
  window.murmurPage("home");
}

async function start() {
  if (on) return;
  on = true;
  // Seen from the moment it starts: it never starts by itself again, even if Murmur quits halfway.
  try { localStorage.setItem(SEEN, "1"); } catch { /* it may start once more */ }
  const [dictation, settings] = await Promise.all([invoke("dictation_info").catch(() => null), invoke("settings_info").catch(() => ({}))]);
  const key = (dictation && (dictation.keys.find((k) => k.id === dictation.key) || {}).title) || "Ctrl + Windows";
  const search = (settings.hotkey || "Ctrl+Space").split("+").filter(Boolean).join(" + ");
  heardFrom = dictation;
  ollama = null;
  askedOllama = 0;
  keyTitle = key;
  keySaid = said(key);
  await look();
  if (!on) return;
  steps = stops(key, search);
  build();
  root.classList.remove("leaving");
  place(bird, innerWidth / 2, -50);
  // The search panel opened (the search stop), and a dictation or command finished (the box may not have changed yet).
  const heard = (name, handler) => tauri.event.listen(name, handler).then((stop) => (on ? unlisten.push(stop) : stop()));
  heard("panel-shown", () => { if (on && steps[index]?.wait === "search") markDone(); });
  heard("dictation", (event) => { if (event.payload) heardFrom = event.payload; setTimeout(check, 150); });
  const onKey = (event) => { if (event.key === "Escape" && !event.target.closest?.("textarea, input")) finish(); };
  const onResize = () => { if (on) { settled = ""; settle(); } };
  document.addEventListener("keydown", onKey);
  window.addEventListener("resize", onResize);
  unlisten.push(() => document.removeEventListener("keydown", onKey), () => window.removeEventListener("resize", onResize));
  clearInterval(looker);
  looker = setInterval(() => { lookAgain(); heardCommand(); }, 1500);
  go(0);
}

window.murmurTour = { start };
$("tour-start")?.addEventListener("click", start);

// Once, the first time the window is in front.
function firstTime() {
  let seen = true;
  try { seen = !!localStorage.getItem(SEEN); } catch { /* no storage: it's only started from About & Help */ }
  if (seen || on || document.visibilityState !== "visible" || !document.hasFocus()) return;
  setTimeout(() => { if (document.hasFocus()) start(); }, 700);
}
window.addEventListener("focus", firstTime);
window.addEventListener("load", firstTime);
})();
