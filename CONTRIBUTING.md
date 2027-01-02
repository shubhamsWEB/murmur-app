# Contributing to Murmur

Thanks for helping. Murmur has one maintainer, so small pull requests that do one thing get reviewed fastest.

## Before you write code

- **Bugs:** open an issue with your Mac or Windows version, the Murmur version, what you did, what you expected and
  what happened. A short screen recording helps.
- **Features and larger changes:** open an issue first, so we can agree on the approach before you spend time on it.
- **First contribution?** Issues labelled
  [`good first issue`](https://github.com/shubhamsWEB/murmur-app/labels/good%20first%20issue) are small and
  self-contained.

## Build and test

- **Mac:** follow [Build from source](README.md#build-from-source) in the README. Run the tests with `swift test`
  (or `swift test --filter VoiceKitTests` for the speech and meetings code).
- **Windows:** the app is a Tauri shell in `shell/src-tauri`. Run its tests with `cargo test` from that folder. The
  same README section covers the Windows build, including `scripts\windows-build.ps1` for building on a Windows PC.

## Pull requests

- The Mac, Windows and shared tests run on every pull request (`.github/workflows/tests.yml`). On your first ones, they
  start once the maintainer approves the run.
- One change per pull request. Say what changed, why, and how you tested it.
- Murmur behaves the same on Mac and Windows. If you change a feature on one, say in the pull request whether the other
  needs the same change. Meeting files (Markdown and SRT) must come out byte for byte the same from both apps.
- Speech stays on the device by default. Anything that sends audio or text to an online service must be off until the
  user turns it on, and must say so where it's turned on.
- New dependencies need a licence that allows Murmur to stay MIT. The Windows packaging script refuses GPL code (see
  the README).
- Don't commit API keys, recordings of other people, or personal files.

By contributing, you agree that your work is released under the [MIT licence](LICENSE).

## Be kind

Assume good faith, keep feedback about the code, and help newcomers find their way. Everyone taking part is
expected to follow the [Code of Conduct](CODE_OF_CONDUCT.md). The maintainer may remove comments or block accounts
that harass anyone.

## Reporting a security problem

Don't open a public issue for security problems. Follow [SECURITY.md](SECURITY.md) instead.
