"""Records starling/audio/stt.py for the Rust and Swift ports: language codes, the error texts, pcm_to_wav,
loopback_url, FakeSTT, make_stt, probe_local, and every HTTP engine (OpenAI-compatible, Gemini, the loopback Whisper
server, DeepSeek) against a mock transport: the request it sends and what it makes of each response.

Run with the venv Python, isolated, from outside the checkout:
  .../starling-src/venv/bin/python -I docs/starling-port/recorders/audio_stt.py
Writes tests/fixtures/audio_stt.json. Multipart bodies are recorded as their parts (name, filename, content type, and
the value or the file's size and hash), since httpx picks a random boundary.
"""

import asyncio
import base64
import importlib.util
import json
import re
from pathlib import Path

import httpx

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("audio_pcm", HERE / "audio_pcm.py")
P = importlib.util.module_from_spec(spec)
spec.loader.exec_module(P)

from starling.audio import stt as S  # noqa: E402
from starling.config import Config  # noqa: E402

OUT = HERE.parents[2] / "shell/starling/clients/brain/agent/tests/fixtures"


def err(exc):
    return {"error": [type(exc).__name__, str(exc)]}


def parts(req):
    ctype = req.headers.get("content-type", "")
    m = re.search(r"boundary=([^;]+)", ctype)
    if not m:
        return None
    body, b = req.content, m.group(1).encode()
    out = []
    for raw in body.split(b"--" + b)[1:]:
        if raw.startswith(b"--"):
            break
        head, _, value = raw[2:].partition(b"\r\n\r\n")
        value = value[:-2]
        h = head.decode()
        name = re.search(r'name="([^"]*)"', h).group(1)
        fn = re.search(r'filename="([^"]*)"', h)
        ct = re.search(r"Content-Type: (.*)", h)
        if fn:
            out.append([name, fn.group(1), ct.group(1).strip() if ct else None, len(value), P.fnv(value)])
        else:
            out.append([name, value.decode()])
    return out


def describe(req):
    keep = ("authorization", "x-goog-api-key", "content-type")
    hdrs = {k: (v if k != "content-type" else v.split(";")[0]) for k, v in req.headers.items() if k in keep}
    d = {"method": req.method, "url": str(req.url), "headers": hdrs}
    p = parts(req)
    if p is not None:
        d["parts"] = p
    elif req.content:
        body = json.loads(req.content)
        for c in body.get("contents", []):
            for part in c.get("parts", []):
                if "inline_data" in part:
                    data = base64.b64decode(part["inline_data"]["data"])
                    part["inline_data"]["data"] = [len(data), P.fnv(data)]
        d["json"] = body
    return d


EXC = {"connect": httpx.ConnectError, "read_timeout": httpx.ReadTimeout, "connect_timeout": httpx.ConnectTimeout,
       "protocol": httpx.RemoteProtocolError}


def responder(resp, seen):
    def handler(req):
        seen.append(describe(req))
        if isinstance(resp, str):
            raise EXC[resp]("boom", request=req)
        status, body, headers = resp
        return httpx.Response(status, content=body.encode() if isinstance(body, str) else body, headers=headers or {})
    return handler


def run_engine(engine, pcm, rate, resp):
    seen = []
    transport = httpx.MockTransport(responder(resp, seen))
    S.client = lambda base: httpx.AsyncClient(transport=transport)
    S.LocalWhisper._client = lambda self: httpx.AsyncClient(transport=transport, follow_redirects=False)

    async def go():
        return await engine.transcribe(pcm, rate)
    try:
        out = {"text": asyncio.run(go())}
    except Exception as exc:  # noqa: BLE001
        out = err(exc)
    out["requests"] = seen
    if hasattr(engine, "last_request"):
        out["last_request"] = engine.last_request
    return out


def main():
    langs = []
    for v in [None, "", "auto", "detect", " ES ", "es", "pt-BR", "pt_BR", "zh-Hans-CN", "xx-yy", "abcd", "1a", "é",
              "EN", "es-", "-es", "fil", "İt", "KO", "AUTO", " auto\n", "e", "en_US.UTF-8", "ar", "hi"]:
        try:
            langs.append([v, S.normalize_language(v), S.language_name(v), None])
        except ValueError as exc:
            langs.append([v, None, None, str(exc)])
    missing = [[n, str(S.MissingSTTKey(n)), S.MissingSTTKey(n).vendor_label]
               for n in ["openai:gpt-4o-mini-transcribe", "groq:whisper-large-v3", "deepseek:asr", "gemini:x", "x",
                         "OpenAI:y", ""]]
    too_long = [[lbl, s, lim, str(S.AudioTooLong(lbl, s, lim))]
                for lbl, s, lim in [("DeepSeek", 121.0, 120.0), ("DeepSeek", 120.0000001, 120.0), ("X", 0.5, 0.5),
                                    ("X", 3.2, 2.5), ("X", 10.0, 1.5), ("X", 1e6 + 0.1, 119.5)]]
    seconds = [[n, r, S.pcm_seconds(b"\x00" * n, r)] for n, r in [(0, 16000), (32000, 16000), (1, 16000), (48001, 24000),
                                                                (10, 0), (10, -5), (7, 3)]]
    wavs = []
    for pcm, rate in [(b"", 16000), (P.lcg(1, 100, 9000), 16000), (b"\x01\x02\x03", 24000), (b"\x05" * 7, 8000),
                      (P.lcg(2, 10, 9), 44100), (b"ab", 0), (b"ab", -1), (b"ab", 2 ** 31)]:
        try:
            w = S.pcm_to_wav(pcm, rate)
            wavs.append([P.b64(pcm), rate, {"len": len(w), "hash": P.fnv(w)}])
        except Exception as exc:  # noqa: BLE001
            wavs.append([P.b64(pcm), rate, err(exc)])
    loops = []
    for u in ["http://127.0.0.1:8178/v1", "http://127.0.0.1:8178/v1/", "HTTP://127.0.0.1:8178/V1", "https://127.0.0.1/",
              "http://[::1]:9000/v1", "http://127.1.2.3:80/v1", "http://localhost:8178/v1", "http://10.0.0.1/v1",
              "ftp://127.0.0.1/v1", "http://user:pw@127.0.0.1/v1", "http://user@127.0.0.1/v1", "127.0.0.1:8178",
              "http:///v1", "", "http://[::1", "http://127.0.0.1:99999/v1", "http://127.0.0.1:8178/v1?x=1#f",
              "http://0x7f.0.0.1/v1", "http://[::ffff:127.0.0.1]/v1", "http://127.0.0.1:8178//", "http://127.0.0.1:0",
              "http://127.000.000.001/v1", "http://[::2]/v1", "http://127.0.0.1:8178/a b"]:
        try:
            loops.append([u, S.loopback_url(u), None])
        except S.LocalURLError as exc:
            loops.append([u, None, str(exc)])
    fakes = []
    for text, n, rate in [("search for jev", 32000, 16000), ("a b c d", 0, 16000), ("", 100, 16000),
                          ("  one  two\tthree ", 64000, 16000), ("x", 1, 1), ("a b", 3, 2)]:
        f = S.FakeSTT(text)
        out = asyncio.run(f.transcribe(b"\x00" * n, rate))
        fakes.append([text, n, rate, out, f.calls])
    makes = []
    for sp, lang in [("fake:hello there", ""), ("whisper-local", "es"), ("whisper-local:Systran/faster-whisper-small", ""),
                     ("openai:gpt-4o-mini-transcribe", "pt-BR"), ("groq:whisper-large-v3", ""),
                     ("openai-compatible:whisper-1", "fr"), ("deepseek:asr", ""), ("gemini:gemini-2.5-flash", "de"),
                     ("gemini:models/gemini-x", ""), ("gemini:", ""), ("parakeet:v3", "es"), ("nope:x", ""),
                     ("OPENAI:x", ""), ("whisper:small", "")]:
        cfg = Config(stt=sp, stt_language=lang)
        try:
            e = S.make_stt(sp, cfg)
            d = {"type": type(e).__name__, "name": e.name}
            for k in ("model", "base_url", "language", "vendor", "language_hint", "text"):
                if hasattr(e, k):
                    d[k] = getattr(e, k)
            if hasattr(e, "key_missing"):
                d["key_missing"] = e.key_missing
            d["missing_key"] = S.missing_key(e)
            makes.append([sp, lang, d])
        except Exception as exc:  # noqa: BLE001
            makes.append([sp, lang, err(exc)])
    pcm = P.lcg(7, 4000, 12000)
    ok = (200, '{"text": " hello world "}', None)
    responses = [ok, (200, '{"text": null}', None), (200, "{}", None), (200, "not json", None), (200, "[1]", None),
                 (200, '{"text": 5}', None), (401, '{"error": {"message": "Incorrect API key provided: sk-secret-123456789012345678901234"}}', None),
                 (503, "upstream exploded", None), (302, "", {"location": "http://evil/"}), (301, "", None),
                 "connect", "read_timeout", "protocol"]
    engines = []
    for kind, args in [("openai", ("gpt-4o-mini-transcribe", "sk-test", "https://api.openai.com/v1", "openai", "es")),
                       ("openai", ("whisper-1", None, "http://127.0.0.1:8000/v1", "openai-compatible", "")),
                       ("openai", ("whisper-1", None, "https://api.groq.com/openai/v1", "groq", "")),
                       ("local", ("whisper-1", "http://127.0.0.1:8178/v1", "fr")),
                       ("deepseek", ("sk-ds", "https://api.deepseek.com")), ("deepseek", (None, "https://api.deepseek.com")),
                       ("gemini", ("gemini-2.5-flash", "gk", "https://generativelanguage.googleapis.com/v1beta", "ar")),
                       ("gemini", ("", None, "https://g/v1beta", ""))]:
        for resp in responses:
            make = {"openai": S.OpenAITranscription, "local": S.LocalWhisper, "deepseek": S.DeepSeekTranscription,
                    "gemini": S.GeminiTranscription}[kind]
            e = make(*args)
            rate = 24000 if kind == "local" else 16000
            engines.append([kind, list(args), rate, P.b64(pcm), resp if isinstance(resp, str) else list(resp),
                            run_engine(e, pcm, rate, resp)])
    gem_bodies = ['{"candidates": [{"content": {"parts": [{"text": " a"}, {"text": "b ", "thought": true}, {"text": "c "}]}}]}',
                  '{"candidates": []}', '{}', '{"candidates": [{"content": {}}]}',
                  '{"candidates": [{"content": {"parts": [{"text": ""}, {"inline": 1}]}}, {"content": {"parts": [{"text": "x"}]}}]}']
    for body in gem_bodies:
        e = S.GeminiTranscription("m", "k", "https://g/v1beta", "")
        engines.append(["gemini", ["m", "k", "https://g/v1beta", ""], 16000, P.b64(pcm), [200, body, None],
                        run_engine(e, pcm, 16000, (200, body, None))])
    long_pcm = b"\x00" * (2 * 16000 * 121)
    e = S.DeepSeekTranscription("k", "https://d")
    engines.append(["deepseek", ["k", "https://d"], 16000, None, list(ok), run_engine(e, long_pcm, 16000, ok)])
    probes = []
    for base, resps in [("http://127.0.0.1:8178/v1", [(200, "{}", None)]),
                        ("http://127.0.0.1:8178/v1", [(404, "", None), (200, "", None)]),
                        ("http://127.0.0.1:8178/v1", [(404, "", None), (500, "", None)]),
                        ("http://127.0.0.1:8178/v1", [(302, "", {"location": "http://x"})]),
                        ("http://127.0.0.1:8178/v1", [(302, "", None), (200, "", None)]),
                        ("http://127.0.0.1:8178/v1", ["connect"]), ("http://localhost:8178/v1", []),
                        ("http://[::1]:9/v1?q=1", [(404, "", None), (404, "", None)])]:
        seen, it = [], iter(resps)

        def handler(req, seen=seen, it=it):
            seen.append(str(req.url))
            r = next(it)
            if isinstance(r, str):
                raise EXC[r]("boom", request=req)
            return httpx.Response(r[0], content=r[1].encode(), headers=r[2] or {})
        transport = httpx.MockTransport(handler)
        orig = httpx.AsyncClient

        class Fake(orig):
            def __init__(self, **kw):
                kw.pop("trust_env", None)
                super().__init__(transport=transport, **kw)
        S.httpx.AsyncClient = Fake
        try:
            out = asyncio.run(S.probe_local(base))
        finally:
            S.httpx.AsyncClient = orig
        probes.append([base, [r if isinstance(r, str) else list(r) for r in resps], out, seen])
    fixture = {"languages": langs, "missing": missing, "too_long": too_long, "seconds": seconds, "wavs": wavs,
               "loopback": loops, "fake": fakes, "make": makes, "engines": engines, "probes": probes,
               "LANGUAGES": S.LANGUAGES, "VENDOR_LABELS": S.VENDOR_LABELS, "LOCAL_RATE": S.LOCAL_RATE,
               "LOCAL_DEFAULT_MODEL": S.LOCAL_DEFAULT_MODEL, "gemini_prompt": S.GeminiTranscription._PROMPT}
    text = json.dumps(fixture, ensure_ascii=False, separators=(",", ":"))
    (OUT / "audio_stt.json").write_text(text, encoding="utf-8")
    print("audio_stt.json", len(text.encode()), "bytes,", len(engines), "engine cases,", len(loops), "urls")
    for row in loops:
        print("  ", row)
    for row in makes:
        print("  ", row[0], row[2])


if __name__ == "__main__":
    main()
