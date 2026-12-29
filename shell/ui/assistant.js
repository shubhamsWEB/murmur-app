// Settings → Commands & AI (window.html; src-tauri/src/commands): telling commands from dictation, AI clean-up and
// its style for each kind of app, the model (Murmur's own or Ollama's on this PC, or Claude, OpenAI or Sarvam with a key kept in
// Windows' Credential Manager), and what Murmur remembers. In a scope of its own, beside settings.js.
(() => {
"use strict";

const tauri = window.__TAURI__;
const invoke = (command, args) => tauri.core.invoke(command, args);
const $ = (id) => document.getElementById(id);

let info = null;          // assistant_info
let live = null;          // dictation_info's Live mode part: liveMode, liveModel, liveSpeaks, liveRunning, liveModels
let models = undefined;   // Ollama's models (null: it isn't running; undefined: not asked yet)

function element(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

function fail(error) {
  $("problem").textContent = String(error);
  $("problem").hidden = false;
}

async function set(choice, value) {
  $("problem").hidden = true;
  try {
    await invoke("set_assistant", { choice, value });
  } catch (error) {
    fail(error);
  }
  await load();
}

const company = { anthropic: "Anthropic", openai: "OpenAI", sarvam: "Sarvam", cloud: "Murmur Cloud" };
const modelKey = { anthropic: "anthropicModel", openai: "openaiModel", sarvam: "sarvamModel" };
const keyPage = {
  anthropic: "console.anthropic.com → API Keys",
  openai: "platform.openai.com → API keys",
  sarvam: "dashboard.sarvam.ai → API Keys (the same key also does Sarvam's speech-to-text)",
};
const keyShape = { anthropic: "sk-ant-…", openai: "sk-…", sarvam: "Sarvam API key" };

function render() {
  if (!info) return;
  $("ai-detect").checked = info.detect;
  $("ai-speaks").checked = info.speaks === true;
  $("ai-cleanup").checked = info.cleanup;
  $("ai-grammar").checked = info.grammar;

  // Clean-up's model: Murmur Cleanup (downloaded through Ollama), or the commands' model.
  renderCleanupModel();

  // A style for each kind of app, while clean-up is on.
  const styles = $("ai-styles");
  styles.replaceChildren(...(info.cleanup ? info.categories : []).map((category) => {
    const row = element("div", "srow sub");
    const text = element("div", "stext");
    text.append(element("b", null, category.title), element("span", null, category.examples));
    const select = element("select", "field");
    for (const style of category.styles) {
      const option = element("option", null, style.title);
      option.value = style.id;
      select.append(option);
    }
    select.value = category.style;
    select.onchange = () => set("style", { category: category.id, style: select.value });
    row.append(text, select);
    return row;
  }));

  const provider = info.provider;
  $("ai-provider").value = provider;
  const signedIn = info.cloud && info.cloud.signedIn;
  $("ai-model-about").textContent = provider === "local"
    ? "The model runs on this PC: nothing you say leaves it. Commands and clean-up are quicker with a cloud model."
    : provider === "cloud"
      ? (signedIn
        ? "Commands, and dictation to tidy, go through Murmur Cloud to Sarvam 105B, free each month. What Murmur "
          + "remembers, your files and meetings are never sent to it."
        : "Sign in under Murmur Cloud below to use it. Until then, the model on this PC is used.")
      : `What you say as a command, and dictation to tidy, go to ${company[provider]} with your key. ` +
        "Without a working key, the model on this PC is used.";
  const problem = info.lastError && provider !== "local" ? info.lastError : "";
  $("ai-last-error").textContent = problem;
  $("ai-last-error").hidden = !problem;

  // The local model: Murmur's own (run by Murmur, one download), then Ollama's list once it's been asked.
  $("ai-local-row").hidden = provider !== "local";
  renderLocalModel();

  // A cloud model: its key (masked once saved), the workspace (Anthropic), and the model's name. Murmur Cloud has
  // neither: it's signed in to below.
  const cloud = provider !== "local" && provider !== "cloud";
  $("ai-key-row").hidden = !cloud;
  $("ai-cloud-model-row").hidden = !cloud;
  $("ai-workspace-row").hidden = provider !== "anthropic";
  if (cloud) {
    const saved = info.keys[provider];
    $("ai-key-title").textContent = `${company[provider]} API key`;
    $("ai-key-about").textContent = saved
      ? `Saved in Windows' Credential Manager: ${saved}. Paste a new one to replace it, or save it empty to remove it.`
      : `From ${keyPage[provider]}. Kept in Windows' Credential Manager.`;
    $("ai-key").placeholder = saved ? saved : keyShape[provider];
    $("ai-key-check").hidden = !saved;
    if (document.activeElement !== $("ai-workspace")) $("ai-workspace").value = info.workspace || "";
    const field = $("ai-cloud-model");
    field.placeholder = info.defaults[provider];
    if (document.activeElement !== field) field.value = info[modelKey[provider]] || "";
    $("ai-cloud-model-about").textContent = `Empty for ${info.defaults[provider]}.`;
  }

  // Memory: what you told Murmur, each removable, and how many commands it keeps.
  const facts = info.facts || [];
  $("ai-memory-about").textContent = (facts.length
    ? `${facts.length} thing${facts.length === 1 ? "" : "s"} you told it`
    : "Nothing you told it yet (“remember that Mom is Roma”, “from now on open links in Chrome”)")
    + `, and ${info.commands} recent command${info.commands === 1 ? "" : "s"}, for follow-ups. Kept on this PC.`;
  $("ai-facts").replaceChildren(...facts.map((fact) => {
    const row = element("div", "row");
    const text = element("div", "text");
    text.append(element("span", "name", fact.text));
    const remove = element("button", "secondary", "Forget");
    remove.onclick = async () => {
      await invoke("forget_memory", { id: fact.id }).catch(fail);
      await load();
    };
    row.append(text, remove);
    return row;
  }));
  $("ai-facts").hidden = facts.length === 0;

  // What commands learned from their mistakes: the rule in use, why, and how it's done; forget any.
  $("ai-learn").checked = info.learn !== false;
  renderEngine();
  const learned = info.learned || [];
  $("ai-learned").replaceChildren(...learned.map((problem) => {
    const row = element("div", "row");
    const text = element("div", "text");
    const current = problem.attempts.find((a) => !a.retired);
    text.append(element("span", "name", problem.current || problem.rootCause));
    const tally = current && current.of ? `worked ${current.worked} of ${current.of} times` : "not needed yet";
    const earlier = problem.attempts.length - (current ? 1 : 0);
    text.append(element("span", "path", `${problem.rootCause} · ${current ? tally : "no rule in use"}`
      + (earlier ? ` · ${earlier} earlier rule${earlier === 1 ? "" : "s"}` : "")));
    if (current && current.rationale) text.title = `Why: ${current.rationale}\nExpected: ${current.prediction}`;
    const remove = element("button", "secondary", "Forget");
    remove.onclick = async () => {
      await invoke("forget_memory", { id: `learned:${problem.id}` }).catch(fail);
      await load();
    };
    row.append(text, remove);
    return row;
  }));
  $("ai-learned").hidden = learned.length === 0;
}

let following = null;     // a timer while Murmur Cleanup downloads
let followingOwn = null;  // a timer while Murmur's own command model downloads

const gigabytes = (bytes) => (bytes / 1e9).toFixed(1);

// Murmur's own model is the one chosen when it's picked, when it's downloaded and nothing else was picked, or when
// Ollama isn't there to run anything else.
function renderLocalModel() {
  const own = info.builtIn || { state: "missing" };
  const murmur = info.builtInModel || "murmur-agent";
  const saved = info.localModel || "";
  const isOwn = (name) => /^(.*\/)?murmur-agent(:(v1|latest))?$/i.test(name);
  const chosen = isOwn(saved) ? murmur
    : saved ? saved
    : (!info.ollamaInstalled || own.state === "ready" || info.usingBuiltIn) ? murmur
    : info.defaults.local;
  const names = (Array.isArray(models) ? models : []).filter((name) => !isOwn(name));
  if (chosen !== murmur && !names.includes(chosen)) names.unshift(chosen);
  const select = $("ai-local-model");
  const first = element("option", null, "Murmur Agent (built in)");
  first.value = murmur;
  select.replaceChildren(first, ...names.map((name) => {
    const option = element("option", null, `${name} (Ollama)`);
    option.value = name;
    return option;
  }));
  select.value = chosen;

  const ownChosen = chosen === murmur;
  const download = $("ai-local-download");
  download.hidden = !ownChosen || !["missing", "failed"].includes(own.state);
  download.disabled = false;
  download.textContent = `Download ${own.size || "2.8 GB"}`;
  $("ai-local-check").hidden = ownChosen && own.state !== "ready";
  const problem = $("ai-local-problem");
  problem.hidden = !(ownChosen && own.state === "failed");
  problem.textContent = ownChosen && own.state === "failed" ? own.message || "The download failed. Try again." : "";
  const about = "Murmur's own model, run by Murmur on this PC: nothing else to install.";
  const progress = own.total ? `${Math.round(100 * (own.bytes || 0) / own.total)}% (${gigabytes(own.bytes || 0)} of ${gigabytes(own.total)} GB)` : "";
  $("ai-local-about").textContent = ownChosen
    ? (own.state === "ready" ? `${about} The first command after Murmur opens takes a little longer while it loads.`
      : own.state === "downloading" ? `Downloading… ${progress}` + (own.problem ? ` · ${own.problem}, trying again` : "")
      : own.state === "copying" ? "Ollama already has it: copying it from there…"
      : own.state === "checking" ? "Checking the download…"
      : own.state === "waiting" ? "Waiting for the internet connection…"
      : `${about} Download it once (${own.size || "2.8 GB"}).`)
    : !info.ollamaInstalled
      ? (info.usingBuiltIn ? "Ollama isn't installed, so Murmur Agent answers instead."
        : "Ollama isn't installed. Choose Murmur Agent to run commands with nothing else to install.")
    : models === null ? "Ollama isn't running: open the Ollama app."
    : Array.isArray(models) && !models.includes(chosen) ? `Not downloaded yet: run “ollama pull ${chosen}”.`
    : "A small model (about 4B) answers in a second or two on most PCs.";
  // While it downloads, the page follows it.
  const busy = ["downloading", "copying", "checking", "waiting"].includes(own.state);
  if (busy && !followingOwn) {
    followingOwn = setInterval(async () => {
      info = await invoke("assistant_info").catch(() => info);
      const state = info && info.builtIn ? info.builtIn.state : "";
      if (!["downloading", "copying", "checking", "waiting"].includes(state)) {
        clearInterval(followingOwn);
        followingOwn = null;
      }
      render();
    }, 1000);
  }
}

function renderCleanupModel() {
  const row = $("ai-cleanup-model-row");
  // Grammar fixing uses clean-up's model too.
  row.hidden = !info.cleanup && !info.grammar;
  if (row.hidden) return;
  const own = info.ownCleanup || { state: "missing" };
  const murmur = info.cleanupModel !== "commands";
  $("ai-cleanup-model").value = murmur ? "murmur" : "commands";
  const fallback = info.using === "Local model" ? "the local model" : info.using;
  const download = $("ai-cleanup-download");
  download.hidden = !murmur || !["missing", "failed"].includes(own.state);
  download.disabled = false;
  download.textContent = `Download ${info.ownCleanupSize}`;
  const problem = $("ai-cleanup-model-problem");
  problem.hidden = own.state !== "failed";
  problem.textContent = own.state === "failed" ? own.message : "";
  const about = "Murmur's own small model, trained only to tidy dictation. It answers in a fraction of a second, " +
    "keeps your words and runs on this PC.";
  $("ai-cleanup-model-about").textContent = !murmur
    ? `Clean-up uses ${fallback}, as commands do.`
    : own.state === "ready" ? about
    : own.state === "downloading" ? `Downloading… ${Math.round((own.progress || 0) * 100)}%`
    : own.state === "noOllama" ? `${about} It needs Ollama (ollama.com). Until then, clean-up uses ${fallback}.`
    : `${about} Download it (${info.ownCleanupSize}); until then, clean-up uses ${fallback}.`;
  // While it downloads, the page follows it.
  if (own.state === "downloading" && !following) {
    following = setInterval(async () => {
      info = await invoke("assistant_info").catch(() => info);
      if (!info || !info.ownCleanup || info.ownCleanup.state !== "downloading") {
        clearInterval(following);
        following = null;
      }
      render();
    }, 1000);
  }
}

function showResult(problem, saved) {
  const result = $("ai-key-result");
  result.hidden = false;
  result.classList.toggle("problem", Boolean(problem));
  result.textContent = problem || (saved ? "Saved. The key works." : "The key works.");
}

async function load() {
  [info, live] = await Promise.all([invoke("assistant_info").catch(() => null), invoke("dictation_info").catch(() => null)]);
  render();
  renderCloud();
}

// MARK: Who carries out commands: Murmur's agent, the new agent brain, or Live mode (one at a time).

const engineAbout = {
  off: "Murmur's own agent carries out commands, as always.",
  brain: "Every command goes to the new agent, which looks at your screen and works it step by step with the AI above "
    + "(not Murmur Cloud, which never gets screen pictures). Dictation doesn't change. Press Esc twice to stop it.",
  live: "Hold Alt with the dictation key to talk with the model while it works on your screen; press the key again or "
    + "Esc twice to end it. Only with your own key, never Murmur Cloud. Dictation doesn't change.",
};
const liveKeyPage = {
  openai: "platform.openai.com → API keys (the same key as OpenAI for commands)",
  gemini: "aistudio.google.com → Get API key",
  qwen: "DashScope (Alibaba Cloud Model Studio) → API keys",
};

function engine() {
  if (live && live.liveMode) return "live";
  return info && info.newBrain ? "brain" : "off";
}

function renderEngine() {
  const chosen = engine();
  $("ai-engine").value = chosen;
  $("ai-engine-about").textContent = engineAbout[chosen];
  const on = chosen === "live" && live;
  $("ai-live-model-row").hidden = !on;
  $("ai-live-speaks-row").hidden = !on;
  if (!on) return;
  const models = live.liveModels || [];
  $("ai-live-model").replaceChildren(...models.map((m) => {
    const option = element("option", null, m.title);
    option.value = m.id;
    return option;
  }));
  $("ai-live-model").value = live.liveModel;
  const current = models.find((m) => m.id === live.liveModel);
  // The key is never shown back: only whether one is saved, and where to get one.
  $("ai-live-key").placeholder = current && current.hasKey ? "Key saved · paste a new one to replace it" : "Paste the key";
  $("ai-live-key-about").textContent = (current && current.hasKey ? "Key saved in Windows' Credential Manager. " : "No key yet. ")
    + `Get one at ${liveKeyPage[live.liveModel] || "the provider's site"}.`;
  $("ai-live-speaks").checked = live.liveSpeaks === true;
}

async function setDictation(choice, value) {
  $("problem").hidden = true;
  try {
    await invoke("set_dictation", { choice, value });
  } catch (error) {
    fail(error);
  }
}

// MARK: Murmur Cloud: an option, signed in to with an emailed code. Nothing in Murmur needs it, and signing in
// chooses nothing: dictation and commands use it only where it's turned on below.

let cloud = null;          // cloud_status: signedIn, email, allowance (or allowanceProblem), uses, and the words
let codeSent = false;
let cloudBusy = false;     // a request is out (sending, signing in, refreshing, deleting)
let cloudRequest = 0;      // which request is current: a cancelled one's answer is ignored
let resendAt = 0;          // when Resend may be pressed again (ms)
let resendTimer = null;
let lastTried = "";        // the code last sent to be checked, so a pasted one isn't sent twice
let confirmingDelete = false;
const RESEND_WAIT = 30_000;
const emailShape = /^[^\s@]+@[^\s@]+\.[A-Za-z]{2,}$/;

async function loadCloud() {
  const status = await invoke("cloud_status").catch(() => null);
  if (status) cloud = status;
  renderCloud();
}

function show(id, on) { $(id).hidden = !on; }

function renderCloud() {
  if (!cloud) return;
  $("cloud-promise").textContent = cloud.promise;
  $("cloud-only").textContent = cloud.only;
  $("cloud-goes").textContent = cloud.goes;
  const signedIn = cloud.signedIn;
  show("cloud-signed-out", !signedIn);
  show("cloud-other-row", !signedIn && codeSent);
  show("cloud-signed-in", signedIn);
  for (const id of ["cloud-use-dictation-row", "cloud-use-commands-row", "cloud-delete-row"]) show(id, signedIn);
  if (!signedIn) {
    confirmingDelete = false;
    const email = $("cloud-email").value.trim();
    $("cloud-step").textContent = codeSent ? `Enter the code sent to ${email}` : "Sign in with your email";
    $("cloud-step-about").textContent = codeSent
      ? "It works for 10 minutes. Not in your inbox? Check your spam or junk folder."
      : `${cloud.what} We'll email you a six-digit code. No password.`;
    show("cloud-email", !codeSent);
    show("cloud-send", !codeSent);
    show("cloud-cancel-send", !codeSent && cloudBusy);
    show("cloud-code", codeSent);
    show("cloud-verify", codeSent);
    $("cloud-email").disabled = cloudBusy;
    $("cloud-code").disabled = cloudBusy;
    $("cloud-send").disabled = cloudBusy || !email;
    $("cloud-send").textContent = cloudBusy && !codeSent ? "Sending…" : "Email Me a Code";
    $("cloud-verify").disabled = cloudBusy || $("cloud-code").value.length !== 6;
    $("cloud-verify").textContent = cloudBusy && codeSent ? "Signing In…" : "Sign In";
    $("cloud-other").disabled = cloudBusy;
    renderResend();
    if (!codeSent && !email && cloud.email) $("cloud-email").value = cloud.email;
    return;
  }
  $("cloud-who").textContent = `Signed in as ${cloud.email || "you"}`;
  const allowance = cloud.allowance;
  $("cloud-allowance").textContent = allowance
    ? (allowance.usedUp
      ? `This month's free allowance is used up · renews ${allowance.renewsOn}. Until then, dictation and commands `
        + "use the models on this PC."
      : `${allowance.leftPercent}% of this month's free allowance left · renews ${allowance.renewsOn}`)
    : cloud.allowanceProblem ? `Couldn't check this month's allowance. ${cloud.allowanceProblem}`
    : "Checking this month's allowance…";
  show("cloud-bar", Boolean(allowance));
  $("cloud-fill").style.width = allowance ? `${Math.max(0, Math.min(100, allowance.leftPercent))}%` : "0";
  show("cloud-usage", Boolean(allowance));
  if (allowance) {
    $("cloud-usage").textContent = `${allowance.speechMinutes} min of dictation · ${allowance.requests} `
      + `${allowance.requests === 1 ? "request" : "requests"} this month`;
  }
  $("cloud-refresh").disabled = cloudBusy;
  $("cloud-refresh").textContent = cloudBusy && !confirmingDelete ? "Checking…" : "Refresh";
  $("cloud-sign-out").disabled = cloudBusy;
  // What uses it: each on only once it's turned on.
  const uses = cloud.uses || {};
  $("cloud-use-dictation").checked = Boolean(uses.dictation);
  $("cloud-use-dictation").disabled = Boolean(cloud.ownSarvamKey);
  $("cloud-use-dictation-about").textContent = cloud.ownSarvamKey
    ? "Your own Sarvam key is saved, so Sarvam speech uses it and not Murmur Cloud."
    : cloud.dictationUse;
  $("cloud-use-commands").checked = Boolean(uses.commands);
  $("cloud-use-commands-about").textContent = `${cloud.commandsUse} ${cloud.fallback}`;
  show("cloud-delete", !confirmingDelete);
  show("cloud-delete-cancel", confirmingDelete);
  show("cloud-delete-confirm", confirmingDelete);
  $("cloud-delete-about").textContent = confirmingDelete
    ? "Delete your Murmur Cloud account? Murmur Cloud deletes it, the devices signed in to it and its usage, and "
      + "signs you out here. Dictation and commands go back to this PC. This can't be undone."
    : "Deletes the account, the devices signed in to it and its usage on Murmur Cloud, and signs you out here. "
      + "Nothing on this PC is deleted.";
  $("cloud-delete-confirm").disabled = cloudBusy;
  $("cloud-delete-confirm").textContent = cloudBusy && confirmingDelete ? "Deleting…" : "Delete Account";
}

/// Resend, after a 30-second wait (the seconds left on the button).
function renderResend() {
  const wait = Math.ceil((resendAt - Date.now()) / 1000);
  $("cloud-resend").disabled = cloudBusy || wait > 0;
  $("cloud-resend").textContent = wait > 0 ? `Resend Code (${wait} s)` : "Resend Code";
  clearTimeout(resendTimer);
  if (wait > 0 && codeSent) resendTimer = setTimeout(renderResend, 1000);
}

function cloudProblem(text, where = "cloud-problem") {
  $(where).textContent = text || "";
  $(where).hidden = !text;
}

function cloudNote(text) {
  $("cloud-note").textContent = text || "";
  $("cloud-note").hidden = !text;
}

/// Runs one request: busy while it goes, its problem in words when it fails; a cancelled one's answer is ignored.
async function cloudDo(work, where = "cloud-problem") {
  const mine = ++cloudRequest;
  cloudBusy = true;
  cloudProblem("", where);
  renderCloud();
  try {
    await work(() => mine === cloudRequest);
  } catch (error) {
    if (mine === cloudRequest) cloudProblem(String(error), where);
  }
  if (mine === cloudRequest) {
    cloudBusy = false;
    renderCloud();
  }
}

async function sendCode(again) {
  const email = $("cloud-email").value.trim();
  if (!emailShape.test(email)) {
    cloudProblem("Enter a full email address, like name@example.com.");
    $("cloud-email").focus();
    return;
  }
  cloudNote("");
  await cloudDo(async (current) => {
    await invoke("cloud_send_code", { email });
    if (!current()) return;
    codeSent = true;
    lastTried = "";
    resendAt = Date.now() + RESEND_WAIT;
    $("cloud-code").value = "";
    if (again) cloudNote("A new code is on its way. Only the newest code works.");
  });
  if (codeSent) $("cloud-code").focus();
}

async function verifyCode() {
  const code = $("cloud-code").value;
  if (code.length !== 6) {
    cloudProblem("Enter the six-digit code from the email.");
    return;
  }
  lastTried = code;
  cloudNote("");
  await cloudDo(async (current) => {
    try {
      await invoke("cloud_sign_in", { email: $("cloud-email").value.trim(), code });
    } catch (error) {
      // A code that can't work again: cleared, so a new one can be pasted.
      if (/expired|Too many wrong codes/.test(String(error))) { $("cloud-code").value = ""; lastTried = ""; }
      throw error;
    }
    if (!current()) return;
    codeSent = false;
    $("cloud-code").value = "";
    await load();
    await loadCloud();
  });
  if (codeSent) $("cloud-code").focus();
}

function backToEmail(keep) {
  cloudRequest++;            // whatever was out is ignored
  cloudBusy = false;
  codeSent = false;
  lastTried = "";
  $("cloud-code").value = "";
  if (!keep) $("cloud-email").value = "";
  cloudProblem("");
  cloudNote("");
  renderCloud();
  $("cloud-email").focus();
}

$("cloud-email").addEventListener("input", () => { cloudProblem(""); renderCloud(); });
$("cloud-email").addEventListener("keydown", (event) => { if (event.key === "Enter") sendCode(false); });
$("cloud-send").onclick = () => sendCode(false);
$("cloud-resend").onclick = () => { if (Date.now() >= resendAt) sendCode(true); };
$("cloud-cancel-send").onclick = () => backToEmail(true);
$("cloud-other").onclick = () => backToEmail(true);
$("cloud-cancel").onclick = () => backToEmail(false);
// Paste anything with the code in it ("Your code is 123 456"): only the digits stay, and six of them sign in.
$("cloud-code").addEventListener("input", () => {
  const field = $("cloud-code");
  const digits = field.value.replace(/\D/g, "").slice(0, 6);
  if (field.value !== digits) field.value = digits;
  if (digits.length < 6) lastTried = "";
  cloudProblem("");
  renderCloud();
  if (digits.length === 6 && digits !== lastTried && !cloudBusy) verifyCode();
});
$("cloud-code").addEventListener("keydown", (event) => { if (event.key === "Enter") verifyCode(); });
$("cloud-verify").onclick = () => verifyCode();

$("cloud-refresh").onclick = () => cloudDo(async () => { await loadCloud(); }, "cloud-account-problem");
$("cloud-sign-out").onclick = () => cloudDo(async () => {
  await invoke("cloud_sign_out");
  // The "murmur-cloud-ended" event below says it and reloads.
}, "cloud-account-problem");
// Each switch: read before anything redraws, then the new state shown once it's saved.
for (const job of ["dictation", "commands"]) {
  const box = $(`cloud-use-${job}`);
  box.addEventListener("change", () => {
    const on = box.checked;
    if (cloud && cloud.uses) cloud.uses[job] = on;
    cloudDo(async () => {
      await invoke("use_murmur_cloud", { [job]: on });
      await load();
      await loadCloud();
    }, "cloud-account-problem");
  });
}
$("cloud-delete").onclick = () => { confirmingDelete = true; cloudProblem("", "cloud-account-problem"); renderCloud(); };
$("cloud-delete-cancel").onclick = () => { confirmingDelete = false; renderCloud(); };
$("cloud-delete-confirm").onclick = () => cloudDo(async () => {
  await invoke("cloud_delete_account");
  confirmingDelete = false;
}, "cloud-account-problem");

// The sign-in ended (signed out here, the account deleted, or it stopped working): dictation and commands are back on
// this PC; say so where the sign-in was.
tauri.event.listen("murmur-cloud-ended", async ({ payload }) => {
  codeSent = false;
  confirmingDelete = false;
  await load().catch(() => {});
  await loadCloud();
  cloudNote(payload && payload.note);
});

async function loadModels() {
  models = await invoke("ollama_models").catch(() => null);
  render();
}

$("ai-detect").addEventListener("change", () => set("detect", $("ai-detect").checked));
$("ai-speaks").addEventListener("change", () => set("speaks", $("ai-speaks").checked));
$("ai-cleanup").addEventListener("change", () => set("cleanup", $("ai-cleanup").checked));
$("ai-grammar").addEventListener("change", () => set("grammar", $("ai-grammar").checked));
$("ai-learn").addEventListener("change", () => set("learn", $("ai-learn").checked));
$("ai-engine").addEventListener("change", async () => {
  const chosen = $("ai-engine").value;
  // One at a time: the other one is turned off first.
  await setDictation("liveMode", chosen === "live");
  await set("newBrain", chosen === "brain");
});
$("ai-live-model").addEventListener("change", async () => {
  $("ai-live-key-result").hidden = true;
  await setDictation("liveModel", $("ai-live-model").value);
  await load();
});
$("ai-live-speaks").addEventListener("change", async () => {
  await setDictation("liveSpeaks", $("ai-live-speaks").checked);
  await load();
});
$("ai-live-key-save").onclick = async () => {
  const key = $("ai-live-key").value.trim();
  const result = $("ai-live-key-result");
  try {
    await invoke("set_dictation", { choice: "liveKey", value: { model: $("ai-live-model").value, key } });
    result.classList.remove("problem");
    result.textContent = key ? "Saved." : "Removed.";
  } catch (error) {
    result.classList.add("problem");
    result.textContent = String(error);
  }
  result.hidden = false;
  $("ai-live-key").value = "";  // never kept in the page
  await load();
};
$("ai-live-key").addEventListener("keydown", (event) => { if (event.key === "Enter") $("ai-live-key-save").click(); });
$("ai-cleanup-model").addEventListener("change", () => set("cleanupModel", $("ai-cleanup-model").value));
$("ai-cleanup-download").onclick = async () => {
  const button = $("ai-cleanup-download");
  button.disabled = true;
  button.textContent = "Starting…";
  await invoke("download_cleanup_model").catch(fail);
  setTimeout(load, 300);
};
$("ai-provider").addEventListener("change", async () => {
  $("ai-key-result").hidden = true;
  $("ai-key").value = "";
  // Murmur Cloud, signed in: through use_murmur_cloud, so turning it off later puts back the model it replaced.
  if ($("ai-provider").value === "cloud" && cloud && cloud.signedIn) {
    await invoke("use_murmur_cloud", { commands: true }).catch(fail);
    await load();
    await loadCloud();
  } else {
    await set("provider", $("ai-provider").value);
  }
  if ($("ai-provider").value === "local") loadModels();
});
$("ai-local-model").addEventListener("change", () => set("localModel", $("ai-local-model").value));
$("ai-local-download").onclick = async () => {
  const button = $("ai-local-download");
  button.disabled = true;
  button.textContent = "Starting…";
  // The choice is kept, so it stays Murmur Agent if Ollama is installed later.
  await invoke("set_assistant", { choice: "localModel", value: info.builtInModel || "murmur-agent" }).catch(fail);
  await invoke("download_agent_model").catch(fail);
  setTimeout(load, 300);
};
$("ai-local-check").onclick = async () => {
  const button = $("ai-local-check");
  button.disabled = true;
  button.textContent = "Checking…";
  const problem = await invoke("check_ai", { provider: "local" }).catch((error) => String(error));
  button.disabled = false;
  button.textContent = "Check";
  $("ai-local-about").textContent = problem || "It answers. Commands and clean-up use it.";
  loadModels();
};
$("ai-key-save").onclick = async () => {
  const provider = info.provider;
  const key = $("ai-key").value;
  const button = $("ai-key-save");
  button.disabled = true;
  button.textContent = key.trim() ? "Checking…" : "Removing…";
  try {
    const problem = await invoke("save_api_key", { provider, key });
    if (key.trim()) showResult(problem, true); else $("ai-key-result").hidden = true;
    if (!problem) $("ai-key").value = "";
  } catch (error) {
    showResult(String(error), false);
  }
  button.disabled = false;
  button.textContent = "Save";
  await load();
};
$("ai-key").addEventListener("keydown", (event) => { if (event.key === "Enter") $("ai-key-save").click(); });
$("ai-key-check").onclick = async () => {
  const button = $("ai-key-check");
  button.disabled = true;
  button.textContent = "Checking…";
  const problem = await invoke("check_ai", { provider: info.provider }).catch((error) => String(error));
  showResult(problem, false);
  button.disabled = false;
  button.textContent = "Check";
  await load();
};
$("ai-workspace").addEventListener("change", () => set("workspace", $("ai-workspace").value));
$("ai-cloud-model").addEventListener("change", () => set(modelKey[info.provider], $("ai-cloud-model").value));
// Clearing everything takes a second click, within a few seconds.
let clearing = null;
$("ai-forget-all").onclick = async () => {
  const button = $("ai-forget-all");
  if (!clearing) {
    button.textContent = "Click Again to Clear";
    clearing = setTimeout(() => { clearing = null; button.textContent = "Clear Memory"; }, 4000);
    return;
  }
  clearTimeout(clearing);
  clearing = null;
  button.textContent = "Clear Memory";
  await invoke("forget_memory", { id: "all" }).catch(fail);
  await load();
};

// Another speech model chosen (Dictation → Language): whether dictation uses Murmur Cloud changes.
let speechModel = null;
tauri.event.listen("dictation", ({ payload }) => {
  if (!payload || payload.model === undefined || payload.model === speechModel) return;
  const first = speechModel === null;
  speechModel = payload.model;
  if (!first) load().catch(() => {});
});

// Shown afresh when the window comes back (a command may have remembered something meanwhile).
window.addEventListener("focus", () => { load().catch(() => {}); loadCloud().catch(() => {}); });

load().then(() => { if (info && info.provider === "local") loadModels(); });
loadCloud();
})();
