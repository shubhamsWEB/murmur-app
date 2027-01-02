<p align="center"><img src="Resources/AppIcon/preview-1024.png" width="104" alt="Murmur's starling icon"></p>

<h1 align="center">Murmur</h1>

<p align="center"><b>A personal assistant for your laptop.</b><br>
You talk, and it gets the task done across your apps. Open source, for Mac and Windows.</p>

<p align="center">
  <a href="https://github.com/shubhamsWEB/murmur-app/releases/latest/download/Murmur.dmg"><b>Download for Mac</b></a>
  ·
  <a href="https://github.com/shubhamsWEB/murmur-app/releases/latest/download/Murmur-Windows-Setup.exe"><b>Download for Windows</b></a>
  ·
  <a href="https://usemurmur.org/">Website</a>
</p>

<p align="center">
  <a href="https://github.com/shubhamsWEB/murmur-app/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/shubhamsWEB/murmur-app?label=release"></a>
  <a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-blue"></a>
</p>

<p align="center">
  <a href="https://usemurmur.org/film/"><img src="docs/media/film-poster.jpg" width="760" alt="Watch the film: a day with Murmur, 1 minute 10 seconds"></a>
  <br>
  <sub><a href="https://usemurmur.org/film/">Watch a day with Murmur</a> (70 seconds)</sub>
</p>

## What it does

| | For example |
|---|---|
| **Gets tasks done** | “Open Notes and write a packing list for Goa.” It plans the steps, reads the screen, and clicks and types for you. |
| **Live mode** | Keep talking while it works. On the Mac it learns your voice, so a film or other people don't give it orders. |
| **Remembers** | “When's my flight?” It knows the people, plans and promises you let it learn from. |
| **Takes meeting notes** | Decisions, who does what, and an answer ready when someone asks you something. |
| **Finds files** | “The clause about pets in the lease.” It searches inside documents, photos, audio and video. |
| **Types for you** | Hold one key and speak. Your words land where the cursor is, in any app. |

It asks before it pays, deletes or changes an account.

## Install

**Mac** (Apple silicon, macOS 14 or later)

```bash
curl -fsSL https://usemurmur.org/install.sh | sh
```

**Windows** (64-bit Windows 10 or 11, in PowerShell)

```powershell
irm https://usemurmur.org/install.ps1 | iex
```

Both scripts check the download before installing it. The Windows installer isn't code-signed yet, so a browser
download shows a warning.

Then hold **fn** on the Mac, or **Ctrl + Windows** on a PC, and speak.

[Using it on the Mac](docs/using-murmur.md) · [Using it on Windows](docs/windows.md)

## How it works

```
your voice → speech to text → type it, or do it? → plan → read the screen → act → check
```

- **Speech** runs on your computer by default, with NVIDIA Parakeet.
- **The model** is Murmur Agent, a Qwen3.5 4B fine-tuned on Murmur's own tools. It runs locally, with nothing else to
  install. You can switch to Claude, OpenAI, Sarvam, any Ollama model, or Murmur Cloud's free allowance.
- **The harness** is ordinary code around the model. It decides what needs your permission, what the model may see, and
  whether a step really worked.

| Code | What's there |
|---|---|
| [`Sources/AgentKit`](Sources/AgentKit) | The agent: planning, tools and permission checks |
| [`Sources/StarlingBrain`](Sources/StarlingBrain) | The screen agent and Live mode |
| [`Sources/VoiceKit`](Sources/VoiceKit) | Speech and meetings |
| [`Sources/MurmurMemory`](Sources/MurmurMemory), [`Sources/MurmurIndex`](Sources/MurmurIndex) | Memory and file search |
| [`shell`](shell) | The Windows app, in Rust |
| [`cloud`](cloud) | Murmur Cloud, the optional free plan |

## Privacy

By default, speech is turned into text and commands are planned on your own computer. Your files and search index stay
there. If you choose a cloud model, Live mode or Murmur Cloud, what a task needs goes to that service.
[What is sent, and when](docs/privacy.md).

## Contributing

Start with [CONTRIBUTING.md](CONTRIBUTING.md) and [Build from source](docs/building.md). Ask questions in
[Discussions](https://github.com/shubhamsWEB/murmur-app/discussions), and report security problems
[privately](SECURITY.md).

## Credits

File search is built on [DigUp](https://github.com/ARahim3/DigUp) by Abdur Rahim. The screen agent is ported from
Freefall (MIT, [licence](scripts/licenses/screen-agent-LICENSE.txt)). Speech runs on
[FluidAudio](https://github.com/FluidInference/FluidAudio) and [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx).
Full notices are in [Acknowledgements](Resources/Acknowledgements.txt).

[MIT](LICENSE) © 2026 Shubham Agrawal
