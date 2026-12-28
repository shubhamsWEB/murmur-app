# Security Policy

Murmur is a voice assistant that hears what you say, reads your screen and acts on your Mac and Windows PC. Speech is
recognised on your device and never leaves it. Security reports are taken seriously.

## Supported versions

Only the latest release of Murmur receives security fixes. Please check that the problem still happens on the
[latest release](https://github.com/shubhamsWEB/murmur-app/releases/latest) before reporting.

| Version | Supported |
| ------- | --------- |
| Latest release (1.13.x) | ✅ |
| Older releases | ❌ |

## Reporting a vulnerability

**Please do not report security problems in a public issue, discussion or pull request.**

Report them privately by email to **shubhama664@gmail.com** with the subject line `Security: Murmur`. Include:

- the Murmur version and your OS (macOS or Windows version),
- what the problem is and what an attacker could do with it,
- steps to reproduce it, or a proof of concept,
- any fix you have in mind.

You can also use GitHub's private [Report a vulnerability](https://github.com/shubhamsWEB/murmur-app/security/advisories/new)
form.

## What to expect

- An acknowledgement within **3 working days**.
- An assessment of the report and whether it is accepted within **7 working days**.
- Fixes for accepted reports are released as soon as practical, and you are credited in the release notes unless you
  ask not to be.

Please give Murmur a reasonable time to fix the problem before telling anyone else about it.

## In scope

- Anything that lets speech, screen contents, files or other data leave the device when the user has not turned on an
  online feature.
- Anything that lets a website, a file, a chat message or another app make Murmur run commands or take actions the user
  did not ask for.
- Bypassing the macOS permissions (microphone, Accessibility, Screen Recording) Murmur asks for.
- Weaknesses in the update feed, code signing or release process.

## Out of scope

- Problems that need an attacker to already have full control of the user's Mac or PC.
- Reports from automated scanners without a working proof of concept.
- Missing hardening headers on the website (usemurmur.org).
