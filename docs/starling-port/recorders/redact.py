"""Records what starling/redact.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/redact.json. Every case names the environment it runs in
("env": the variables set; nothing else that could hold a key or a proxy is set) and the env var names remembered with
remember_env before it ("remember"). Inputs: every string tests/test_redact.py and tests/test_model_errors.py use, plus
sweeps of token shapes, URLs, ids, unicode, empty and long text.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/redact.py
"""

from __future__ import annotations

import json
import os
from pathlib import Path

from starling import redact as r

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/redact.json"

for k in list(os.environ):
    if k.upper().endswith(("_API_KEY", "_KEY", "_TOKEN", "_SECRET", "_PROXY")) or k == "REQUEST_METHOD":
        del os.environ[k]


def with_env(env, remember, fn):
    saved = dict(os.environ)
    os.environ.update(env)
    r._extra_envs.clear()
    for n in remember:
        r.remember_env(n)
    try:
        return fn()
    finally:
        os.environ.clear()
        os.environ.update(saved)
        r._extra_envs.clear()


OR_KEY = "sk-or-v1-" + "0a" * 16
ODD_KEY = "zz9plural-z-alpha-synthetic-777"
GOOGLE_KEY = "AIza" + "S" * 35
FAKE_PASS = "-".join(["synthetic", "proxy", "pass"])
TOKEN = "abcdef" + "1234567890" + "secret"
JWT = ".".join(["eyJ" + "hbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9", "eyJ" + "zdWIiOiJ0ZXN0LXN1YmplY3QifQ", "dGVzdHNpZ25hdHVyZWR1bW15"])
AT = "@"
FAKE_KEY = "sk-" + "synthetic" + "x" * 20

TEST_ENV = {"OPENROUTER_API_KEY": OR_KEY, "OPENAI_COMPATIBLE_API_KEY": ODD_KEY}

texts = [
    "", " ", "a", "model not found (404), retry later", "Bearer", "Bearer abc", "Bearer abcdef", "bearer abcdefgh",
    f"Invalid API key: {OR_KEY}",
    json.dumps({"error": {"message": f"Invalid API key: {OR_KEY}", "code": 401}, "user_id": "u_123"}),
    f"502 Bad Gateway\nGET /v1/chat?key={GOOGLE_KEY}&alt=sse\nAuthorization: Bearer {OR_KEY}\nx-api-key: {ODD_KEY}\n",
    f"bad token {ODD_KEY}", "x" * 380 + OR_KEY, f"upstream said {OR_KEY}",
    json.dumps({"api_key": "ab" * 6, "note": "plain-value-without-shape-42 " + "sk-ant-api03-" + "a" * 8}),
    f"token rejected: {JWT} retry later",
    f"InvalidProxy: socks5h://user:ab/{FAKE_PASS}@127.0.0.1:9",
    f"cannot connect to http://u:p@ss/{FAKE_PASS}@proxy.example:3128 now",
    "https://api.example/v1/models is fine",
    "x" * r.MAX_SCAN + "tail", "é" * (r.MAX_SCAN + 5) + "sk-abcdefghijkl",
    "GET https://h.example/v1?api_key=abc123&x=1", "url?token=zzz; next", "&access-token=Q1w2E3r4",
    "&ACCESS_TOKEN=x", "?sig=abc%2Fdef&se=2025", "X-Amz-Signature=deadbeef01&X-Amz-Credential=AKIA/2024",
    "x-goog-signature=abcdef12", "x-goog-api-key: AIzaShortish", "api-key: 123456", "api_key=12345", "apikey: 1234567",
    '"api_key": "abcdef"', '"access_token":"tok123456"', "Authorization: Bearer sk-abc", "authorization=Basic dXNlcjpwYXNz",
    "Authorization: Token abcdef123456", "Authorization: ApiKey abcdefghijkl", "Authorization: API-Key abcdefghijkl",
    "Authorization: OAuth abcdefghijkl", "Authorization: Digest username=bob", "Authorization: Negotiate YIIabcdef",
    "Authorization: Hawk id=abc", "Authorization: Mutual abcdefgh", "Authorization: HOBA abcdefgh",
    "Authorization: MAC abcdefgh", "Authorization: HMAC abcdefgh", "Authorization: AWS4-HMAC-SHA256 Credential=AKIA/x, Signature=abcdef0123",
    "Authorization: SCRAM-SHA-256 abcdefgh", "Authorization: SCRAM-SHA-1 abcdefgh", "authorization: CustomScheme tok3nvalue",
    "AUTHORIZATION: x y", '"authorization": "Bearer abcdefghij"', "Authorization:Bearer\tabcdefgh",
    "Signature=abcdef012345", "AccountKey=abc/def+ghi==;EndpointSuffix=core", "SharedAccessKey=Zm9vYmFyYmF6cXV4;",
    "SharedAccessSignature=sv=2020&sig=abc", "sk-short", "sk-12345678", "sk-ant-api03-" + "Z" * 20, "xoxb-12345678-abc",
    "xoxp-1234", "vck_" + "a" * 16, "vck_" + "a" * 15, "AIza" + "1" * 30, "AIza" + "1" * 29, "eyJabcdefgh.abcd.abcd",
    "eyJabcdefg.abc.abcd", "prefix-sk-abcdefghij", "_sk-abcdefghij", "ésk-abcdefghij", "1sk-abcdefghij",
    "Bearer\u00a0abcdefgh", "Bearer\u2003abcdefgh", "Bearer\x1cabcdefgh", "Bearer\u200babcdefgh",
    "http://a/", "://", "a@", "http://u:p@h/", "ftp://x:y@z", "see https://user:pass@host.example/path?q=1",
    "two://a@b and three://c:d@e", "mailto:someone@example.com", "x://@", "https://@host",
    "Authorization: Bearer " + "é" * 10, "authorıation: Bearer abcdefgh", "AUTHORİZATION: secret-value-1",
    "café sk-" + "ü" * 10, "日本語のテキスト Bearer abc123def", "Key=abc ?KEY=abc ;key=abc",
    "line1\nAuthorization: whatever goes here\nline3", "Authorization: 'quoted'", "authorization  =  \"abcdefgh\"",
]

extras = [
    ("a " + "secret1234567890" + " b", ["secret123", "secret1234567890"]),
    ("short pw abc", ["abc"]),
    ("value é-sécrét-ünïcode here", ["é-sécrét-ünïcode"]),
    ("", ["anything-long"]),
    ("repeat repeat-secret-1 repeat-secret-1", ["repeat-secret-1", ""]),
]

proxy_envs = [
    {"SOCKS_PROXY": "socks5://user:" + "synthetic%2Fproxy-pass" + "@127.0.0.1:9"},
    {"http_proxy": "http://a:b-password-1@proxy:8080", "HTTP_PROXY": "http://c:other-password-2@proxy:8080"},
    {"HTTPS_PROXY": "user:pw-no-scheme-123@proxy.example:3128"},
    {"https_proxy": "", "HTTPS_PROXY": "http://u:upper-only-pass@p"},
    {"ALL_PROXY": "http://[::1:bad@x", "NO_PROXY": "localhost,127.0.0.1"},
    {"HTTP_PROXY": "http://u:cgi-password-9@p", "REQUEST_METHOD": "GET"},
    {"Http_Proxy": "http://u:mixed-case-pass@p"},
]
proxy_texts = ["auth failed: synthetic/proxy-pass and synthetic%2Fproxy-pass", "b-password-1 other-password-2",
               "pw-no-scheme-123", "upper-only-pass", "cgi-password-9", "mixed-case-pass", "nothing here"]

cases = []


def add(fn, args, env=None, remember=()):
    env = env or {}
    if fn == "redact":
        out = with_env(env, remember, lambda: r.redact(*args))
    elif fn == "scrub_long_tokens":
        out = with_env(env, remember, lambda: r.scrub_long_tokens(*args))
    elif fn == "redact_provider_text":
        out = with_env(env, remember, lambda: r.redact_provider_text(*args))
    elif fn == "configured_secrets":
        out = with_env(env, remember, r.configured_secrets)
    elif fn == "proxy_passwords":
        out = with_env(env, remember, r.proxy_passwords)
    cases.append({"fn": fn, "args": list(args), "env": env, "remember": list(remember), "out": out})


for t in texts:
    add("redact", [t, []])
    add("redact", [t, []], TEST_ENV)
for t, ex in extras:
    add("redact", [t, ex])
for e in proxy_envs:
    add("proxy_passwords", [], e)
    for t in proxy_texts:
        add("redact", [t, []], e)
add("redact", ["value plain-value-without-shape-42 here", []], {"MY_CLAUDE": "plain-value-without-shape-42"}, ["MY_CLAUDE"])
add("redact", ["value plain-value-without-shape-42 here", []], {"MY_CLAUDE": "plain-value-without-shape-42"})
add("redact", ["x tok-from-token-env-1 y", []], {"SOME_TOKEN": "tok-from-token-env-1"})
add("redact", ["x short y", []], {"SOME_SECRET": "short"})
add("redact", ["x lowercase-suffix-val y", []], {"some_secret": "lowercase-suffix-val"})
add("redact", ["x mixed-suffix-value y", []], {"my_Api_Key": "mixed-suffix-value"})
add("configured_secrets", [], {"OPENAI_API_KEY": "sk-aaaaaaaaaa", "A_TOKEN": "bbbbbbbbbbbbbbbbbb", "B_SECRET": "tiny",
                               "MY_CLAUDE": "remembered-value-1"}, ["MY_CLAUDE"])

keyish = [
    "", "abc", "model gpt-4o-mini-2024-07-18 failed", "uuid 123e4567-e89b-12d3-a456-426614174000",
    "gsk_ab12****************wxyz", "****", "key ****abcd", "req_0123456789abcdefABCDEF", "gen-1234567890-abcdefghijKLMN",
    "request id: 8f1a2b3c4d5e6f708f1a2b3c4d5e6f70", "cf-ray 8f1a2b3c4d5e6f70-CDG", "trace_id=4bf92f3577b34da6a3ce929d0e0e4736",
    "Trace is 4bf92f3577b34da6a3ce929d0e0e4736", "correlation-id \"4bf92f3577b34da6a3ce929d0e0e4736\"",
    "token abcdefghijklmnop1234 here", "key=Ab3dEf7hIj9kLm1nOp5q", "AccountKey abc/def+ghi1J2k3L4m5N6o7P8q9R0s==",
    "path /v1beta/models/gemini-2.0-flash-exp:generateContent", "aws wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
    "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "a1a1a1a1a1a1a1a1a1a1", "abcdefghij0123456789", "ABCDEFGHIJ0123456789",
    "12345678901234567890", "x" * 70000, "é" * 10 + "abcdefghij0123456789", "1234-5678-9012-3456",
    "prefix_ab12cd34ef56gh78ij90_suffix", "a+b/c=d+e/f=g+h/i=j", "Zm9vYmFyYmF6cXV4cXV1eA==", "dGVzdHNpZ25hdHVyZWR1bW15",
    "...request id: 'abcdefghij0123456789'", "request-id is (abcdefghij0123456789)", "the trace: abcdefghij0123456789",
    "trace id\n abcdefghij0123456789", "TRACEID abcdefghij0123456789", "sk-proj-AbCdEf123456GhIjKl7890",
]
for t in keyish:
    add("scrub_long_tokens", [t])
for t in keyish[:20] + texts[:30]:
    add("redact_provider_text", [t, []], TEST_ENV)

# error_text: an exception named `name` whose str() is `detail`, with an httpx-style request when `host` is set.
errors = [
    ("ConnectError", "All connection attempts failed", "api.example.com"),
    ("ReadTimeout", "", "api.example.com"),
    ("RuntimeError", "failed for url 'https://user:pw" + AT + "api.example.com/v1/x?key=abc'\nmore", None),
    ("ProviderError", "HTTP 500 from api.example.com", None),
    ("ProviderError", "", None),
    ("RuntimeError", "401 " + "x" * 280 + FAKE_KEY, None),
    ("ConnectError", f"refused, key {FAKE_KEY}", "llm.example"),
    ("JSONDecodeError", "Expecting value: line 1 column 1 (char 0)", None),
    ("ValueError", "  spaced\n\tout  ", None),
    ("RuntimeError", "see https://h.example:8443/v1(retry 2) now", None),
    ("RuntimeError", "(see https://h/x)", None),
    ("RuntimeError", "at https://h:8443(proxy) there", None),
    ("RuntimeError", "go https://h/a(b)c.", None),
    ("RuntimeError", "go https://h/a)(b and https://k/z?x=1#f, done", None),
    ("RuntimeError", "bad https://[::1/x and https://h:99999/ and https://h:abc/", None),
    ("RuntimeError", "plain http://h and https://h/ and https://h/? and https://h/#", None),
    ("RuntimeError", "nohost file:///etc/passwd and x://", None),
    ("RuntimeError", "user url https://u:p@host.example/path", None),
    ("RuntimeError", "host in text api.example.com already", "api.example.com"),
    ("RuntimeError", "é" * 400, None),
    ("OSError", "[Errno 61] Connection refused", "localhost"),
    ("KeyError", "'choices'", None),
    ("RuntimeError", "two https://a.example/x)https://b.example/y", None),
    ("RuntimeError", "https://h:0/x and https://h:/x and HTTPS://UPPER.Example/P", None),
]
error_cases = []
for name, detail, host in errors:
    for limit in (300, 40):
        cls = type(name, (Exception,), {})
        exc = cls(detail)
        if host is not None:
            exc.request = type("Req", (), {"url": type("U", (), {"host": host})()})()
        out = with_env(TEST_ENV | {"OPENAI_API_KEY": FAKE_KEY}, (), lambda: r.error_text(exc, limit))
        error_cases.append({"name": name, "detail": detail, "host": host, "limit": limit,
                            "env": TEST_ENV | {"OPENAI_API_KEY": FAKE_KEY}, "out": out})

OUT.parent.mkdir(parents=True, exist_ok=True)
OUT.write_text(json.dumps({"module": "starling.redact", "mark": r.MARK, "max_scan": r.MAX_SCAN, "cases": cases,
                           "error_text": error_cases}, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
print(OUT, len(cases), len(error_cases))
