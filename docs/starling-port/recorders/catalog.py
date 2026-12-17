"""Records what starling/catalog.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/catalog.json: parse over OpenRouter and Vercel answers (odd
and malformed entries; the models, or the error's type and text), tested_ids over metadata files, _valid_cached_model
and _read_cache over cache texts, Catalog.date and filtered, the cache file _write_cache writes, and load scenarios
on httpx.MockTransport (cache fresh, stale, missing or broken; answers 200, 404, 503, not JSON, too big, a network
error; refresh) with the catalog it returns (or the error) and the cache file after.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/catalog.py
"""

from __future__ import annotations

import dataclasses
import json
import os
import tempfile
from pathlib import Path

for k in list(os.environ):
    if k.startswith("STARLING_"):
        del os.environ[k]

import httpx  # noqa: E402

from starling import catalog as c  # noqa: E402
from starling.config import Config  # noqa: E402

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/catalog.json"


def models_out(ms):
    return [dataclasses.asdict(m) for m in ms]


OR = [
    {"id": "a/vision-tools", "name": "Vision Tools", "architecture": {"input_modalities": ["text", "image"],
     "output_modalities": ["text"]}, "supported_parameters": ["tools", "temperature"], "context_length": 128000},
    {"id": "b/text-only", "architecture": {"input_modalities": ["text"]}, "context_length": "4096"},
    {"id": "c/image-out", "architecture": {"output_modalities": ["image"]}},
    {"id": "d/no-arch", "name": "", "supported_parameters": None},
    {"id": "", "name": "empty id"}, {"name": "no id"}, "not a dict", None, 7,
    {"id": 42, "name": 3.5, "context_length": 1.9},
    {"id": "e/bad-context", "context_length": "12.5"},
    {"id": "f/list-context", "context_length": [1]},
    {"id": "g/string-mods", "architecture": {"input_modalities": "text+image", "output_modalities": "text"}},
    {"id": "h/null-arch", "architecture": None, "supported_parameters": "tools,json"},
    {"id": "i/bool-ctx", "context_length": True},
    {"id": "a/vision-tools", "name": "Duplicate"},
    {"id": "Z/upper", "name": None, "context_length": 0},
    {"id": "é/unicode", "architecture": {"input_modalities": {"image": 1}}},
    {"id": True},
    {"id": "j/int-outputs", "architecture": {"output_modalities": 5}},
    {"id": "k/neg", "context_length": -5},
]
VERCEL = [
    {"id": "v/lang", "type": "language", "tags": ["vision", "tool-use"], "context_window": 200000},
    {"id": "v/embed", "type": "embedding"},
    {"id": "v/no-type", "modalities": {"input": ["text", "image"], "output": ["text"]}, "supported_parameters": ["tools"]},
    {"id": "v/null-type", "type": None},
    {"id": "v/image-out", "modalities": {"output": ["image"]}},
    {"id": "v/tags-string", "tags": "vision"},
    {"id": "v/bad-mods", "modalities": ["text"]},
    {"id": "v/ctx", "context_window": "8192", "name": "Ctx"},
    {"id": "v/bad-ctx", "context_window": "x"},
    {"id": "v/tag-int", "tags": 5},
    {"id": "v/tag-int-vision", "tags": 5, "modalities": {"input": ["image"]}},
]
bodies = [
    ("openrouter", {"data": OR}), ("vercel", {"data": VERCEL}), ("openrouter", {"data": []}), ("openrouter", {}),
    ("openrouter", {"data": {"id": "x"}}), ("openrouter", []), ("openrouter", None), ("vercel", {"data": "x"}),
    ("openrouter", {"data": [{"id": "bad", "architecture": ["list"]}]}),
    ("openrouter", {"data": [{"id": "bad", "architecture": "str"}]}),
    ("vercel", {"data": [{"id": "bad", "modalities": "str"}]}),
]
parses = []
for vendor, body in bodies:
    try:
        parses.append({"vendor": vendor, "body": body, "models": models_out(c.parse(vendor, body))})
    except c.CatalogError as e:
        parses.append({"vendor": vendor, "body": body, "error": str(e), "error_type": "CatalogError"})
    except Exception as e:  # noqa: BLE001
        parses.append({"vendor": vendor, "body": body, "error": str(e), "error_type": type(e).__name__})

tested = []
with tempfile.TemporaryDirectory() as d:
    for i, text in enumerate([json.dumps({"models": {"openrouter": ["a/vision-tools", 123, "x"], "vercel": []}}),
                              json.dumps({"models": ["example/model"]}), json.dumps([1]), "not json", "",
                              json.dumps({"models": {"openrouter": "a/vision-tools"}}), None]):
        p = Path(d) / f"t{i}.json"
        if text is not None:
            p.write_text(text, encoding="utf-8")
        for vendor in ("openrouter", "vercel"):
            tested.append({"text": text, "vendor": vendor, "out": sorted(c.tested_ids(vendor, p))})
builtin = {v: sorted(c.tested_ids(v)) for v in ("openrouter", "vercel", "nope")}

MODEL = {"id": "saved", "name": "Saved", "vision": True, "tools": True, "context": 4096}
rows = [MODEL, {**MODEL, "id": ["bad"]}, {**MODEL, "id": "  "}, {**MODEL, "name": None}, {**MODEL, "vision": "false"},
        {**MODEL, "tools": 1}, {**MODEL, "context": True}, {**MODEL, "context": -1}, {**MODEL, "context": 1.0},
        {**MODEL, "context": 0}, {**MODEL, "extra": 1}, {k: v for k, v in MODEL.items() if k != "name"}, [], "x", None]
valid = [{"row": r, "out": c._valid_cached_model(r)} for r in rows]
cache_texts = [json.dumps({"fetched_at": 100, "models": [MODEL]}), json.dumps({"fetched_at": "100.5", "models": []}),
               json.dumps({"fetched_at": True, "models": []}), json.dumps({"fetched_at": None, "models": []}),
               json.dumps({"models": []}), json.dumps({"fetched_at": 1}), json.dumps({"fetched_at": 1, "models": {}}),
               json.dumps([1]), "not json", "", json.dumps({"fetched_at": 1e300, "models": [MODEL, MODEL]}),
               json.dumps({"fetched_at": "inf", "models": []}), json.dumps({"fetched_at": [1], "models": []})]
reads = []
with tempfile.TemporaryDirectory() as d:
    for i, text in enumerate(cache_texts):
        p = Path(d) / f"c{i}.json"
        p.write_text(text)
        r = c._read_cache(p)
        # A time JSON has no number for (inf) is written as its repr.
        at = None if r is None else (r[0] if r[0] == r[0] and abs(r[0]) != float("inf") else repr(r[0]))
        reads.append({"text": text, "out": None if r is None else [at, models_out(r[1])]})

dates = [[t, c.Catalog("x", [], t, "s").date] for t in (0, 1.9, 59.999, 86399.5, 951782400, 1735689599.99, 1766000000,
                                                        -1, -86400.5, 4102444800, 1e9)]

ms = c.parse("openrouter", {"data": OR})
cache_files = []
with tempfile.TemporaryDirectory() as d:
    for t, models in [(101.0, ms), (1766000000.123, ms[:1]), (5.0, []), (7.5, [c.Model("é😀", "n\"q", False, True, 3)])]:
        p = Path(d) / "cache.json"
        c._write_cache(p, t, models)
        cache_files.append({"fetched_at": t, "models": models_out(models), "text": p.read_text(encoding="utf-8")})

filtered = []
cat = c.Catalog("openrouter", ms, 0, "network")
for vision in (False, True):
    for tools in (False, True):
        filtered.append({"vision": vision, "tools": tools, "ids": [m.id for m in cat.filtered(vision=vision, tools=tools)]})
to_json = c.to_json(cat, cat.filtered(vision=True))

GOOD = {"data": [{"id": "fresh", "architecture": {"input_modalities": ["image"]}, "supported_parameters": ["tools"]}]}
responses = {
    "ok": lambda r: httpx.Response(200, json=GOOD),
    "404": lambda r: httpx.Response(404, text="nope"),
    "503": lambda r: httpx.Response(503),
    "not json": lambda r: httpx.Response(200, text="<html>"),
    "no list": lambda r: httpx.Response(200, json={"error": "x"}),
    "too big": lambda r: httpx.Response(200, content=b" " * (c.MAX_BYTES + 1)),
    "connect error": "ConnectError",
    "read timeout": "ReadTimeout",
}
caches = {"none": None, "fresh": json.dumps({"fetched_at": 1000.0, "models": [MODEL]}),
          "broken": json.dumps({"fetched_at": 1000.0, "models": [{**MODEL, "vision": "x"}]}),
          "empty": json.dumps({"fetched_at": 1000.0, "models": []})}
loads = []
for cache_name, cache in caches.items():
    for resp_name, resp in responses.items():
        for now, refresh in ((1001.0, False), (1000.0 + c.TTL_S, False), (999.0, False), (1001.0, True)):
            with tempfile.TemporaryDirectory() as d:
                cfg = Config(data_dir=d)
                path = c.cache_path(cfg, "openrouter")
                if cache is not None:
                    path.parent.mkdir(parents=True)
                    path.write_text(cache)
                calls = []

                def handler(request, resp=resp):
                    calls.append([str(request.url), request.headers.get("user-agent"), request.headers.get("accept")])
                    if isinstance(resp, str):
                        raise getattr(httpx, resp)("boom", request=request)
                    return resp(request)

                try:
                    got = c.load("openrouter", cfg, refresh=refresh, now=lambda now=now: now,
                                 transport=httpx.MockTransport(handler))
                    out = {"source": got.source, "fetched_at": got.fetched_at, "models": models_out(got.models)}
                except c.CatalogError as e:
                    out = {"error": str(e)}
                after = path.read_text() if path.exists() else None
                loads.append({"cache": cache_name, "response": resp_name, "now": now, "refresh": refresh,
                              "calls": calls, "out": out, "cache_after": after})

urls = []
for vendor in ("openrouter", "vercel", "openai", "x"):
    try:
        urls.append({"vendor": vendor, "out": c.catalog_url(vendor, Config())})
    except (c.CatalogError, ValueError) as e:
        urls.append({"vendor": vendor, "error": str(e)})

OUT.write_text(json.dumps({"module": "starling.catalog", "vendors": list(c.CATALOG_VENDORS), "ttl_s": c.TTL_S,
                           "user_agent": c.USER_AGENT, "max_bytes": c.MAX_BYTES, "parse": parses, "tested": tested,
                           "tested_builtin": builtin, "valid_cached_model": valid, "read_cache": reads,
                           "dates": dates, "cache_files": cache_files, "filtered": filtered, "to_json": to_json,
                           "load": loads, "catalog_url": urls}, ensure_ascii=False, indent=1, allow_nan=False) + "\n", encoding="utf-8")
print(OUT, len(parses), len(loads))
