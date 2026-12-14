// Settings → Commands & AI (window.html; src-tauri/src/commands): telling commands from dictation, AI clean-up and
// its style for each kind of app, the model (Murmur's own or Ollama's on this PC, or Claude, OpenAI or Sarvam with a key kept in
// Windows' Credential Manager), and what Murmur remembers. In a scope of its own, beside settings.js.
(() => {
"use strict";

const tauri = window.__TAURI__;
const invoke = (command, args) => tauri.core.invoke(command, args);
const $ = (id) => document.getElementById(id);

let info = null;          // assistant_info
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

const company = { anthropic: "Anthropic", openai: "OpenAI", sarvam: "Sarvam" };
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
  $("ai-model-about").textContent = provider === "local"
    ? "The model runs on this PC: nothing you say leaves it. Commands and clean-up are quicker with a cloud model."
    : `What you say as a command, and dictation to tidy, go to ${company[provider]} with your key. ` +
      "Without a working key, the model on this PC is used.";
  const problem = info.lastError && provider !== "local" ? info.lastError : "";
  $("ai-last-error").textContent = problem;
  $("ai-last-error").hidden = !problem;

  // The local model: Murmur's own (run by Murmur, one download), then Ollama's list once it's been asked.
  $("ai-local-row").hidden = provider !== "local";
  renderLocalModel();

  // A cloud model: its key (masked once saved), the workspace (Anthropic), and the model's name.
  const cloud = provider !== "local";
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
  info = await invoke("assistant_info").catch(() => null);
  render();
}

async function loadModels() {
  models = await invoke("ollama_models").catch(() => null);
  render();
}

$("ai-detect").addEventListener("change", () => set("detect", $("ai-detect").checked));
$("ai-cleanup").addEventListener("change", () => set("cleanup", $("ai-cleanup").checked));
$("ai-grammar").addEventListener("change", () => set("grammar", $("ai-grammar").checked));
$("ai-learn").addEventListener("change", () => set("learn", $("ai-learn").checked));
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
  await set("provider", $("ai-provider").value);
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

// Shown afresh when the window comes back (a command may have remembered something meanwhile).
window.addEventListener("focus", () => { load().catch(() => {}); });

load().then(() => { if (info && info.provider === "local") loadModels(); });
})();
