"""Records the parts of starling/cli.py (MIT) that starting a brain for the app uses, for their Rust port.

Writes shell/starling/clients/brain/agent/tests/fixtures/cli.json: _apply_key_envs, _vendor_has_key, serve_notes over
configs and environments (the notes and the config after), audio/stt.py's normalize_language, language_name and
loopback_url (serve_notes reads them), and the pointer line cmd_serve prints.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/cli.py
"""

from __future__ import annotations

import json
import os
from pathlib import Path

for k in list(os.environ):
    if k.startswith("STARLING_") or k.endswith("_API_KEY"):
        del os.environ[k]

from starling import cli  # noqa: E402
from starling.audio import stt  # noqa: E402
from starling.config import Config  # noqa: E402

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/cli.json"

KEYS = ["OPENAI_API_KEY", "ANTHROPIC_API_KEY", "GEMINI_API_KEY", "OPENROUTER_API_KEY", "DEEPSEEK_API_KEY", "MY_KEY",
        "STARLING_APP_KEYS", "STARLING_WHISPER_LOCAL_BASE_URL"]


def with_env(env):
    for k in KEYS:
        os.environ.pop(k, None)
    os.environ.update(env)


def err(exc):
    return {"error": type(exc).__name__, "message": str(exc)}


def main():
    out = {}
    rows = []
    for pairs in [[], ["openai=MY_KEY"], [" OpenAI = MY_KEY "], ["openai"], ["openai="], ["=X"], ["a=b=c"]]:
        cfg = Config()
        try:
            cli._apply_key_envs(cfg, pairs)
            rows.append([pairs, {k: v for k, v in sorted(cfg.key_envs.items())}])
        except SystemExit as exc:
            rows.append([pairs, {"exit": str(exc)}])
    out["apply_key_envs"] = rows

    rows = []
    for env in [{}, {"OPENAI_API_KEY": "sk-1"}, {"DEEPSEEK_API_KEY": "d"}]:
        with_env(env)
        cfg = Config()
        for spec in ["openai:gpt", "fake:demo", "deepseek:x", "structured:openai:x", "jev:openrouter:a", "ollama:l"]:
            rows.append([env, spec, cli._vendor_has_key(cfg, spec)])
    out["vendor_has_key"] = rows

    cases = [
        ({}, {}),
        ({"provider": "openai:gpt-6", "decider": "openai-decisions:x"}, {"OPENAI_API_KEY": "sk"}),
        ({"provider": "openai:gpt-6", "decider": "openai-decisions:x"}, {}),
        ({"provider": "openai:gpt-6"}, {"STARLING_APP_KEYS": "OPENAI_API_KEY"}),
        ({"provider": "openai:gpt-6"}, {"OPENAI_API_KEY": "sk", "STARLING_APP_KEYS": "OPENAI_API_KEY,X"}),
        ({"provider": "openai:gpt-6"}, {"OPENAI_API_KEY": "sk", "STARLING_APP_KEYS": ""}),
        ({"provider": "deepseek:deepseek-flash", "stt": "openai:whisper"}, {"DEEPSEEK_API_KEY": "d"}),
        ({"provider": "deepseek:deepseek-flash", "stt": "openai:whisper"}, {}),
        ({"provider": "anthropic:claude", "stt": "openai:whisper"}, {"ANTHROPIC_API_KEY": "a"}),
        ({"provider": "fake:demo", "stt": "whisper-local"}, {}),
        ({"provider": "fake:demo", "stt": "whisper-local"}, {"STARLING_WHISPER_LOCAL_BASE_URL": "http://10.0.0.2:9/v1"}),
        ({"provider": "fake:demo", "stt": "whisper-local"}, {"STARLING_WHISPER_LOCAL_BASE_URL": "http://[::1]:8/v1/"}),
        ({"provider": "fake:demo", "stt_language": "es"}, {}),
        ({"provider": "fake:demo", "stt_language": "sw"}, {}),
        ({"provider": "vercel:x"}, {}),
        ({"provider": "qwen:x"}, {}),
    ]
    rows = []
    for fields, env in cases:
        with_env(env)
        cfg = Config(**fields)
        try:
            notes = cli.serve_notes(cfg)
            rows.append({"fields": fields, "env": env, "notes": notes, "decider": cfg.decider, "stt": cfg.stt})
        except Exception as exc:
            rows.append({"fields": fields, "env": env, **err(exc)})
    with_env({})
    out["serve_notes"] = rows

    rows = []
    for code in [None, "", "auto", "detect", "ES", "pt-BR", "pt_BR", " zh-hant ", "eng", "e", "english", "es1", "x-y"]:
        try:
            rows.append([code, stt.normalize_language(code), stt.language_name(code)])
        except ValueError as exc:
            rows.append([code, err(exc)])
    out["language"] = rows

    rows = []
    for url in ["http://127.0.0.1:8080/v1", "http://127.0.0.1:8080/v1/", "https://127.9.9.9/v1", "http://[::1]:9/x/",
                "http://localhost:8080/v1", "ftp://127.0.0.1/v1", "http://user:pw@127.0.0.1:1/v1", "http:///v1",
                "http://10.0.0.1/v1", "HTTP://127.0.0.1:80/V1", "not a url"]:
        try:
            rows.append([url, stt.loopback_url(url)])
        except stt.LocalURLError as exc:
            rows.append([url, err(exc)])
    out["loopback_url"] = rows

    from starling.point import PointerError, pointer_url

    rows = []
    for spec, fields in [("dexter:ws://127.0.0.1:8770/ws", {}), ("dexter", {}), ("dexter", {"dexter_url": "ws://127.0.0.1:1/ws"}),
                         ("other", {}), ("dexter:ws://10.0.0.1:1/ws", {}),
                         ("dexter:ws://10.0.0.1:1/ws", {"dexter_allow_cleartext": True})]:
        cfg = Config(pointer=spec, **fields)
        try:
            rows.append([spec, fields, pointer_url(spec, cfg)])
        except PointerError as exc:
            rows.append([spec, fields, err(exc)])
    out["pointer_url"] = rows
    OUT.write_text(json.dumps(out, indent=1, ensure_ascii=True) + "\n", encoding="utf-8")
    print("wrote", OUT, os.path.getsize(OUT), "bytes")


main()
