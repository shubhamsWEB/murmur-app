"""Records Python 3.13's own text, number, JSON, URL and IP rules that StarlingBrain's Swift helpers (STPy in
Sources/StarlingBrain/PyCompat.swift) reproduce for the port of Starling (MIT): str methods by code point, repr, float
formatting and rounding, int() and float() of text, json.loads (with its error messages) and json.dumps, urlsplit,
unquote and ipaddress. Writes shell/starling/clients/brain/agent/tests/fixtures/pycompat_swift.json.

Run isolated, from outside the Starling checkout: .../starling-src/venv/bin/python -I this.py
"""

from __future__ import annotations

import ipaddress
import json
import re
from pathlib import Path
from urllib.parse import unquote, urlsplit

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/pycompat_swift.json"

words = [
    "", " ", "a", "  a b  ", "\t\n\x0b\x0c\r\x1c\x1d\x1e\x1f\x85\xa0x\u1680\u2000\u200a\u2028\u2029\u202f\u205f\u3000",
    "\u200b x \u200b", "ÉCOLE", "İstanbul", "ΣΑΣ", "ὈΔΥΣΣΕΎΣ", "Σ", "aΣ", "aΣb", "aΣ.", "a'Σ", "ǅ", "ß", "ﬁ", "Ⅻ",
    "e\u0301", "café", "日本語", "😀 emoji", "\x00\x7f", "a\u0300\u0301", "ǈ", "Ⅰ", "ⓐ", "\U0001d400", "K", "Å",
    "mixed Case Words", "tab\tsep", "a,b,,c", "x" * 50, "\ud7ff\ue000", "Ǆ", "ꞵ", "\U00010400",
]
seps = [",", "ab", "Σ", "é"]

cases = []


def add(fn, args, out):
    cases.append({"fn": fn, "args": args, "out": out})


for w in words:
    add("len", [w], len(w))
    add("strip", [w], w.strip())
    add("lstrip", [w], w.lstrip())
    add("rstrip", [w], w.rstrip())
    add("split", [w], w.split())
    add("split_max1", [w], w.split(maxsplit=1))
    add("lower", [w], w.lower())
    add("repr", [w], repr(w))
    add("isprintable", [w], w.isprintable())
    add("isspace", [w], w.isspace())
    add("isdecimal", [w], w.isdecimal())
    add("isdigit", [w], w.isdigit())
    add("isalpha", [w], w.isalpha())
    add("isalnum", [w], w.isalnum())
    add("isascii", [w], w.isascii())
    add("slice", [w, 1, -1], w[1:-1])
    add("slice", [w, -3, None], w[-3:])
    add("strip_chars", [w, " aΣ"], w.strip(" aΣ"))
    for s in seps:
        add("split_sep", [w, s], w.split(s))
        add("partition", [w, s], list(w.partition(s)))
        add("rpartition", [w, s], list(w.rpartition(s)))
        add("find", [w, s], w.find(s))
        add("rfind", [w, s], w.rfind(s))
        add("replace", [w, s, "<>"], w.replace(s, "<>"))
        add("contains", [w, s], s in w)
        add("startswith", [w, s], w.startswith(s))
        add("endswith", [w, s], w.endswith(s))
for q in ["it's", 'say "hi"', "both ' and \"", "back\\slash", "\x00\x1f\x7f\x80\x9f\xa0\xad", "\u2028\ufeff\U000e0001",
          "\ud800" if False else "\ue000", "\U0010ffff"]:
    add("repr", [q], repr(q))

# every code point's classes, sampled densely (the tables are generated from the same Python)
for cp in list(range(0, 0x3000, 7)) + list(range(0x3000, 0x110000, 997)) + [0x130, 0x131, 0x17F, 0x212A, 0xFEFF]:
    c = chr(cp)
    if 0xD800 <= cp <= 0xDFFF:
        continue
    add("classes", [cp], [c.isprintable(), c.isspace(), c.isdecimal(), c.isdigit(), c.isnumeric(), c.isalpha(),
                          c.isupper(), c.islower(), c.isalnum(), c.lower()])

floats = [0.0, -0.0, 1.0, 0.5, 1.5, 2.5, -2.5, 0.25, 0.35, 2.675, 1e15, 1e16, 1e17, 123456789012345.6, 0.0001,
          0.00001, 5e-324, 1.7976931348623157e308, 9007199254740993.0, 0.1 + 0.2, 1 / 3, 100.0, 1e22, 1e-7, 123.456,
          float("inf"), float("-inf"), 0.05, 0.15, 0.45, 1234.5, -0.05, 99.95, 9.995, 1e300, 0.3333333]
for x in floats:
    add("repr_float", [x if x == x and abs(x) != float("inf") else str(x)], repr(x))
    for n in (0, 1, 2, 4):
        add("fixed", [x if abs(x) != float("inf") else str(x), n], f"{x:.{n}f}")
    add("g", [x if abs(x) != float("inf") else str(x)], f"{x:g}")
    if abs(x) != float("inf"):
        add("round", [x], round(x) if abs(x) < 1e300 else None)
        for n in (1, 4):
            add("round_n", [x, n], round(x, n))
        add("percent2", [x], f"{x:.2%}")

texts = ["0", "42", " 42 ", "-7", "+7", "1_000", "1__0", "_1", "1_", "١٢٣", "٣.٥", "3.5", "abc", "", " ", "1e5",
         "0x10", "007", "99999999999999999999", "-99999999999999999999", "9223372036854775807", "9223372036854775808",
         "inf", "-Infinity", "nan", "NaN", "+nan", "1.", ".5", ".", "1e", "1e+", "1e1_0", "1_0.5", "1._5", "4.5",
         "\u00a01.5\u3000", "1\u00a02", "²", "①", "１２", "0b101", "1e400", "-1e400", "  -0.0  ", "infinity", "iNF",
         "1e-400", "12abc", "\t3\n"]
for t in texts:
    try:
        v = int(t)
        add("int", [t], v if -(2**63) <= v < 2**63 else ("big", str(v)))
    except ValueError:
        add("int", [t], None)
    try:
        v = float(t)
        add("float", [t], v if v == v and abs(v) != float("inf") else repr(v))
    except ValueError:
        add("float", [t], None)

docs = ['{"a": 1, "b": [1.0, 2, true, false, null], "c": {"d": "é"}}', "[]", "{}", '""', "1", "-0", "1.5", "1e5",
        "1E-2", "-1.0e+3", "NaN", "Infinity", "-Infinity", '"\\u00e9\\ud83d\\ude00"', '"\\ud800"', '{"a":1,"a":2}',
        "", " ", "{", "[1,]", '{"a":1,}', "[1 2]", '{"a" 1}', '{1: 2}', '"abc', '"a\\x"', '"\\u12"', '"\\u12zz"',
        '"a\nb"', "nul", "[1, 2] x", "\ufeff{}", "\n\n  [1,\n 2,\n x]", "01", "-", "1.", ".5", "[-]", '"\\u1234',
        '"\\ud83d\\u0041"', "123456789012345678901234567890", '{"k": "v"} ', "\t\r\n 7 \t\r\n", "[1e400]",
        '{"z": 1, "a": {"y": [], "b": {}}}', '"\\/\\b\\f\\n\\r\\t\\"\\\\"', "truex", "[true,false,null]", "tru"]
for d in docs:
    try:
        v = json.loads(d)
        add("json_loads", [d], {"ok": json.dumps(v, allow_nan=True)})
    except json.JSONDecodeError as e:
        add("json_loads", [d], {"error": str(e)})
values = [{"a": 1, "b": [1.0, 2.5, True, False, None], "é": "ü\n\t\"\\\x01\x7f\u2028😀"}, [], {}, [[]], [{}],
          {"z": {"y": [1, {"x": 2}]}}, 1e16, 0.1, -0.0, float("nan"), float("inf"), "plain", 12345678901234]
for v in values:
    add("json_dumps", [json.dumps(v)], json.dumps(v))
    add("json_dumps_noascii_indent2", [json.dumps(v)], json.dumps(v, ensure_ascii=False, indent=2))
    add("json_dumps_sorted", [json.dumps(v)], json.dumps(v, sort_keys=True))

urls = ["https://api.openai.com/v1", "http://localhost:11434/v1", "http://[::1]:8000/v1", "http://127.0.0.1:8000/v1",
        "https://user:s3cret-value@example.com/v1", "ftp://example.com", "https://example.com:notaport",
        "https://example.com:99999", "https://example.com:0", "https://example.com:", "http://[::1/x", "http://::1]/x",
        "http://[127.0.0.1]/", "http://[v1.fe80::a+en1]/", "http://[vx.y]/", "http://a[::1]/", "http://[::1]x/",
        "//host:80/path?q#f", "host:80", "mailto:a@b.c?subject=x", "HTTPS://EXAMPLE.com/A", "http://h/a?b#c?d",
        " \t https://e.com/\npath", "\x00http://x", "http://ex\u2100ample.com/", "http://exämple.com/",
        "http://u@h", "http://u:@h", "http://:p@h", "http://h:80:90/", "http://[fe80::1%25eth0]:8080/",
        "http://[FE80::1%Eth0]/", "javascript:alert(1)", "1http://x", "a+b.c-d://x", "", ":", "//", "http:",
        "http://user:pa@ss@host/", "http://h/%zz", "http://H\u0130ST/", "http://１２７.0.0.1/", "http://h:٣/"]
for u in urls:
    try:
        p = urlsplit(u)
        res = {"scheme": p.scheme, "netloc": p.netloc, "path": p.path, "query": p.query, "fragment": p.fragment,
               "username": p.username, "password": p.password, "hostname": p.hostname}
        try:
            res["port"] = p.port
        except ValueError as e:
            res["port_error"] = str(e)
        add("urlsplit", [u], res)
    except ValueError as e:
        add("urlsplit", [u], {"error": str(e)})

for s in ["abc%20def", "%e9%E9", "%c3%a9", "%", "%2", "%zz", "a%2Fb", "%ff%fe", "é%20ü", "%e2%82", "%F0%9F%98%80x",
          "100%", "%%41", "", "plain"]:
    add("unquote", [s], unquote(s))

ips = ["127.0.0.1", "127.255.255.254", "128.0.0.1", "::1", "::ffff:127.0.0.1", "::ffff:7f00:1", "0:0:0:0:0:0:0:1",
       "localhost", "1.2.3", "01.2.3.4", "1.2.3.256", "1.2.3.4/8", "::", "1::2::3", "::1%eth0", "::1%", "fe80::1%a%b",
       "1:2:3:4:5:6:7:8", "1:2:3:4:5:6:7:8:9", "1:2:3:4:5:6:7::", "::2:3:4:5:6:7:8", ":1:2:3:4:5:6:7", "1:2:3:4:5:6:7:",
       "12345::", "g::", "::1.2.3.4", "::ffff:1.2.3.4", "1:2:3:4:5:6:1.2.3.4", "1:2:3:4:5:6:7:1.2.3.4", "",
       "１.2.3.4", "0.0.0.0", "::127.0.0.1", "::ffff:127.0.0.1%x", "0:0:0:0:0:ffff:7f00:0001"]
for s in ips:
    try:
        ip = ipaddress.ip_address(s)
        mapped = getattr(ip, "ipv4_mapped", None)
        add("ip", [s], {"version": ip.version, "loopback": ip.is_loopback, "mapped": str(mapped) if mapped else None,
                        "int": str(int(ip))})
    except ValueError as e:
        add("ip", [s], {"error": str(e)})

# Python re IGNORECASE for ASCII letters, as STPyRe spells it out
for pat, text in [("authorization", "AUTHORİZATION"), ("authorization", "authorıation"), ("ss", "ß"), ("k", "\u212a"),
                  ("[a-z]+", "ſK"), ("[^a-z]", "İ"), ("api[_-]?key", "API-KEY"), ("st", "ﬆ"), ("[A-Z]", "ı")]:
    add("re_ignorecase_fullmatch", [pat, text], bool(re.compile(pat, re.I).fullmatch(text)))

OUT.parent.mkdir(parents=True, exist_ok=True)
OUT.write_text(json.dumps({"python": __import__("sys").version.split()[0], "cases": cases}, ensure_ascii=False,
                          indent=0) + "\n", encoding="utf-8")
print(OUT, len(cases))
