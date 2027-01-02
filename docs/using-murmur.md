# Using Murmur on the Mac

| Keys | Does |
|---|---|
| Hold **fn** | Talk. Let go, and it’s typed or done. |
| Double-tap **fn** | Hands-free: talk as long as you like, tap fn again to finish. **Esc** cancels. |
| Hold **fn + ⌃** | Always a command, never typed. |
| **⇧⌘Space** | Search your files by describing them. Return opens the best match. |

A small capsule at the bottom of the screen shows when Murmur is listening and what it did. Quiet Voice (in the
menu bar menu and on the Dictation page) boosts soft speech; like all dictation, it runs on this Mac.

## Commands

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
- **Asks before:** paying, deleting, changing an account or your Mac's protection, writing over a file, installing
  software, running code it doesn't know, and sending something you didn't ask it to. Everything else just happens;
  `sudo` never runs.

Say “Murmur, …” first or hold ⌃ to make sure something is treated as a command. **Open Log** in the menu bar menu
shows every decision and why.

<details>
<summary><b>Choosing the model for commands</b></summary>

Pick it under **Commands & AI** in the app:

- **Local (default):** Murmur Agent, Murmur's own model (Qwen3.5 4B, fine-tuned on Murmur's tools). It's a 2.8 GB
  download that Murmur runs itself, free and offline. Other local models work through [Ollama](https://ollama.com).
- **Murmur Cloud:** a free monthly allowance, with no model to download and no key. You sign in with your email.
- **Claude**, **OpenAI** or **Sarvam:** faster and better at long tasks, with your own API key, stored in the macOS Keychain.
  If a cloud call fails, Murmur falls back to the local model.

Other model ids: `defaults write com.copico.Murmur anthropicModel <id>` (or `openaiModel`).

Claude Code and Codex can also help with commands. They are off until you allow them, and run with your own login:
as helpers they can’t change files (Claude Code `--permission-mode dontAsk`, Codex `--sandbox read-only`); for
“build …” requests they work in their new project folder (`acceptEdits` / `--full-auto`).
</details>
