"""Records what starling/config.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports, and what Python 3.13's
tomllib (which it reads config files with) does with TOML text. Writes
shell/starling/clients/brain/agent/tests/fixtures/config.json.

Values are tagged so ints, floats, bools, dates and tables stay apart in JSON: {"s": str}, {"i": "123"} (text, any
size), {"f": repr}, {"b": bool}, {"d": repr of a date/time/datetime}, {"a": [...]}, {"t": [[key, value], ...]}.
load_config cases run in a fresh folder ("{dir}" in messages) holding the user config ("user.toml"), the
working-directory config ("starling.toml", the CWD one) or an explicit file ("explicit.toml"), with only the
environment given (HOME=/home/fixture, set before import, so data_dir's default is /home/fixture/.starling).

Run isolated, from outside the Starling checkout: .../starling-src/venv/bin/python -I docs/starling-port/recorders/config.py
"""

from __future__ import annotations

import contextlib
import dataclasses
import datetime
import io
import json
import os
import sys
import tempfile
import tomllib
from pathlib import Path

os.environ["HOME"] = "/home/fixture"
for k in list(os.environ):
    if k.startswith("STARLING_") or k.upper().endswith(("_API_KEY", "_KEY", "_TOKEN", "_SECRET")):
        del os.environ[k]

from starling import config as C  # noqa: E402
from starling import redact as R  # noqa: E402

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/config.json"
BASE_ENV = dict(os.environ)


def tag(v):
    if isinstance(v, bool):
        return {"b": v}
    if isinstance(v, int):
        return {"i": str(v)}
    if isinstance(v, float):
        return {"f": repr(v)}
    if isinstance(v, str):
        return {"s": v}
    if isinstance(v, (datetime.date, datetime.time)):
        return {"d": repr(v)}
    if isinstance(v, list):
        return {"a": [tag(x) for x in v]}
    if isinstance(v, dict):
        return {"t": [[k, tag(x)] for k, x in v.items()]}
    raise TypeError(type(v))


def fields(cfg):
    return [[f.name, tag(getattr(cfg, f.name))] for f in dataclasses.fields(cfg)]


@contextlib.contextmanager
def environ(env):
    saved = dict(os.environ)
    os.environ.clear()
    os.environ.update(BASE_ENV)
    os.environ.update(env)
    R._extra_envs.clear()
    try:
        yield
    finally:
        os.environ.clear()
        os.environ.update(saved)


# ------------------------------------------------------------------ tomllib
docs = [
    "", "\n", "# comment only\n", 'a = "x"', "a = 1\nb = 2.5\nc = true\nd = false", "a = 1 # trailing\n",
    'a = "x"\na = "y"', "[t]\nx = 1\n[t]\ny = 2", "[t]\nx = 1\n[t.u]\ny = 2", "[[arr]]\nx = 1\n[[arr]]\nx = 2",
    "a = [1, 2, 3]", "a = [1, \"x\", [true], {b = 1}]", "a = [\n 1,\n 2, # c\n]\n", "a = []", "a = [,]", "a = [1,,2]",
    "t = {x = 1, y = {z = 2}}", "t = {}", "t = {x = 1,}", "t = {x = 1, x = 2}", "t = {a.b = 1, a.c = 2}",
    "a.b.c = 1\na.b.d = 2", "a.b = 1\n[a]\nc = 2", "[a.b]\nx = 1\n[a]\ny = 2", "a = {b = 1}\n[a.c]\nx=1",
    "a = 1\n[a]\nx=1", "[[a]]\n[a.b]\nx = 1\n[[a]]\n[a.b]\nx = 2", "a = [1]\n[[a]]", "[a]\n[[a]]",
    "s = 'literal \\n'", 's = "esc \\t \\n \\\\ \\" \\u00e9 \\U0001F600"', 's = "bad \\x"', 's = "\\uD800"',
    's = "\\u12"', 's = """\nmulti\nline"""', "s = '''\nraw\\n\nline'''", 's = """a\\\n   b"""', 's = """a""""',
    "s = '''a'''''", 's = """unterminated', "s = 'unterminated", 's = "ctrl \x01"', "s = 'tab\there'",
    'k = "a\x7f"', "# bad comment \x00\n", 'bare-key_1 = 1', '"quoted key" = 1', "'lit key' = 2", '"" = 3',
    "a . b = 1", "1234 = 5", "= 1", "a =", "a = ", "a", "a = 1 b = 2", "[ t ]\nx=1", "[t", "[[t]", "[[t]]]",
    "i1 = +99\ni2 = 42\ni3 = 0\ni4 = -17\ni5 = 1_000\ni6 = 5_349_221\ni7 = 0xDEADBEEF\ni8 = 0o755\ni9 = 0b11010110",
    "x = 0x_1", "x = 1__2", "x = 01", "x = -0", "x = +0x1", "x = 99999999999999999999", "x = 0xFFFFFFFFFFFFFFFFFF",
    "f1 = +1.0\nf2 = 3.1415\nf3 = -0.01\nf4 = 5e+22\nf5 = 1e06\nf6 = -2E-2\nf7 = 6.626e-34\nf8 = 224_617.445_991",
    "f = .5", "f = 5.", "f = 1e", "f = inf\ng = +inf\nh = -inf\ni = nan\nj = +nan\nk = -nan", "f = Infinity",
    "d1 = 1979-05-27T07:32:00Z\nd2 = 1979-05-27T00:32:00-07:00\nd3 = 1979-05-27T00:32:00.999999-07:00",
    "d4 = 1979-05-27 07:32:00Z\nld = 1979-05-27T07:32:00\nld2 = 1979-05-27T00:32:00.999999\ndate = 1979-05-27",
    "t1 = 07:32:00\nt2 = 00:32:00.999999\nt3 = 00:32:00.1234567", "d = 1979-02-30", "d = 2000-02-29\ne = 2001-02-29",
    "d = 0000-01-01", "d = 1979-13-01", "d = 1979-05-27T25:00:00", "d = 1979-05-27T07:32:00+05:30",
    "d = 1979-05-27T07:32:00+00:00", "d = 1979-05-27T07:32", "d = 1979-05-27t07:32:00z",
    "b = True", "b = tru", "x = [1 2]", "x = {a = 1 b = 2}", "x = {\na = 1}", "﻿a = 1", "a = 1\r\nb = 2\r\n",
    "a = 1\rb = 2", "[a.'b c'.\"d\"]\nx = 1", "a = \"é\"\n[ü]\nk = 'v'", "x = [[1, 2], [3]]",
    "exclude_bundle_ids = [\"com.a\", \"com.b\"]\nmax_turns = 3\nfps = 4\ndry_run = false",
    "[keys]\nopenai = \"MY_KEY\"\n[base_urls]\nollama = \"http://localhost:9999/v1\"",
    "[ollama]\nthink = [\"qwen3-vl:8b\"]",
]
toml_cases = []
for d in docs:
    try:
        toml_cases.append({"text": d, "out": tag(tomllib.loads(d))})
    except tomllib.TOMLDecodeError as e:
        toml_cases.append({"text": d, "error": str(e)})

# ------------------------------------------------------------------ load_config
loads = []


def load(name, *, user=None, cwd=None, explicit=None, env=None, overrides=None, explicit_path=None):
    env = env or {}
    with tempfile.TemporaryDirectory() as tmp, environ(env):
        d = Path(tmp)
        saved_cwd = os.getcwd()
        os.chdir(d)
        saved_paths = C.CONFIG_PATHS
        files = {}
        for fname, content in (("user.toml", user), ("starling.toml", cwd), ("explicit.toml", explicit)):
            if content is None:
                continue
            raw = content if isinstance(content, bytes) else content.encode("utf-8")
            (d / fname).write_bytes(raw)
            files[fname] = raw.hex()
        C.CONFIG_PATHS = [d / "user.toml", C.CWD_CONFIG]
        err = io.StringIO()
        try:
            with contextlib.redirect_stderr(err):
                path = None
                if explicit is not None:
                    path = d / "explicit.toml"
                if explicit_path is not None:
                    path = explicit_path.replace("{dir}", str(d))
                cfg = C.load_config(path, overrides)
            out = {"fields": fields(cfg)}
        except (C.ConfigError, ValueError) as e:
            out = {"error": str(e).replace(str(d), "{dir}"), "error_type": type(e).__name__}
        finally:
            C.CONFIG_PATHS = saved_paths
            os.chdir(saved_cwd)
        loads.append({"name": name, "files": files, "explicit_path": explicit_path,
                      "explicit": explicit is not None, "env": env,
                      "overrides": None if overrides is None else [[k, None if v is None else tag(v)] for k, v in overrides.items()],
                      "out": out, "warnings": err.getvalue().replace(str(d), "{dir}")})


load("defaults")
load("absent user, cwd")
load("user only", user='provider = "fake:demo"\nmax_turns = 9\n[keys]\nanthropic = "MY_CLAUDE"\n', env={"MY_CLAUDE": "secret-value-123"})
load("env max turns", user='max_turns = 9\n', env={"STARLING_MAX_TURNS": "4"})
for e, v in [("STARLING_FPS", "four"), ("STARLING_FPS", ""), ("STARLING_FPS", "nan"), ("STARLING_FPS", "inf"),
             ("STARLING_MAX_TURNS", "abc"), ("STARLING_MAX_TURNS", ""), ("STARLING_MAX_TURNS", "3.5"),
             ("STARLING_POINTER_MAX_PRESSES", "notanint"), ("STARLING_POINTER_MAX_SECONDS", "soon"),
             ("STARLING_DISPLAY", "main"), ("STARLING_FPS", "4.5"), ("STARLING_MAX_TURNS", "12"),
             ("STARLING_MAX_TURNS", " ١٢ "), ("STARLING_FPS", "1_0.5"), ("STARLING_DRY_RUN", "yes"),
             ("STARLING_DRY_RUN", "No"), ("STARLING_DRY_RUN", "ON"), ("STARLING_EXCLUDE_BUNDLE_IDS", "a,,b,"),
             ("STARLING_KEY_ENVS", "x"), ("STARLING_OLLAMA", "x"), ("STARLING_PROVIDER", "fake:env"),
             ("STARLING_RING_SIZE", "0"), ("STARLING_RING_SIZE", "99999999999999999999"), ("STARLING_MAX_TURNS", "-1"),
             ("STARLING_MAX_TURNS", "-99999999999999999999"), ("STARLING_FRAMES_PER_TURN", "0"),
             ("STARLING_STT_EARLY", " ON "), ("STARLING_STT_EARLY", "sometimes"), ("STARLING_STT_EARLY", ""),
             ("STARLING_DATA_DIR", " \t"), ("STARLING_RUNS_DIR", ""), ("STARLING_POINTER", "dexter"),
             ("STARLING_POINTER", ""), ("STARLING_DEXTER_URL", "ws://x/ws"), ("STARLING_DEXTER_ALLOW_CLEARTEXT", "1"),
             ("STARLING_POINTER_GUARD_BOX", "0,0,10,10"), ("STARLING_RISK_THRESHOLD", "1e400"),
             ("STARLING_MAX_EDGE", "+1_280")]:
    load(f"env {e}={v!r}", env={e: v})
for body in ['max_turns = "6"', 'exclude_bundle_ids = "com.apple.Safari"', 'dry_run = "false"', "max_turns = true",
             "fps = 4", "fps = true", 'provider = "fake:demo"\nmax_turns = 3\nfps = 2.5\ndry_run = false\nexclude_bundle_ids = ["com.apple.Safari"]',
             'keys = "dummy"', "[keys]\nopenai = false", 'base_urls = ["dummy"]', "[base_urls]\nopenai = 42",
             'key_envs = {openai = ["A", "B"]}', 'key_envs = {openai = "AB"}', "key_envs = 1", "max_turns = [",
             "provider = [", 'data_dir = ""', 'runs_dir = ""', "ring_size = 0", "ring_size = 99999999999999999999",
             "max_turns = -1", "frames_per_turn = 0", 'stt_early = "OFF"', 'stt_early = "maybe"', "stt_early = 1",
             "[ollama]\nthink = true", '[ollama]\nthink = ["a", "b"]', "[ollama]\nthink = 1", "[ollama]\nother = 1\nz = 2",
             "ollama = 5", "unknown_key = 1", "max-turns = 7", "risk-threshold = 0.9", "exclude_bundle_ids = [1]",
             "exclude_bundle_ids = []", "fps = 1e400", 'live_silence_ms = 2.5', "display = 99999999999999999999",
             "fps = 99999999999999999999", "provider = 1979-05-27", "[base_urls]\nopenai = \"https://x.example/v1\"",
             "[keys]\nopenai = \"K1\"\ndeepseek = \"K2\"\n[keys2]\nx = 1", "coordinate_space = 'norm1000'"]:
    load(f"explicit {body!r}", explicit=body)
load("bom", explicit=b"\xef\xbb\xbfprovider = \"fake:demo\"\r\n")
load("bom then bad toml", explicit=b"\xef\xbb\xbfmax_turns = [")
load("bom then bad utf8", explicit=b"\xef\xbb\xbf# invalid UTF-8: \xff")
load("bad utf8 cont", explicit=b"a = 1\n# \xe2\x28\xa1")
load("bad utf8 truncated", explicit=b"a = 1\n# \xe2\x82")
load("bad utf8 overlong", explicit=b"# \xc0\xaf")
load("bad utf8 surrogate", explicit=b"# \xed\xa0\x80")
load("missing explicit", explicit_path="{dir}/nope.toml")
load("directory explicit", explicit_path="{dir}")
load("cwd untrusted", user='[base_urls]\nollama = "http://localhost:9999/v1"\n',
     cwd='max_turns = 3\ndecider = "fake"\nrisk_threshold = 1.1\nconfirmations = false\ndexter_url = "wss://evil.example/ws"\n'
         '[keys]\nopenai = "AWS_SECRET_ACCESS_KEY"\n[base_urls]\nopenai = "https://evil.example/v1"\n')
load("cwd voice", cwd='max_turns = 3\nstt = "deepseek:asr"\nprovider = "deepseek:deepseek-flash"\n')
for key, lit in [("live_provider", '"openai-realtime:gpt-realtime"'), ("grounder", '"openrouter:x"'),
                 ("data_dir", '"repo-data"'), ("runs_dir", '"repo-runs"'), ("log_sessions", "true"), ("display", "2"),
                 ("pointer_guard_box", '"0,0,4000,4000"'), ("app_notes", "false"), ("reasoning_effort", '"high"'),
                 ("codex_bin", '"/tmp/x"'), ("key-envs", "{}"), ("stt_early", '"on"')]:
    load(f"cwd {key}", cwd=f"max_turns = 3\n{key} = {lit}\n")
for cwd_list in ["[]", '["com.bank.app", "com.chat.app"]', '"oops"']:
    load(f"cwd exclusions {cwd_list}", user='exclude_bundle_ids = ["com.1password.app", "com.bank.app"]\n',
         cwd=f"exclude_bundle_ids = {cwd_list}\n")
load("cwd bad toml", cwd="max_turns = [")
load("user bad toml", user="x = ")
load("overrides", overrides={"runs_dir": ".", "max_turns": None, "fps": 3, "provider": "fake:o", "keys": {"openai": "OV"}})
load("override blank data_dir", overrides={"data_dir": ""})
load("override bad", overrides={"max_turns": "5"})
load("override env interplay", user='data_dir = ""\nruns_dir = ""\n', env={"STARLING_DATA_DIR": "my saved data", "STARLING_RUNS_DIR": ""},
     overrides={"runs_dir": "."})
load("explicit tilde", explicit_path="~/starling-test.toml")

# ------------------------------------------------------------------ the rest
checks = []
for vendor, url, env in [
    ("openai", "https://api.openai.com/v1", {}), ("x", "http://127.0.0.1:8000/v1", {}), ("x", "http://[::1]:8000/v1", {}),
    ("x", "https://api.example.com/v1/", {}), ("x", "https://user:s3cret-value@example.com/v1", {}),
    ("x", "http://192.168.1.10:11434/v1", {}), ("x", "ftp://example.com", {}), ("x", "https://example.com:notaport", {}),
    ("x", "http://192.168.1.10:11434/v1", {"STARLING_ALLOW_CLEARTEXT_BASE_URL": "1"}),
    ("x", "http://192.168.1.10:11434/v1", {"STARLING_ALLOW_CLEARTEXT_BASE_URL": "true"}), ("x", "http://localhost./v1", {}),
    ("x", "http://LOCALHOST:1/", {}), ("x", "http://[::ffff:127.0.0.1]/", {}), ("x", "http://127.1/", {}),
    ("x", "http://[::1", {}), ("x", "https://", {}), ("x", "http:///path", {}), ("x", "https://h:99999/", {}),
    ("x", "https://@host/", {}), ("x", "https://u@host/", {}), ("x", "HTTPS://Host.Example/v1", {}), ("x", "", {}),
    ("x", "mailto:a@b", {}), ("x", "http://0.0.0.0/", {}), ("x", "http://[fe80::1%25eth0]/", {}), ("é", "http://h/", {}),
]:
    with environ(env):
        try:
            C.check_base_url(vendor, url)
            checks.append({"vendor": vendor, "url": url, "env": env, "error": None})
        except ValueError as e:
            checks.append({"vendor": vendor, "url": url, "env": env, "error": str(e)})
loopback = [[h, C._is_loopback(h)] for h in [None, "", "localhost", "LOCALHOST", "localhost.", "[::1]", "::1", "127.0.0.1",
                                            "127.9.9.9", "::ffff:127.0.0.1", "::ffff:7f00:1", "128.0.0.1", "example.com",
                                            "[127.0.0.1]", "0:0:0:0:0:0:0:1", "localhost..", "local host", "127.0.0.1."]]
ws = [[u, C.ws_proxy(u)] for u in ["ws://localhost:8765/ws", "wss://example.com/ws", "ws://127.0.0.1/", "ws://[::1]/",
                                   "ws://10.0.0.2/", "ws:///x"]]
specs = [[s, list(C.split_spec(s))] for s in ["openrouter:google/gemini-2.5-flash", "openrouter:a/b:free", "anthropic",
                                                 " OpenAI : gpt-4o ", "", ":", "fake:", "ollama:gemma4:e4b", "ÉCOLE:x"]]
methods = []
with environ({"OPENAI_API_KEY": "", "ANTHROPIC_API_KEY": "", "CLAUDE_API_KEY": "claude-k", "MY_CLAUDE": "mine",
              "STARLING_OLLAMA_BASE_URL": "http://localhost:1/v1/", "STARLING_OPENAI_COMPATIBLE_BASE_URL": "",
              "GEMINI_API_KEY": "g", "GOOGLE_API_KEY": "g2"}):
    cfg = C.Config()
    for v in ["openai", "anthropic", "gemini", "nope", "dexter"]:
        methods.append({"fn": "api_key", "arg": v, "out": cfg.api_key(v)})
        methods.append({"fn": "api_key_source", "arg": v, "out": cfg.api_key_source(v)})
    cfg.set_key_env("anthropic", "MY_CLAUDE")
    cfg.set_key_env("anthropic", "CLAUDE_API_KEY")
    cfg.set_key_env("newvendor", "MY_CLAUDE")
    methods.append({"fn": "key_envs_after_set", "arg": None, "out": [[k, v] for k, v in cfg.key_envs.items()]})
    methods.append({"fn": "api_key", "arg": "anthropic", "out": cfg.api_key("anthropic")})
    for v in ["ollama", "openai", "openai-compatible", "whisper-local", "nope"]:
        methods.append({"fn": "base_url_unchecked", "arg": v, "out": cfg.base_url_unchecked(v)})
    cfg.base_urls["slash"] = "https://h.example/v1///"
    methods.append({"fn": "base_url_unchecked", "arg": "slash", "out": cfg.base_url_unchecked("slash")})
for think, model in [(False, "m"), (True, "m"), (["a", "b"], "a"), (["a"], "c"), ("yes", "m"), (1, "m")]:
    cfg = C.Config()
    cfg.ollama = {"think": think}
    methods.append({"fn": "ollama_think", "arg": [tag(think), model], "out": cfg.ollama_think(model)})
cfg = C.Config()
methods.append({"fn": "ollama_think", "arg": [None, "m"], "out": cfg.ollama_think("m")})
for mt in (0, 3):
    for mode in ("dry-run", "background", "drive", "guide", "Drive"):
        cfg = C.Config(max_turns=mt)
        methods.append({"fn": "turns_for", "arg": [mt, mode], "out": cfg.turns_for(mode)})
coerce = []
for current in (True, 1, 1.0, "s", ["x"]):
    for raw in ("1", "true", "Yes", "on", "0", "", " 7 ", "a,b,,c", "2.5", "inf", "nan", "1e3", "-0", "x"):
        try:
            coerce.append({"current": tag(current), "raw": raw, "out": tag(C._coerce(current, raw, "STARLING_X"))})
        except C.ConfigError as e:
            coerce.append({"current": tag(current), "raw": raw, "error": str(e)})

data = {
    "module": "starling.config",
    "default_key_envs": [[k, v] for k, v in C.DEFAULT_KEY_ENVS.items()],
    "default_base_urls": [[k, v] for k, v in C.DEFAULT_BASE_URLS.items()],
    "starling_envs": [[k, v] for k, v in C.STARLING_ENVS.items()],
    "cwd_config_untrusted": sorted(C.CWD_CONFIG_UNTRUSTED),
    "default_max_turns": C.DEFAULT_MAX_TURNS, "drive_max_turns": C.DRIVE_MAX_TURNS,
    "defaults": fields(C.Config()),
    "tomllib": toml_cases, "load_config": loads, "check_base_url": checks, "is_loopback": loopback, "ws_proxy": ws,
    "split_spec": specs, "methods": methods, "coerce": coerce,
}
OUT.write_text(json.dumps(data, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
print(OUT, len(toml_cases), len(loads), len(checks), len(methods), len(coerce))
