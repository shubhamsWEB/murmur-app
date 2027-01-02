# Build from source

## Mac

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

## Windows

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

## Releasing

1. Write what's new in `scripts/release-notes/<version>.md` and commit it on `main`.
2. On your Mac, run `scripts/release.sh <version> && scripts/release-from-mac.sh <version>`.

The first sets the version in `Resources/Info.plist`, `shell/src-tauri/tauri.conf.json` and `Cargo.toml`, commits, tags
`v<version>` and pushes, and GitHub starts building the Windows installer. The second builds, signs and notarizes the
Mac app meanwhile, waits for the Windows build to pass, asks, and publishes both as the newest release (`Murmur.dmg` and
`Murmur-Windows-Setup.exe`, which the website and the README link to). Then it writes the update feeds on `main` that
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
