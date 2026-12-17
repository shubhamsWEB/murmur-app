"""Records what starling/open_links.py (Starling @ e369e3e, MIT) does, and the parts of Python 3.13's urllib.parse
and ipaddress that config.py and redact.py read URLs with, for the Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/open_links.json: instant_link and link_error over app names,
bare domains, URLs and odd text; urlsplit (the five parts, username, password, hostname, port, or the ValueError
text) over URL sweeps; ipaddress.ip_address (version, packed value as hex, scope id, is_loopback, ipv4_mapped, or
an error) over address sweeps; unquote over escapes.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/open_links.py
"""

from __future__ import annotations

import ipaddress
import json
from pathlib import Path
from urllib.parse import unquote, urlsplit

from starling import open_links as o

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/open_links.json"

names = [
    "Safari", "Notes.app", "notes.APP", "Word.exe", "readme.txt", "notes.md", "a.pdf", "b.docx", "c.xlsx",
    "com.apple.Safari", "org.mozilla.firefox", "net.x.y", "io.a.b", "com.example", "io.github", "example.com",
    "example.com/path?q=1#f", "Example.COM:8080/x", "example.com:", "example.com:abc", "example.com:٣٣",
    "example.com:8080", "sub.example.co.uk", "-bad.com", "bad-.com", "a..com", "a.b", "a.bc", "a.b1", "localhost",
    "localhost:3000", "127.0.0.1", "127.0.0.1:8080", "x" * 63 + ".com", "x" * 64 + ".com", "a." + "b" * 63,
    "a." + "b" * 64, "https://example.com", "http://x", "mailto:a@b.com", "file:///etc/passwd", "javascript:alert(1)",
    "ftp://x", "c:\\Users", "C:/Users", "/Applications", "~/Downloads", "Downloads", "", " ", "example .com",
    "exämple.com", "xn--bcher-kva.example", "a_b.com", "1.2.3.4.com", "example.com#frag", "example.com?x",
    "a1.b2", "a.b-c", "UPPER.CASE", "tel:+123", "sms:123", "x-y:z", "1abc:def", "Notes.App/x", "com.a.b/c",
    "example.com:80:90", "example.com::", "@example.com", "user@example.com", "example.com\nnext",
    "ex\u212aample.com", "e\u0301xample.com", "ｅｘａｍｐｌｅ.com",
]
links = [{"name": n, "instant_link": o.instant_link(n), "link_error": o.link_error(n)} for n in names]

urls = [
    "", "http://", "https://example.com", "HTTPS://Example.COM:8443/a/b?c=d#e", "http://user:pw@host:1/p",
    "http://user@host", "http://:pw@host", "http://u:p:q@host", "http://a@b@c/", "http://[::1]:8080/x",
    "http://[::1]", "http://[::1", "http://::1]/", "http://[fe80::1%25eth0]:9/", "http://[fe80::1%eth0]/",
    "http://[v1.fe]/", "http://[V7.x]/", "http://[v1]/", "http://[1.2.3.4]/", "http://x[::1]/", "http://[::1]x/",
    "http://[::1]:x/", "http://host:0", "http://host:65535", "http://host:65536", "http://host:-1", "http://host:+1",
    "http://host:1.5", "http://host:", "http://host:١٢", "http://host: 80", "http://host:00080", "//host/path",
    "host/path", "/path/only", "mailto:a@b", "mailto://a@b", "a:b", "1a:b", "a1+-.:b", "a_b:c", "é:x",
    "http://ex\u2100ample.com/", "http://ex\u2a74mple.com/", "http://exämple.com/", "http://例え.jp/",
    " \t\x01http://h/", "http://h/\tpa\nth\r", "http://h/ space", "http://h?q#f?g", "http://h#f#g",
    "http://h/;params", "http://HOST.Example./", "http://[::ffff:127.0.0.1]/", "http://[FE80::A%25ETH0]/",
    "http://h:" + "0" * 4299 + "80", "http://h:" + "0" * 4300 + "80", "socks5://user:p%40ss@127.0.0.1:9",
    "user:pw-no-scheme@proxy:3128", "//user:pw@proxy:3128", "http://[::1]:", "http://h/a@b",
    "https://user:s3cret-value@example.com/v1", "http://[::1]/@x", "http://x/[::1]",
]
splits = []
for u in urls:
    try:
        r = urlsplit(u)
        row = {"url": u, "parts": [r.scheme, r.netloc, r.path, r.query, r.fragment], "username": r.username,
               "password": r.password, "hostname": r.hostname}
        try:
            row["port"] = r.port
        except ValueError as e:
            row["port_error"] = str(e)
    except ValueError as e:
        row = {"url": u, "error": str(e)}
    splits.append(row)

addrs = [
    "127.0.0.1", "127.255.255.255", "128.0.0.1", "0.0.0.0", "255.255.255.255", "256.1.1.1", "1.2.3", "1.2.3.4.5",
    "01.2.3.4", "0.0.0.00", "1.2.3.٤", "1.2.3. 4", " 1.2.3.4", "1.2.3.4/32", "::1", "::", "::ffff:127.0.0.1",
    "::ffff:7f00:1", "::ffff:10.0.0.1", "0:0:0:0:0:0:0:1", "1:2:3:4:5:6:7:8", "1:2:3:4:5:6:7:8:9", "1::2::3",
    ":1:2:3:4:5:6:7", "1:2:3:4:5:6:7:", "1::", "::1:2:3:4:5:6:7", "1:2:3:4:5:6:7::", "fe80::1%eth0", "fe80::1%",
    "fe80::1%a%b", "FE80::ABCD", "12345::", "g::", "1:2:3:4:5:6:1.2.3.4", "::1.2.3.4", "::1.2.3", "1:2:3:4:5:6:7:1.2.3.4",
    "", "localhost", "0x7f.1", "127.1", "2001:db8::1", "::ffff:0:0", "0000:0000:0000:0000:0000:ffff:255.255.255.255",
    "::ffff:255.255.255.255:1", "1:2:3:4:5:6:7:8%z",
]
ips = []
for a in addrs:
    try:
        ip = ipaddress.ip_address(a)
        ips.append({"addr": a, "version": ip.version, "int": format(int(ip), "x"),
                    "scope_id": getattr(ip, "scope_id", None), "is_loopback": ip.is_loopback,
                    "ipv4_mapped": format(int(ip.ipv4_mapped), "x") if getattr(ip, "ipv4_mapped", None) else None})
    except ValueError:
        ips.append({"addr": a, "error": True})

quoted = ["", "a", "%", "%2", "%20", "%2F%2f", "%zz", "a%20b%", "%C3%A9", "%C3", "%C3é%A9", "%E2%82%AC%", "é%41",
          "%FF%FE", "%F0%9F%98%80", "%ED%A0%80", "100%", "%%41", "%4", "synthetic%2Fproxy-pass"]
unq = [[q, unquote(q)] for q in quoted]

OUT.write_text(json.dumps({"module": "starling.open_links", "refused": o.REFUSED, "invalid": o.INVALID, "links": links,
                           "urlsplit": splits, "ip_address": ips, "unquote": unq}, ensure_ascii=False, indent=1)
               + "\n", encoding="utf-8")
print(OUT, len(links), len(splits), len(ips))
