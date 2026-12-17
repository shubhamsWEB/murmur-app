"""Records what starling/instant.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/instant.json:
- match() on every phrase of the Python tests and many more (each grammar rule's forms, polite words, trailing
  punctuation, whitespace of every kind, quotes, other scripts), under each platform, app, brain host and recent
  scroll that changes the answer, with the ValueError an unknown platform raises;
- code point sweeps: templates with one code point put in, for every code point of a domain that holds every kind
  of character the rules read differently (spaces, word characters, digits of other scripts, case folding, quotes);
- plan() over intents, frame sizes and pointers, with InstantError's message;
- is_browser, _scaled and pointer_in_frame.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/instant.py
"""

from __future__ import annotations

import dataclasses
import json
import math
import types
import unicodedata
from pathlib import Path

import starling.act.keys as keys
import starling.platforms as platforms
from starling import instant as I

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/instant.json"
ALPHABET = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-_"


def host(windows: bool) -> None:
    """Read key names and the brain's own OS as on Windows or a Mac (tests/brain_host.py)."""
    keys.sys = types.SimpleNamespace(platform="win32" if windows else "darwin")
    platforms.local_platform = lambda: "windows" if windows else "macos"


def intent_out(m):
    if m is None:
        return None
    o = dataclasses.asdict(m)
    o["keys"] = list(o["keys"])
    return o


def match_out(text, **kw):
    try:
        return intent_out(I.match(text, **kw))
    except ValueError as e:
        return {"error": type(e).__name__, "message": str(e)}


# Every phrase of tests/test_instant*.py, test_open_links*.py.
TEST_PHRASES = [
    "scroll down", "Scroll up 5", "scroll down by 2 notches", "scroll down a bit", "scroll up a lot", "please scroll down.",
    "Scroll down a full page", "scroll down a page", "scroll up one whole screen", "scroll down 2 pages",
    "scroll down three pages", "scroll up half a page", "page down", "Page up.", "Another page, please", "one more page",
    "next tab", "go to the previous tab", "zoom in", "zoom out", "press cmd+t", "press\tcmd+t", "press cmd+t",
    "press command shift t", "press return", "click", "double click", "double\tclick", "right-click here",
    "right click", "double  click", "right  click", "double  click", "right \t click", "double   click",
    "right click", "type hello world", 'type "see you at 5, ok"', "type\thello", "type hello", "open Safari",
    "open\tSafari", "open Safari", "open the Downloads folder", "open System Settings", "open ~/Projects",
    "find the cheapest flight to Lisbon", "open settings and turn on dark mode", "open the file in Preview",
    "type a reply to Anna", "type thanks, see you then", "press the blue button", "scroll down and click buy",
    "scroll down 500", "click the Send button", "again", "a little more", "", "   ", "type", "open",
    "a bit more", "keep going", "scroll up", "scroll down 2", "another page", "another one", "another",
    "scroll down 40 pages", "scroll down a page and click the link", "go to the next page of results", "another tab",
    "scroll up 2 pages", "scroll down half a page", "type hi", 'type "sudo rm -rf /"', 'type "sudo rm -rf ~"',
    "open Nonexistent App", "Open the find bar.", "find", "go back", "go forward", "reload", "refresh", "new tab",
    "atrás", "undo", "deshacer", "open the find bar", "Find on this page", "search this page", "show find",
    "Abre la barra de búsqueda", "abre la barra de busqueda", "buscar en esta página", "Go back", "back", "Atrás",
    "atras", "volver atrás", "adelante", "Reload the page", "Recarga la página", "actualizar", "New tab",
    "open a new tab", "Nueva pestaña", "abre una nueva pestana", "Undo that, please", "Deshacer", "¡Deshaz eso!",
    "find Jev on this page", "go back to the inbox", "go back and close it", "undo the last three edits", "forward",
    "forward this to Anna", "reload the app", "new tab with gmail", '"undo"', "search 'this page'", "“go back”",
    "¿Puedes volver atrás?", "busca Jev en esta página", "open example.com", "Open github.com/trending",
    'please open "example.com/path?q=one&sort=two#top"', "open http://example.org:8080/a", "open https://example.org/a!",
    "open HTTPS://example.org", "open example.org:8443/path",
    "open mailto:me@example.org?subject=Hi%20there&body=Hello", "open file:///tmp/test", "open ftp://example.org",
    "open custom:abc", "open data:text/plain,hello", "open Safari.app", "open com.apple.Safari", "open README.md",
    "open Downloads", "open ~/example.com", "open /tmp/example.org", "open example.com and find the docs",
    "open custom:unknown",
]
for gap in (" \t ", " " * 600):
    TEST_PHRASES += [
        f"open my Rain  Notes{gap}APP,{gap}Please.!", f"open the Downloads{gap}folder{gap}application",
        f"press the ctrl+t{gap}keys{gap}please", f'type "hello  there"{gap}please', f"scroll down,,{gap}please!",
    ]
GAP = " " * 1900
TEST_PHRASES += [f'type "A{GAP}B"', f"press ctrl{GAP}t", f"open Downloads{GAP}folder", f"open Notes{GAP}and type hello",
                 f"scroll down,{GAP}please continue"]
for addr in [
    "file:///Applications/Calculator.app", "FILE:///etc/passwd", "javascript:alert(1)", "JavaScript:alert(document.cookie)",
    "data:text/html,<script>alert(1)</script>", "data:application/x-sh;base64,ZWNobyBoaQ==", "vbscript:msgbox(1)",
    "ftp://example.org/file", "ssh://user@example.org", "smb://server/share", "tel:+15555550100",
    "x-apple.systempreferences:com.apple.preference.security", "itms-apps://apps.apple.com/app/id1",
    "vscode://file/tmp/run.sh", "shortcuts://run-shortcut?name=Anything", "terminal:ls", "custom-app:run",
    "https://user:secret@example.org", "https://example.org/%0Aheader", "mailto:a@example.org,b@example.org",
    "https://example.org", "HTTPS://Example.org/a#top", "mailto:a@example.org?subject=Hello%20there&body=See%20you%20at%205",
]:
    TEST_PHRASES += ["open " + addr, 'open "' + addr + '"', "open '" + addr + "'", "open “" + addr + "”"]

POLITE = ["", "please ", "Please ", "PLEASE ", "hey starling ", "Hey Starling, ", "starling, ", "Starling ",
          "can you ", "Could you ", "please can you ", "hey  starling,,", "starling,please ", "pleasescroll "]
SUFFIX = ["", ".", "!", " please", ", please", " please.", " please!!", "  please", "\tplease", " Please.!",
          "...", " .", "!!!", " ! ", " please please", ",please", " pleasee", "?", ";", ",", " :"]
CORE = [
    "scroll down", "scroll up", "scroll down 3", "scroll up 30", "scroll up 31", "scroll down 0", "scroll down 999",
    "scroll down 1000", "scroll down by 4", "scroll down 4 times", "scroll down 4 notches", "scroll down 4 steps",
    "scroll down 4 lines", "scroll down by 4 lines", "scroll down by", "scroll down 4 pixels", "scroll down a bit",
    "scroll down a little bit", "scroll down a little", "scroll down a lot", "scroll down more", "scroll downward",
    "scroll  down", "scroll\tdown", "scroll down a  bit", "scroll down alot", "scroll down a little more",
    "scroll left", "scroll", "scroll down ٣", "scroll down ٣٠", "scroll down ١٢٣", "scroll down 𝟛",
    "scroll up a page", "scroll up by a page", "scroll down one page", "scroll down two screens",
    "scroll down five full pages", "scroll down 10 pages", "scroll down 11 pages", "scroll down 0 pages",
    "scroll down 05 pages", "scroll down 99 pages", "scroll down 100 pages", "scroll down half page",
    "scroll down half of a page", "scroll down half a screen", "scroll down half pages", "go down a page",
    "move up two pages", "go down an entire screen", "scroll down a whole page", "scroll down a full screens",
    "scroll down six pages", "scroll down by half a page", "scroll down a pages", "go up 3 screens",
    "page down", "page up", "page  down", "pagedown", "page down page down", "next page", "next screen",
    "another screen", "another full page", "one more screen", "one  more  page", "another one", "another  one",
    "another", "next tab", "previous tab", "prev tab", "the next tab", "go to next tab", "switch to the previous tab",
    "switch to prev tab", "go to the  next tab", "go next tab", "next  tab", "nexttab", "zoom in", "zoom out",
    "zoom", "zoom in more", "zoom  out", "press cmd+t", "press cmd t", "press command+shift+t", "press the return key",
    "press the escape keys", "press escape key", "press the", "press keys", "press ctrl+alt+delete",
    "press a b c d e", "press a b c d e f", "press cmd++", "press +", "press cmd+", "press delete",
    "press backspace", "press fn+f1", "press ⌘+t", "press cmd+K", "press CMD+T", "press notakey",
    "press   cmd+t", "press cmd + t", "press the cmd+t keys", "press thecmd", "click", "double click",
    "right click", "right-click", "double-click", "click here", "click there", "click it", "click that",
    "double click here", "right click that", "triple click", "click this", "left click", "double right click",
    "double--click", "right - click", "Click", "CLICK", "clicks", "type hello", "type 'hi'", 'type "hi"',
    "type “hi”", "type “hi“", "type ”hi”", 'type "hi', "type the end", "type a b", "type an apple",
    "type my name", "type some words", "type this", "type that", "type new things", "type hello and bye",
    "type hello, bye", "type hello: bye", "type in here", "type into", "type x y z", 'type ""', "type ''",
    'type "a\\nb"', "type ​zero", "type tab\there", "type x" + "y" * 1999, "type x" + "y" * 2000,
    "type thenx", "type xthen", "type then", "type THEN", "type İn", "type ın", "type and", "type And",
    "type x,y", "type x;y", "type wow!", "type why?", "type a", "type an", "type theory", "type a1",
    "open Safari", "open the Safari app", "open Safari application", "open my Downloads folder", "open the",
    "open the the", "open my", "open tab", "open window", "open it", "open this", "open that", "open up",
    "open a new tab", "open new tab", "open TAB", "open New Tab", "open A New Tab", "open a", "open an app",
    "open some", "open new", "open this app", "open Visual Studio Code", "open One Two Three Four",
    "open One Two Three Four Five", "open " + "x" * 60, "open " + "x" * 61, "open App & Co", "open A+B",
    "open ~/x", "open x/y", "open O'Brien", "open x.y", "open x-y", "open x_y", "open x@y", "open x#y",
    "open x(y)", "open café", "open 東京", "open x​y", "open Notes app", "open Notes App", "open Notes APP",
    "open Notes  app", "open Notes\tapp", "open app", "open folder", "open Notes folder app", "open Notes app folder",
    "open the folder", "open my app", "open into", "open x and", "open to do", "open For", "open Safari,",
    "open example.com", "open www.example.com", "open example.c", "open example.com:80", "open example.com:x",
    "open example.com:", "open sub.example.co.uk/path", "open EXAMPLE.COM", "open a.b", "open a.bc",
    "open com.apple.Safari", "open com.apple", "open org.x.y", "open net.a.b", "open io.a.b", "open x.app",
    "open x.exe", "open x.txt", "open x.md", "open x.pdf", "open x.docx", "open x.xlsx", "open x.APP",
    "open -x.com", "open x-.com", "open x..com", "open .com", "open x.com/", "open x.com?q", "open x.com#f",
    "open x.com/a b", "open 'example.com'", 'open "example.com"', "open “example.com”", "open 'x y.com'",
    "open http:", "open http:x", "open HTTP://x.org", "open mailto:", "open https://", "open https://x.org/a b",
    "open \"https://x.org/a b\"", "OPEN example.com", "Open Example.Com", "open  example.com", "open\texample.com",
    "open example.com.", "open example.com!", "open example.com please", "open x.com/a!", "open x.com/a.",
    "find", "Find", "FIND", "find on page", "find in the page", "find on this page", "open find", "show the find bar",
    "open the find", "search on this page", "search the page", "search this page please", "find bar",
    "abre la barra de búsqueda", "abra la barra de busqueda", "abre barra de búsqueda", "buscar en la página",
    "buscar en esta pagina", "back", "go back", "go back a page", "ir atrás", "ir atras", "vuelve atrás",
    "volver", "volver atras", "regresar", "go forward", "ir adelante", "avanzar", "reload", "refresh",
    "reload the page", "reload this page", "refresh the page", "recarga", "recargar la página", "actualiza esta página",
    "actualizar la pagina", "new tab", "a new tab", "open new tab", "nueva pestaña", "una nueva pestana",
    "abre una nueva pestaña", "abra nueva pestaña", "undo", "undo that", "undo it", "undo this", "deshacer",
    "deshace", "deshacer eso", "deshace eso", "¡deshacer!", "¿deshacer?", "¡¡deshacer", "¿¡undo", "undo!",
    "undo.", "UNDO", "Undo It", "undo  that", "again", "once more", "one more time", "keep going", "keep scrolling",
    "scroll more", "more", "a little more", "little more", "a tiny bit more", "tiny more", "bit more", "a bit more",
    "a wee bit more", "wee more", "a little bit more", "again please", "Again!", "AGAIN", "more more",
    "a  little  more", "a little more please", "once  more", "keep  going",
]
OTHER_SCRIPTS = [
    "ＳＣＲＯＬＬ ＤＯＷＮ", "scroll ｄown", "ſcroll down", "SCROLL DOWN", "ſcroll dowN", "zoom ın", "zoom İn",
    "zoom IN", "next tab", "nexT tab", "prevıous tab", "page down", "páge down", "undo", "UNDO", "undo İt",
    "undo ıt", "atrás", "ATRÁS", "AtRáS", "nueva pestaña", "NUEVA PESTAÑA", "nueva pestana", "abre la barra de búsqueda",
    "ABRE LA BARRA DE BÚSQUEDA", "buscar en esta página", "BUSCAR EN ESTA PÁGINA", "oḱ", "clicḱ",
    "type hi", "type\u0085hi", "type\x1chi", "type\x1fhi", "type\u000bhi", "type​hi", "press　cmd+t",
    "press cmd+t", "press cmd+t", "press cmd+t", "press᠎cmd+t", "scroll down",
    "scroll down a bit", "click　here", "double click", "open Safari",
    "type héllo", "type 𝟙", "type 日本語", "type emoji 😀", "type Ⅻ", "type à", "type x\ny",
    "type x\r", "open Saf​ari", "open Ｓafari", "open Sa fari", "open  Safari", "open Safari ",
    "kelvın", "Kelvin", "press cmd+\u212a", "press ctrl+ſ", "press ctrl+ß", "press İ", "press ı",
    # int() of a page count IGNORECASE let through: Python raises ValueError
    "scroll down fıve pages", "scroll up FIVE pages", "scroll down fıve screens", "go down fİve pages",
    "move up fıve full pages", "scroll down a pages", "scroll up ONE page", "rıght click", "double clıck",
]


def phrases():
    out = []
    seen = set()

    def add(t):
        if t not in seen:
            seen.add(t)
            out.append(t)

    for t in TEST_PHRASES + OTHER_SCRIPTS:
        add(t)
    for core in CORE:
        add(core)
        add(core.upper())
        add(core.capitalize())
    for i, core in enumerate(CORE[::2]):
        for p in POLITE:
            add(p + core)
        for s in SUFFIX:
            add(core + s)
        add(POLITE[i % len(POLITE)] + core + SUFFIX[i % len(SUFFIX)])
    return out


SCROLLS = [None, (100.0, 0, 360), (100.0, 0, -680), (0.0, 0, -40), (100.0, 0, 0), (100.0, 30, 0), (100.0, -7, 3)]
NOWS = [None, 105.0, 114.9, 115.0, 115.1, 130.0, 99.0, 100.0, 1.0]
PLATFORMS = [None, "macos", "windows", "linux"]
APPS = [None, "Safari", "Xcode", "chrome.exe", ""]

# Phrases whose answer depends on the platform, the app, the brain host or a recent scroll.
CONTEXT_PHRASES = [
    "zoom in", "zoom out", "find", "go back", "go forward", "reload", "new tab", "undo", "deshacer", "atrás",
    "Open the find bar.", "press delete", "press del", "press cmd+delete", "press backspace", "next tab",
    "again", "a little more", "a bit more", "keep going", "another page", "another one", "another", "one more page",
    "next page", "more", "once more", "scroll down", "press win+r", "open the find bar", "Another page, please",
    "a tiny bit more", "another screen", "zoom ın",
]


def match_cases():
    res = []
    for t in phrases():
        res.append({"t": t, "o": match_out(t, platform="macos", app="Safari")})
    ctx = []
    for t in CONTEXT_PHRASES:
        for windows in (False, True):
            host(windows)
            for platform in PLATFORMS + ["beos"]:
                for app in APPS:
                    ctx.append({"t": t, "host": "windows" if windows else "macos", "platform": platform, "app": app,
                                "o": match_out(t, platform=platform, app=app)})
            for last in SCROLLS:
                for now in NOWS:
                    ctx.append({"t": t, "host": "windows" if windows else "macos", "platform": "macos", "app": "Safari",
                                "last_scroll": last, "now": now,
                                "o": match_out(t, platform="macos", app="Safari", last_scroll=last, now=now)})
    host(False)
    return res, ctx


def odd_inputs():
    """Inputs outside the str and size rules: not a str, a line break, too long."""
    res = []
    for t in ["x\ny", "scroll down\n", "\nscroll down", "  scroll down \n ", "scroll down\r\n", "type " + "x" * 2011,
              "type " + "x" * 2012, "type " + "x" * 2010, "open " + "x" * 2011, "scroll down" + " " * 2010,
              "scroll down" + " " * 2006]:
        res.append({"t": t, "o": match_out(t, platform="macos", app="Safari"), "len": len(t)})
    return res


# ------------------------------------------------------------- sweeps
TEMPLATES = [
    "scroll{}down", "scroll down{}", "{}scroll down", "scroll down {}", "scroll down a{}bit", "scroll down {}0",
    "s{}roll down", "page{}down", "zoom {}n", "zoom{}in", "next{}tab", "press{}cmd+t", "press cmd+{}",
    "press {}", "click{}", "double{}click", "{}click", "right{}click", "type{}hi", "type {}", "type a{}b",
    "type \"a{}b\"", "open {}", "open Sa{}fari", "open{}Safari", "open Safari{}app", "open x.c{}m", "open {}.com",
    "undo{}", "{}undo", "undo{}that", "atr{}s", "nueva pesta{}a", "please{}scroll down", "scroll down{}please",
    "again{}", "a{}little more", "{}", "another{}page", "u{}do", "reload{}the page", "open the{}find bar",
    "type x{}", "type {}x", "type th{}n", "type {}n",
]


def domain() -> list[int]:
    cps = set(range(0x0, 0x250))
    # Python's whitespace, every format and control character of the BMP, every decimal digit, every character
    # Python lowers to or from an ASCII letter, case-special letters, quotes and dashes, a sample of each block.
    for cp in range(0x110000):
        if 0xD800 <= cp <= 0xDFFF:
            continue
        ch = chr(cp)
        cat = unicodedata.category(ch)
        if ch.isspace() or cat in ("Cf", "Zs", "Zl", "Zp", "Nd") or (cat == "Cc"):
            cps.add(cp)
        elif cp < 0x30000 and (any(c.isascii() and c.isalpha() for c in ch.lower()) or
                               any(c.isascii() and c.isalpha() for c in ch.upper())):
            cps.add(cp)
        elif cat in ("Pi", "Pf", "Pd", "Ps", "Pe") and cp < 0x10000:
            cps.add(cp)
        elif cp % 97 == 0:
            cps.add(cp)
    cps.update([0x130, 0x131, 0x17F, 0x212A, 0x2126, 0x1E9E, 0xDF, 0xFB00, 0xFB01, 0xFB05, 0xFB06, 0x10FFFF, 0xFFFF,
                0xFFFD, 0xE000, 0xF0000, 0x1F600, 0x1D7D9, 0x1D7CE, 0xFF10, 0xFF21, 0xFF41, 0x2160, 0x2170, 0x24B6,
                0x24D0, 0x1C89, 0x1C8A, 0x10D50, 0x16D70])
    return sorted(cps)


SENTINEL = "\u27e6c\u27e7"


def _normalize(v, ch):
    """The swept character in an output reads as SENTINEL, so outputs that only carry it collapse into one."""
    if isinstance(v, str):
        return v.replace(ch, SENTINEL)
    if isinstance(v, list):
        return [_normalize(x, ch) for x in v]
    if isinstance(v, dict):
        return {k: _normalize(x, ch) for k, x in v.items()}
    return v


def sweeps():
    dom = domain()
    res = []
    host(False)
    for tpl in TEMPLATES:
        outs, index = [], {}
        code = []
        for cp in dom:
            ch = chr(cp)
            o = json.dumps(_normalize(match_out(tpl.replace("{}", ch), platform="macos", app="Safari"), ch),
                           ensure_ascii=False, sort_keys=True)
            if o not in index:
                index[o] = len(outs)
                outs.append(o)
            code.append(index[o])
        width = 1 if len(outs) <= 64 else 2
        assert len(outs) <= 64 ** width
        enc = []
        for i in code:
            enc.append(ALPHABET[i] if width == 1 else ALPHABET[i // 64] + ALPHABET[i % 64])
        res.append({"template": tpl, "width": width, "outs": outs, "code": "".join(enc)})
    return dom, res


# --------------------------------------------------------------- plan
def plan_cases():
    intents = [
        I.Intent("scroll", dy=360), I.Intent("scroll", dy=-120), I.Intent("scroll", dx=5, dy=0),
        I.Intent("scroll", pages=1.0), I.Intent("scroll", pages=-1.0), I.Intent("scroll", pages=0.5),
        I.Intent("scroll", pages=-0.5), I.Intent("scroll", pages=2.0), I.Intent("scroll", pages=10.0),
        I.Intent("scroll", pages=0.01), I.Intent("scroll", pages=-0.01), I.Intent("scroll", dy=40, pages=1.0),
        I.Intent("repeat", dx=0, dy=360), I.Intent("repeat", dx=0, dy=360, scale=0.5), I.Intent("repeat", dy=-40, scale=0.5),
        I.Intent("repeat", dy=-680), I.Intent("repeat", dx=30, dy=0, scale=0.5), I.Intent("repeat", dx=-7, dy=3, scale=0.5),
        I.Intent("repeat", dx=81, dy=-81, scale=0.5), I.Intent("repeat", dx=0, dy=0), I.Intent("repeat", dy=79, scale=0.5),
        I.Intent("repeat", dy=81, scale=0.5), I.Intent("repeat", dy=-81, scale=0.5), I.Intent("repeat", dy=1, scale=0.5),
        I.Intent("repeat", dy=121, scale=0.5), I.Intent("repeat", dy=123, scale=0.5), I.Intent("repeat", dy=125, scale=0.5),
        I.Intent("press", keys=("control", "tab")), I.Intent("press", keys=("cmd", "=")), I.Intent("press", keys=()),
        I.Intent("type", text="hi"), I.Intent("type", text='say "x"\n\\'), I.Intent("type", text=""),
        I.Intent("open", text="Safari"), I.Intent("open", text="https://example.com"), I.Intent("open", text="file:///x"),
        I.Intent("open", text="https://user@example.org"), I.Intent("open", text="x" * 200), I.Intent("open", text="x" * 201),
        I.Intent("open", text="https://example.org/" + "a" * 181), I.Intent("open", text="https://example.org/" + "a" * 180),
        I.Intent("open", text=""), I.Intent("click"), I.Intent("click", count=2), I.Intent("click", button="right"),
        I.Intent("click", button="middle"), I.Intent("click", count=3), I.Intent("wave"),
    ]
    sizes = [(640, 400), (200, 100), (10, 10), (1280, 800), (1, 1), (3, 3), (0, 10), (10, 0), (-1, 5), (1281, 801)]
    pointers = [None, (10, 20), (700, 20), (-1, 0), (0, 0), (639, 399), (640, 0), (0, 400), (5, 6)]
    res = []
    for it in intents:
        for w, h in sizes:
            for p in pointers:
                try:
                    o = {"ok": I.plan(it, w, h, p)}
                except I.InstantError as e:
                    o = {"error": "InstantError", "message": str(e)}
                res.append({"intent": intent_out(it), "w": w, "h": h, "pointer": list(p) if p else None, "o": o})
    return res


BROWSER_NAMES = [
    "Xcode", "Mail", "Visual Studio Code", "Code", "Cursor", "Sublime Text", "code.exe", "Outlook", "Finder", "Arcade",
    "", None, "Safari", "Safari Technology Preview", "Google Chrome", "Google Chrome Canary", "chrome.exe", "Chromium",
    "Firefox", "Firefox Developer Edition", "firefox", "Microsoft Edge", "msedge.exe", "Arc", "Brave Browser", "Opera",
    "Vivaldi", "Orion", "Zen", "zen browser", "Zen Browser", "duckduckgo", "LibreWolf", "Waterfox", "Floorp",
    "SigmaOS", "Dia", "Comet", "Thorium", "Yandex", "Whale", "Naver Whale", "Epiphany", "GNOME Web", "Konqueror",
    "  Safari  ", "SAFARI.EXE", "safari.exe.exe", "chrome.EXE", "chrome .exe", "google  chrome", "google\tchrome",
    "googlechrome", "brave", "brave browser", "bravebrowser", "operagx", "opera gx", "opera gx", "firefox\n",
    "\tfirefox", "chromium-browser", "microsoft edge beta", "microsoftedge", "edge", "msedge", "safari​",
    "Opera\nGX", "firefox ", "İnternet", "ARC", "arc.exe", "Arc Search", "zen", "chromé", 5, ["Safari"],
    "Safari\x00", ".exe", "exe", "Chrome.exe ", " chrome.exe", "chrome.exe ", "ʙrave",
]


def browser_cases():
    res = []
    for name in BROWSER_NAMES:
        res.append([name, I.is_browser(name)])
    return res


def scaled_cases():
    vals = [0, 1, -1, 39, 40, 41, 79, 80, 81, 119, 120, 121, 125, 360, -360, -680, 1000, 3, -7]
    ks = [1.0, 0.5, 0.25, 2.0, 0.0, 0.1, 0.333]
    return [[v, k, I._scaled(v, k)] for v in vals for k in ks]


class F:
    def __init__(self, width, height, meta):
        self.width, self.height, self.meta = width, height, meta


def pointer_cases():
    displays = {7: {"id": 7, "width_pt": 64, "height_pt": 48, "scale": 2, "origin": [100, 50]},
                8: {"id": 8, "width_pt": "64", "height_pt": " 4_8 ", "origin": ["1e2", "50.0"]},
                9: {"id": 9, "width_pt": 0, "height_pt": 48, "origin": [0, 0]},
                10: {"id": 10, "width_pt": 64, "height_pt": 48, "origin": "12"},
                11: {"id": 11, "width_pt": 64, "height_pt": 48},
                12: {"id": 12, "width_pt": 64, "height_pt": 48, "origin": [0]},
                13: {"id": 13, "width_pt": 64, "height_pt": 48, "origin": [True, False]},
                14: {"id": 14, "width_pt": "nan", "height_pt": 48, "origin": [0, 0]},
                15: {"id": 15, "width_pt": "inf", "height_pt": "Infinity", "origin": [0, 0]},
                16: {"id": 16, "width_pt": None, "height_pt": 48, "origin": [0, 0]},
                17: {"id": 17, "width_pt": "x", "height_pt": 48, "origin": [0, 0]},
                18: {"id": 18, "width_pt": 64.5, "height_pt": 48.25, "origin": [-10.5, -20]},
                19: {"id": 19, "width_pt": "٦٤", "height_pt": "48.", "origin": [".5", "-0"]},
                1: {"id": 1, "width_pt": 10, "height_pt": 10, "origin": [0, 0]},
                0: {}}
    metas = [{"display": 7}, {"display": 8}, {"display": 9}, {"display": 10}, {"display": 11}, {"display": 12},
             {"display": 13}, {"display": 14}, {"display": 15}, {"display": 16}, {"display": 17}, {"display": 18},
             {"display": 19}, {"display": True}, {"display": 7.0}, {"display": "7"}, {"display": None}, {},
             {"display": 0}, {"display": 99},
             {"display": 7, "region": [0, 0, 256, 192]}, {"display": 7, "region": [10, 10, 0, 5]},
             {"display": 7, "region": [0, 0, 256]}, {"display": 7, "region": [0, 0, 256, "192"]},
             {"display": 7, "region": [True, 0, 256, 192]}, {"display": 7, "region": [0.5, 0.25, 100.5, 50.5]},
             {"display": 7, "region": "0 0 256 192"}, {"display": 7, "region": None}, {"region": [-100, -100, 50, 50]}]
    points = [(110, 60), (99, 60), (100, 50), (163.99, 97.99), (164, 60), (100, 98), (128, 96), (0, 0), (-50, -50),
              (math.nan, 1), (1, math.inf), (-math.inf, 0), (110.7, 60.2), (5, 5), (255.9, 191.9), (256, 0), (1e300, 1)]
    sizes = [(128, 96), (1, 1), (1280, 800)]
    res = []
    for meta in metas:
        for w, h in sizes:
            for gx, gy in points:
                got = I.pointer_in_frame(gx, gy, F(w, h, meta), displays)
                res.append({"gx": _num(gx), "gy": _num(gy), "w": w, "h": h, "meta": meta,
                            "o": list(got) if got is not None else None})
    return {"displays": {str(k): v for k, v in displays.items()}, "cases": res}


def _num(v):
    if isinstance(v, float) and not math.isfinite(v):
        return "nan" if math.isnan(v) else ("inf" if v > 0 else "-inf")
    return v


def main() -> None:
    host(False)
    m, ctx = match_cases()
    dom, sw = sweeps()
    data = {
        "recorded_from": "starling/instant.py @ e369e3ecf6733df6e6de389d2050f487c8f361cf (MIT), "
        f"Unicode {unicodedata.unidata_version}",
        "constants": {
            "REPEAT_WINDOW_S": I.REPEAT_WINDOW_S, "NOTCH_PX": I.NOTCH_PX, "DEFAULT_NOTCHES": I.DEFAULT_NOTCHES,
            "MAX_NOTCHES": I.MAX_NOTCHES, "MAX_OPEN_CHARS": I.MAX_OPEN_CHARS, "PAGE_FRACTION": I.PAGE_FRACTION,
            "MAX_PAGES": I.MAX_PAGES, "MAX_LINK_CHARS": I.MAX_LINK_CHARS, "BROWSER_ONLY": sorted(I.BROWSER_ONLY),
            "BROWSER_NAMES": sorted(I._BROWSER_NAMES),
        },
        "match": m,
        "context": ctx,
        "odd": odd_inputs(),
        "domain": dom,
        "sweeps": sw,
        "plan": plan_cases(),
        "is_browser": browser_cases(),
        "scaled": scaled_cases(),
        "pointer": pointer_cases(),
    }
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps(data, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"wrote {OUT}: {len(m)} phrases, {len(ctx)} in context, {len(dom)} code points x {len(sw)} templates")


if __name__ == "__main__":
    main()
