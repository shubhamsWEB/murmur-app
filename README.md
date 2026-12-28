<p align="center"><img src="Resources/AppIcon/preview-1024.png" width="112" alt="Murmur's Starling icon"></p>

<h1 align="center">Murmur</h1>

<p align="center"><b>Talk to your Mac.</b> A free voice assistant that types what you say in any app, finds your
files from a description, and does small jobs for you. Speech is recognised on your Mac and never leaves it.</p>

<p align="center">
  <a href="https://github.com/shubhamsWEB/murmur-app/releases/latest/download/Murmur.dmg"><b>Download Murmur for Mac</b></a>
  ·
  <a href="https://github.com/shubhamsWEB/murmur-app/releases/latest/download/Murmur-Windows-Setup.exe"><b>Download for Windows</b></a>
  ·
  <a href="https://usemurmur.org/">Website</a>
  ·
  <a href="https://github.com/shubhamsWEB/murmur-app/releases">All releases</a>
</p>

<p align="center">
  <a href="https://github.com/shubhamsWEB/murmur-app/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/shubhamsWEB/murmur-app?label=release"></a>
  <img alt="macOS 14 or later, Apple silicon" src="https://img.shields.io/badge/macOS-14%2B%20%C2%B7%20Apple%20silicon-lightgrey">
  <img alt="Windows 10 or 11" src="https://img.shields.io/badge/Windows-10%20%C2%B7%2011-lightgrey">
  <a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-blue"></a>
</p>

<p align="center">
  <a href="https://www.producthunt.com/products/murmur-18?embed=true&amp;utm_source=badge-featured&amp;utm_medium=badge&amp;utm_campaign=badge-murmur-27023602-121b-4eab-968c-bfa99febae2b" target="_blank" rel="noopener noreferrer"><img alt="Murmur - Talk to your Mac. A free, private voice assistant | Product Hunt" width="250" height="54" src="https://api.producthunt.com/widgets/embed-image/v1/featured.svg?post_id=1280346&amp;theme=light&amp;t=1792047746820"></a>
</p>

<p align="center">
  <a href="https://usemurmur.org/film/"><img src="docs/media/film-poster.jpg" width="820" alt="Watch the film: a day with Murmur, 1 minute 10 seconds. A video call beside Murmur's meeting notes, with an answer already written."></a>
  <br>
  <sub><b>A day with Murmur, in 70 seconds:</b> voice typing in any app, a 400-page report read for you, a whole job done,
  meeting notes hidden from the screen share, and memory. <a href="https://usemurmur.org/film/">Watch the film</a></sub>
</p>

---

## What it does

| | You say | What happens |
|---|---|---|
| **Dictate** | “Running late, start without me.” | Typed where your cursor is, in any app. |
| **Rewrite** | “Make this shorter.” *(with text selected)* | The selection is rewritten in place. Also “translate this”, “reply to this”. |
| **Find files** | “The clause about pets in the lease.” | Searches photos, PDFs, documents, audio and video by what’s inside them. |
| **Get things done** | “Open YouTube in Chrome.” | Opens apps and sites, changes settings, runs multi-step tasks, starts Claude Code or Codex. |

Everything starts with one key: hold **fn** and speak. Murmur works out whether you’re writing or asking it to do
something.


## Install

From Terminal, in one line:

```bash
curl -fsSL https://usemurmur.org/install.sh | sh
```

It downloads the latest Murmur.dmg, checks it against the release's `SHA256SUMS.txt` and that the app is signed with
Murmur's Developer ID and notarized by Apple, then puts Murmur in Applications and opens it. Nothing is installed if a
check fails, and it never asks for your password. On Windows, in PowerShell: `irm https://usemurmur.org/install.ps1 | iex`
(the same checks, then the installer runs for your account only). The scripts are `scripts/install.sh` and
`scripts/install.ps1`; `bash scripts/test-install.sh` tests them.

Or by hand:

1. [Download **Murmur.dmg**](https://github.com/shubhamsWEB/murmur-app/releases/latest/download/Murmur.dmg), open it,
   and drag Murmur to Applications.
2. Open Murmur. If macOS says it can’t verify the developer, go to **System Settings → Privacy & Security** and click
   **Open Anyway**. You only do this once.
3. Allow the **microphone**, and turn on Murmur under **Privacy & Security → Accessibility**. Accessibility is what lets
   it see the fn key and type into other apps.
4. Set **System Settings → Keyboard → “Press 🌐 key to”** to **Do Nothing**, so fn doesn’t also open the emoji picker.
5. Choose the folders Murmur may search. The first index takes a while; you can search while it runs.

Murmur needs a Mac with Apple silicon on macOS 14 or later. The speech and search models download on first launch.

### Windows

Murmur for Windows does what the Mac app does in the same sidebar window: dictation (English, Hinglish and 25
European languages), AI clean-up, voice commands and file search.

1. [Download **Murmur-Windows-Setup.exe**](https://github.com/shubhamsWEB/murmur-app/releases/latest/download/Murmur-Windows-Setup.exe)
   and run it. It installs for your account only, so it needs no admin rights.
2. The installer isn't code-signed yet, so Windows warns about it. If Chrome blocks the download, open its downloads
   (Ctrl + J) and choose **Keep**. If SmartScreen says it protected your PC, click **More info → Run anyway**.
3. Choose the folders Murmur may search. The search model (865 MB) and the speech model (about 650 MB) download by
   themselves.
4. Hold **Ctrl + Windows**, speak, and let go: the words are typed where your cursor is. Right Ctrl or Right Alt can
   be the key instead (Settings, where you also pick the microphone and the language).

| Keys | Does |
|---|---|
| Hold **Ctrl + Windows** | Talk. Let go, and it's typed or done. |
| Double-tap **Ctrl + Windows** | Hands-free: talk as long as you like, tap again to finish. **Esc** cancels. |
| Hold **Ctrl + Windows + Alt** | Always a command, never typed (as **fn + ⌃** on the Mac). |
| Hold **Ctrl + Windows + Shift** | Always typed as you said it, never a command. |
| **Ctrl + Shift + Space** | Search your files by describing them. |

Commands open and close apps, open Settings pages, folders and websites (in the browser you name), change the volume
and brightness, control media, write in an app, open your files by description, work on selected text ("summarise
this", "make this more formal") and run PowerShell commands, asking you before anything that changes something. They
need a model: [Ollama](https://ollama.com) on the PC, or a Claude or OpenAI key, in **Settings → Commands & AI**.
Common ones ("open Spotify", "volume 30") need none. Press **Esc** (or choose **Stop Command** in the tray) to stop a
command after the step it's on; a new command stops the one before it. When Murmur asks something ("Which file do you
mean?"), say the answer and the same command carries on. Reading the screen, clicking and sending messages are Mac-only
for now.

AI clean-up uses **Murmur Cleanup**, Murmur's own small model trained only to tidy dictation, once it's downloaded
(0.5 GB through Ollama, from **Settings → Commands & AI → Clean-up model**). Until then, or with **Same as commands**
chosen, it uses the commands' model.

The Murmur button sits above the taskbar (drag it anywhere; click it to open Murmur), and the listening pill grows out
of it while you talk.

It needs 64-bit Windows 10 or 11. Speech runs on the processor through [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx):
NVIDIA's Parakeet for English and the European languages, and Oriserve's
[Whisper-Hindi2Hinglish-Apex](https://huggingface.co/Oriserve/Whisper-Hindi2Hinglish-Apex) for Hinglish, as on the Mac.
Hinglish is a 1 GB model and takes a few seconds per dictation on a processor alone; on some PCs it doesn't load yet,
and Murmur says so. Nothing you say leaves the PC.

Murmur for Windows updates itself, as the Mac app does.

## Using it

| Keys | Does |
|---|---|
| Hold **fn** | Talk. Let go, and it’s typed or done. |
| Double-tap **fn** | Hands-free: talk as long as you like, tap fn again to finish. **Esc** cancels. |
| Hold **fn + ⌃** | Always a command, never typed. |
| **⇧⌘Space** | Search your files by describing them. Return opens the best match. |

A small capsule at the bottom of the screen shows when Murmur is listening and what it did. Quiet Voice (in the
menu bar menu and on the Dictation page) boosts soft speech; like all dictation, it runs on this Mac.

### Commands

Typing is the default, so Murmur only treats your words as a command when it’s clearly one:

- **Instant, no model needed:** “open Slack”, “quit Spotify”, “volume 30”, “mute”, “brightness down”, “lock the
  screen”, “take a screenshot”, “open YouTube in Chrome”, “search the web for …”, “open my resume PDF”,
  “run shortcut Morning”, “check for updates”.
- **Everything else** goes to a model that plans the steps: multi-step tasks across apps (“open Notes and write a
  packing list for Goa”), work on selected text (“summarise this and add it to Notes”), Terminal commands (“how
  much disk space is left?”), or a quick answer in a small panel.
- **Coding:** “build a React app with a hello world page” starts Claude Code or Codex in Terminal, in a new project
  folder, with your own login.
- **In your browser** (Chrome, Safari, Brave, Edge, Arc), Murmur works inside the page: reads it (“summarise this
  page”), clicks links and buttons by their words, fills in and submits fields, scrolls, switches tabs, pauses the
  video. Turn on **Allow JavaScript from Apple Events** once (Chrome: View → Developer; Safari: Develop menu).
  Without it, Murmur reads and clicks the window through Accessibility instead.
- **In your apps**, Murmur scripts the ones that allow it (Notes, Reminders, Calendar, Mail, Messages, Finder, Music,
  System Events): “remind me to call Mom at 6”, “what’s on my calendar tomorrow”, “draft an email to Rahul”, “turn on
  dark mode”. macOS asks once per app (“Murmur wants to control Reminders”).
- **Mac switches:** Bluetooth, Wi-Fi, brightness to a percentage, volume, pause / resume / skip what’s playing.
- **Asks before:** quitting an app, running a Shortcut, clicking anything risky, running a Terminal command that
  changes anything (commands that only read run straight away; `sudo` never runs), and starting Claude Code or
  Codex (unless you turn on *Start without asking*).

Say “Murmur, …” first or hold ⌃ to make sure something is treated as a command. **Open Log** in the menu bar menu
shows every decision and why.

<details>
<summary><b>Choosing the model for commands</b></summary>

Pick it under **Commands & AI** in the app:

- **Local (default):** a model in [Ollama](https://ollama.com), free and offline. Install Ollama, then
  `ollama pull qwen3:4b` (`qwen3:1.7b` is faster, `qwen3:8b` is smarter).
- **Claude** or **OpenAI:** faster and better at long tasks, with your own API key, stored in the macOS Keychain.
  If a cloud call fails, Murmur falls back to the local model.

Other model ids: `defaults write com.copico.Murmur anthropicModel <id>` (or `openaiModel`).

Claude Code and Codex can also help with commands. They are off until you allow them, and run with your own login:
as helpers they can’t change files (Claude Code `--permission-mode dontAsk`, Codex `--sandbox read-only`); for
“build …” requests they work in their new project folder (`acceptEdits` / `--full-auto`).
</details>

## Privacy

- **Your voice** is transcribed on your Mac by NVIDIA Parakeet on the Neural Engine. Audio is held in memory only
  while it’s transcribed, and never saved or sent anywhere.
- **Your files** are indexed on your Mac, only in the folders you choose, with Google DeepMind’s EmbeddingGemma 2.
- **Your screen** is read only while a command needs it: the browser page’s text, or the front window’s text and buttons through Accessibility,
  or, if you allow **Screen Recording**, its text read from a picture of the window, on your Mac. The picture isn't
  saved, and it stays on your Mac with one exception, next.
- **Commands** stay on your Mac with the local model. If you choose Claude or OpenAI, the command’s words, the front
  app’s name, any selected text and, when a step reads the screen or a page, that text are sent to that provider.
  Never audio, never files.
- **Murmur Cloud** (optional) gets the command and the screen text it needs. Since 1.13, when a command has to look at
  an app that can’t be read as text (a canvas page, icons), a picture of that window goes too, and isn’t kept. The
  picture stays on your Mac when Murmur recognises a password manager, a banking, payment, health or ID page, or a
  password, key or card number on it; no check is perfect, so to keep every picture on your Mac set **Commands & AI ›
  Screenshots go to** to **On this Mac**. With your own Claude or OpenAI key, pictures go to that
  provider only if you choose **The cloud model** there.
- **AI cleanup** (off unless you turn it on) tidies dictation with the same model as commands: on your Mac with the
  local model, or, if you chose Claude or OpenAI, the dictated words are sent to that provider. Never audio.
- **Network use** is otherwise limited to the one-time model downloads from Hugging Face, update checks and, on the
  Mac, the browser Murmur uses for background tasks (about 200 MB from Google, and again when there’s a newer version).

Settings, the index and models live in `~/Library/Application Support/Murmur`.

## Build from source

You need an Apple silicon Mac on macOS 14 or later, and Xcode 26 (Swift 6.2).

```bash
git clone https://github.com/shubhamsWEB/murmur-app.git murmur
cd murmur
./build.sh                          # the first build fetches packages and compiles llama.cpp: 10+ minutes
open build.noindex/Murmur.app
```

To work in Xcode, `open Package.swift`, pick the **MurmurApp** scheme and run. Test permissions with `./build.sh`,
because only a signed .app keeps them.

<details>
<summary><b>Signing, so permissions survive rebuilds</b></summary>

Without an identity, `build.sh` signs ad hoc and macOS forgets the Accessibility permission after every rebuild.
Use your free Apple Development certificate (Xcode → Settings → Accounts → add your Apple ID):

```bash
security find-identity -v -p codesigning           # copy the "Apple Development: …" name
echo "Apple Development: Your Name (TEAMID)" > .sign-id
```

`scripts/reset-to-new-user.sh` clears permissions and settings, to test the first-launch experience again.
</details>

<details>
<summary><b>Windows</b></summary>

The Windows app is the Tauri shell in `shell/` (Rust and HTML), with the search engine (`murmur-engine.exe`, from
`Sources/MurmurEngine`) as its helper. GitHub Actions builds it (`.github/workflows/windows.yml`: on every push to the `windows` branch, by hand from the Actions tab, and in every release): the engine with
Swift 6.4, llama.cpp with its Vulkan backend, a small LGPL ffmpeg, then the NSIS installer. The run also transcribes a
recording with the speech model and installs and launches the app to check that search works.

To build on a Windows PC instead, run `scripts\windows-build.ps1 -Install` in PowerShell: it installs the tools with
winget the first time, runs the workflow's steps and installs the result. **Windows speech** (`windows-speech.yml`)
loads and runs each dictation model on Windows in a few minutes, without building the rest of the app.

Dictation links sherpa-onnx's build **without** text to speech (`scripts/fetch-speech-runtime.sh`). The crate's default
build includes espeak-ng, which is GPL-3.0, and `package-windows.sh` refuses to package an app that contains it.

**Hinglish:** the **Hinglish model** workflow converts Oriserve's weights to sherpa-onnx's format
(`scripts/hinglish/build.sh`), checks the result against what the same weights write in PyTorch, and publishes it as
the pre-release `hinglish-apex-v1` (never "latest", so the Mac download link is untouched). The app downloads it from
there, checking each file against the release's `manifest.json`.

**Updates:** the app checks `updates/windows-x86_64.json` on `main`, which the release workflow writes (see
[Releasing](#releasing)). Its signing key's public half is in `shell/src-tauri/tauri.conf.json`.

<details>
<summary><b>Publishing a release</b></summary>

1. Bump `CFBundleShortVersionString` and `CFBundleVersion` in `Resources/Info.plist`.
2. Run `./scripts/release.sh`. It builds the DMG and publishes GitHub release `v<version>` with `Murmur-<version>.dmg`
   and `Murmur.dmg`.

The download link above and the website both point at `releases/latest/download/Murmur.dmg`, so they serve the new
version straight away. With a Developer ID certificate and stored notary credentials, `scripts/make-dmg.sh` also
notarizes the app so it opens without the security prompt. Needs the GitHub CLI: `brew install gh && gh auth login`.
</details>

## Releasing

1. Write what's new in `scripts/release-notes/<version>.md` and commit it on `main`.
2. On your Mac, run `scripts/release.sh <version> && scripts/release-from-mac.sh <version>`.

The first sets the version in `Resources/Info.plist`, `shell/src-tauri/tauri.conf.json` and `Cargo.toml`, commits, tags
`v<version>` and pushes, and GitHub starts building the Windows installer. The second builds, signs and notarizes the
Mac app meanwhile, waits for the Windows build to pass, asks, and publishes both as the newest release (`Murmur.dmg` and
`Murmur-Windows-Setup.exe`, which the website and this README link to). Then it writes the update feeds on `main` that
installed copies check: `updates/appcast.xml` (Sparkle, Mac) and `updates/windows-x86_64.json` (Windows). If either build
fails, nothing is published; fix it and run the same command again.

GitHub can build the Mac app and publish too, when it has a Mac free: set the repository variable `MAC_ON_GITHUB` to `true`.

It needs these repository secrets (Settings → Secrets and variables → Actions):

| Secret | What |
|---|---|
| `MAC_CERTIFICATE_P12`, `MAC_CERTIFICATE_PASSWORD` | the Developer ID Application certificate, exported as a .p12, base64-encoded |
| `APPLE_API_KEY_P8`, `APPLE_API_KEY_ID`, `APPLE_API_ISSUER` | an App Store Connect API key for notarization |
| `SPARKLE_PRIVATE_KEY` (and the variable `SPARKLE_PUBLIC_KEY`) | Sparkle's EdDSA key pair, for Mac updates |
| `TAURI_SIGNING_PRIVATE_KEY`, `TAURI_SIGNING_PRIVATE_KEY_PASSWORD` | the Windows updater's key |

Windows betas between releases are published by **Windows release** from `.github/windows-beta/release.json`.

## Related

- **Website:** [usemurmur.org](https://usemurmur.org/), source in
  [shubhamsWEB/murmur](https://github.com/shubhamsWEB/murmur)

## Support

Questions, ideas and help → [GitHub Discussions](https://github.com/shubhamsWEB/murmur-app/discussions). Bugs and feature requests → [issue templates](https://github.com/shubhamsWEB/murmur-app/issues/new/choose). More in [SUPPORT.md](SUPPORT.md).

## Contributing

Contributions are welcome: bug reports, fixes, docs and translations. Read [CONTRIBUTING.md](CONTRIBUTING.md) first.
Small pull requests that do one thing get reviewed fastest. By taking part you agree to follow the
[Code of Conduct](CODE_OF_CONDUCT.md). Questions and ideas go to
[Discussions](https://github.com/shubhamsWEB/murmur-app/discussions); bugs and feature requests have
[issue templates](https://github.com/shubhamsWEB/murmur-app/issues/new/choose).

## Security

Please don't report security problems in a public issue, discussion or pull request. Report them privately by email
to **shubhama664@gmail.com** with the subject `Security: Murmur`, or with GitHub's private
[Report a vulnerability](https://github.com/shubhamsWEB/murmur-app/security/advisories/new) form. Only the latest
release receives security fixes. Details are in [SECURITY.md](SECURITY.md).

## License

Released under the [MIT License](LICENSE). © 2026 Shubham Agrawal.

## Credits

Murmur is built on [DigUp](https://github.com/ARahim3/DigUp) by Abdur Rahim, which provides its file index and search.
Speech recognition runs on [FluidAudio](https://github.com/FluidInference/FluidAudio) on the Mac and on
[sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) with ONNX Runtime on Windows. The Windows app is DigUp's Tauri
shell. Full notices are in [`Resources/Acknowledgements.txt`](Resources/Acknowledgements.txt); the Windows installer
carries its own, made by `scripts/notices.py`.

Released under the [MIT License](LICENSE).
