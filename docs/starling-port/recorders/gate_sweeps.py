"""Recorder for starling.safety.gate (Starling @ e369e3e, MIT): wide sweeps beyond what the test suite feeds the gate.

Writes shell/starling/clients/brain/agent/tests/fixtures/gate_sweeps.json:

- `texts`: typed text (every string literal of the gate's tests, the self-launch lists, mutations of them, code
  points inserted into Starling commands) with starts_starling_agent, leaves_field_at, plain_line, has_line_break,
  at_command_position (every position, short texts) and the rule verdict of `type "<text>"` on each platform.
- `names`: element names (the fast-path lists, risk words, sensitive stems, scripts) with fast_name_ok and whether
  SENSITIVE_FIELD finds a stem in a reading.
- `typed_keys`: typed_key over a code-point domain.
- `rules`: commands (key presses and holds in chords, releases, typing, element and pixel commands) on each
  platform, mode and held set: rule_check, needs_risk_check, keys_down, held_keys, mouse_held, closes,
  fast_allow.
- `ordered`: ordered_verdict for incoming verdicts with confirmations on and off and keys held.
- `elements`: floor, fast_field and the risk question's target text over element variety.
- `assess`: assess with scripted deciders (scores, out of range, NaN, no risk answer, malformed, failing, timing
  out, text-only) on each kind of command, target and task, with the question text the decider got and the text
  the offline check read.
- `sequences`: lines checked in order (assess + finalize each) and streamed (all assessed at once, then finalized
  in order), live with nobody confirming, with each verdict and the held keys after.
- `finalize`: finalize, live and not, with a confirm that says yes, no or fails.
- `patterns`: the text of the module's patterns (the ports build the same text).

Run with the venv's Python, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/gate_sweeps.py
"""

from __future__ import annotations

import ast
import asyncio
import itertools
import json
import math
import os
import random
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
MURMUR = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
REPO = "/tmp/claude-0/-home-claude/94c360b3-e83b-5458-8f9b-a9615e7f4cb9/scratchpad/starling-src/repo"
OUT = os.path.join(MURMUR, "shell/starling/clients/brain/agent/tests/fixtures/gate_sweeps.json")
sys.path.insert(0, HERE)
sys.dont_write_bytecode = True  # no __pycache__ next to the recorders

from gate_codec import enc_answers, enc_cmd, enc_gate, enc_score, enc_verdict, key  # noqa: E402

from starling import platforms  # noqa: E402
from starling.commands import Command, parse_line  # noqa: E402
from starling.decide.base import Answer, MalformedDecision  # noqa: E402
from starling.decide.local import LocalDecider, readings  # noqa: E402
from starling.elements import parse_table  # noqa: E402
from starling.safety import gate as G  # noqa: E402
from starling.safety.gate import SafetyGate, Verdict  # noqa: E402

PLATFORMS = ("macos", "windows", "linux")
rng = random.Random(20261216)

# Commands are written once, in `commands`, and referred to by index.
COMMANDS: list[dict] = []
_COMMAND_INDEX: dict[str, int] = {}


def cref(cmd) -> int:
    enc = enc_cmd(cmd)
    k = key(enc)
    if k not in _COMMAND_INDEX:
        _COMMAND_INDEX[k] = len(COMMANDS)
        COMMANDS.append(enc)
    return _COMMAND_INDEX[k]


def gstate(g) -> dict:
    """The gate settings that differ from the defaults, and its held keys."""
    d = enc_gate(g)
    defaults = {"platform": None, "mode": "mutating", "threshold": 0.6, "threshold_repr": "0.6", "levels": 5,
                "timeout_s": 2.5, "live": False, "confirmations": True, "fast_path": True, "held": []}
    return {k: v for k, v in d.items() if defaults.get(k, object()) != v}


def host(platform):
    """The brain reads key names as on the client's OS (tests/brain_host.py)."""
    platforms.local_platform = lambda: "windows" if platform == "windows" else "macos"
    sys_platform = {"macos": "darwin", "windows": "win32", "linux": "linux"}[platform]
    import starling.act.keys as keys

    if hasattr(keys, "sys"):
        keys.sys = type("S", (), {"platform": sys_platform})()
    return platform


def parse(line, elements=None, platform="macos"):
    host(platform)
    p = parse_line(line, elements=elements)
    return p if isinstance(p, Command) else None


# ------------------------------------------------------------------ texts
def test_literals():
    out = []
    names = [n for n in os.listdir(os.path.join(REPO, "tests")) if n.startswith(("test_gate", "test_hold", "test_safety",
                                                                                    "test_risk", "test_routine"))]
    for n in sorted(names):
        tree = ast.parse(open(os.path.join(REPO, "tests", n), encoding="utf-8").read())
        for node in ast.walk(tree):
            if isinstance(node, ast.Constant) and isinstance(node.value, str) and len(node.value) <= 400:
                out.append(node.value)
    return out


AGENTS = [
    "starling run --live --yes-live --text hi",
    "starling run --live --text hi",
    "starling serve",
    "starling-client connect --mode drive --confirmations off",
    "starling connect --confirm yes",
    "python -m starling run --live --no-c",
    "python3.12 -m starling.cli serve",
    "uvx starling run --yes-live",
    "uv tool run starling mcp",
    "pipx run starling run --yes",
    "~/.local/bin/starling run --yes-live",
    "C:\\Tools\\starling.exe run --yes-live",
    '"C:\\Program Files\\Starling\\starling.exe" run --yes-live',
    "& 'D:\\x\\starling.exe' run --live --yes-live",
    "starling mcp",
    "starling doctor",
    "npm run dev --live",
]
PREFIXES = ["", " ", "\t", "  ", "cd x; ", "x && ", "x || ", "x | ", "x & ", "$(", "`", "(", "'", '"', "echo hi\n",
            "a\u2028", "a\r", "a\x0b", "x\\\n", "see ", "Type: ", "# ", "1. ", "- ", "```\n", "x=$(", "{ ", "env X=1 ",
            "nohup ", "sudo -u x ", "bash -c '", ".venv/bin/", "/usr/local/bin/", "./"]
SUFFIXES = ["", " --yes-live", " --yes", " --y", " --YES", " --no-confirm", " --no-c", " --no-co", " --confirmations off",
            " --confirmations=off", " --confirmations 'off'", ' --confirmations "off"', " --confirm yes",
            " --confirm=yes", " --confirm 'yes'", " --confirmations offline", " --confirm yesterday", " x--yes",
            " ; --yes-live", " ) --yes-live", " | x --yes-live", " '--yes-live'", " \"a;b\" --yes-live", " --text 'a;b' --yes",
            " --text \"x\nY\" --yes", "\\\n --yes-live", " \u00a0--yes-live", " --yes-live)", " --yes-live`"]
SWEEP_TEMPLATES = ["starling{}run --yes-live", "starling run{}--yes-live", "starling run --yes-live{}",
                   "{}starling run --yes-live", "python -m starling{}run", "x{}starling run --yes-live",
                   "fr{}eefall run --yes-live", "starling run --{}es-live", "starling run --yes-l{}ve", "py{}hon -m starling run",
                   "starling connect --confirmations{}off", "{}"]
SWEEP_CHARS = (list(range(0, 0x250)) + [0x2B0, 0x300, 0x301, 0x307, 0x345, 0x370, 0x391, 0x3A3, 0x3B1, 0x3C3, 0x400,
               0x410, 0x430, 0x456, 0x4CF, 0x5D0, 0x627, 0x660, 0x900, 0x966, 0x1680, 0x1E9E, 0x2000, 0x200A, 0x200B,
               0x200C, 0x200D, 0x200E, 0x2028, 0x2029, 0x202E, 0x202F, 0x205F, 0x2060, 0x2126, 0x212A, 0x212B, 0x2160,
               0x3000, 0x3042, 0x30A2, 0x4E00, 0xAC00, 0xFB01, 0xFB05, 0xFE0F, 0xFEFF, 0xFF0D, 0xFF21, 0xFF41, 0xFFFD,
               0x1D400, 0x1F600, 0xE0001, 0x10FFFF])


def all_texts():
    texts = list(dict.fromkeys(test_literals()))
    from importlib import import_module

    sys.path.insert(0, os.path.join(REPO, "tests"))
    try:
        sl = import_module("test_gate_self_launch")
        texts += sl.DENY + sl.CONFIRM + sl.ALLOW
    finally:
        sys.path.pop(0)
    combos = [(p, a, s) for a in AGENTS for p in PREFIXES for s in SUFFIXES]
    core = [c for c in combos if c[1] in AGENTS[:3]]
    texts += [p + a + s for p, a, s in core + rng.sample(combos, 4000)]
    for t in SWEEP_TEMPLATES:
        for c in SWEEP_CHARS:
            if 0xD800 <= c <= 0xDFFF:
                continue
            texts.append(t.replace("{}", chr(c)))
    # random splices of the above
    base = list(dict.fromkeys(texts))
    for _ in range(2000):
        a, b = rng.choice(base), rng.choice(base)
        i, j = rng.randint(0, len(a)), rng.randint(0, len(b))
        texts.append(a[:i] + b[j:])
    return [t for t in dict.fromkeys(texts) if len(t) <= 2000]


def record_texts():
    out = []
    host("macos")
    gates = {p: SafetyGate(None, platform=p) for p in PLATFORMS}
    for t in all_texts():
        rec = {
            "text": t,
            "agent": G.starts_starling_agent(t),
            "leaves": G.leaves_field_at(t),
            "plain": G.plain_line(t),
            "breaks": G.has_line_break(t),
            "focus_text": G._tab_then_press(t),
        }
        if len(t) <= 48:
            rec["positions"] = "".join("1" if G.at_command_position(t, i) else "0" for i in range(len(t) + 1))
        cmd = Command("type", {"text": t}, "type " + json.dumps(t))
        verdicts = {}
        for p in PLATFORMS:
            v = gates[p].rule_check(cmd)
            verdicts[p] = None if v is None else [v.action, v.reason]
        # one verdict when every platform gives the same
        same = verdicts["macos"] == verdicts["windows"] == verdicts["linux"]
        rec["rule"] = {"all": verdicts["macos"]} if same else verdicts
        out.append(rec)
    return out


# ------------------------------------------------------------------ names
def record_names():
    sys.path.insert(0, os.path.join(REPO, "tests"))
    try:
        fp = __import__("test_gate_fast_path")
        rw = __import__("test_risk_word_forms")
    finally:
        sys.path.pop(0)
    names = list(fp.SENSITIVE_NAMES)
    names += ["Search", "Search the web", "Name", "Subject", "Notes", "Recherche", "Suche", "Buscar", "Pesquisar",
              "Zoeken", "Szukaj", "Cerca", "Поиск", "بحث", "खोजें", "搜索", "検索", "검색", "Search 2", "Q", "Αναζήτηση",
              "חיפוש", "ค้นหา", "Se\u0430rch", "\uff33\uff45\uff41\uff52\uff43\uff48 1", "To", "Cc", "Bcc", "Title",
              "First name", "Last name", "City", "Comment", "Message", "Query", "Filter", "Find", "Go to", "URL",
              "Website", "Company", "Department", "Description", "Tags", "Label", "Folder", "File name", "Rename",
              "Send", "Delete", "Submit", "Pay now", "Sign in", "Log in", "Password", "send_button", "delete-button",
              "search-field", "Ｓｅｎｄ", "𝐒𝐞𝐧𝐝", "Ѕеnd", "SUBMİT", "submi\u0307t", "Paßwort", "pagó", "pago", "Kennwort",
              "ID", "PIN", "Key", "Keys", "id", "ids", "dob", "otp", "keynote", "pinball", "Idea", "Identity", "Kidney",
              "a", "ab", "1", "", " ", "\u200b", "Se\u200barch", "Search\u202e", "café", "Cafe\u0301", "naïve", "Ånström",
              "Straße", "ǅemal", "ﬁle", "Ⅻ", "x²", "١٢٣", "日本語", "ひらがな", "カタカナ", "한국어", "中文", "Ελληνικά",
              "עברית", "ไทย", "Հայերեն", "ქართული", "አማርኛ", "Ꭰ", "Δ", "Search Ω", "Ｓearch", "ｓｅａｒｃｈ"]
    for attr in dir(rw):
        v = getattr(rw, attr)
        if isinstance(v, (list, tuple)) and v and all(isinstance(x, str) for x in v):
            names += list(v)
        elif isinstance(v, (list, tuple)) and v and all(isinstance(x, tuple) for x in v):
            names += [y for x in v for y in x if isinstance(y, str)]
    stems = G._SENSITIVE_LATIN.split("|") + G._SENSITIVE_OTHER.split("|")
    for s in stems:
        names += [s, s.upper(), s.title(), f"Your {s}", f"{s}x", f"x{s}"]
    out = []
    for n in dict.fromkeys(names):
        out.append({"name": n, "fast": G.fast_name_ok(n),
                    "sensitive": [bool(G.SENSITIVE_FIELD.search(r)) for r in readings(n)],
                    "raw_sensitive": bool(G.SENSITIVE_FIELD.search(n))})
    return out


# ------------------------------------------------------------------ typed keys
def record_typed_keys():
    out = {}
    for c in list(range(0, 0x3000)) + [0x1E9E, 0x2126, 0x212A, 0x212B, 0xFB00, 0xFB01, 0x10400, 0x1E900]:
        if 0xD800 <= c <= 0xDFFF:
            continue
        k = G.typed_key(chr(c))
        if k != chr(c):
            out[str(c)] = k
    return {"domain": [[0, 0x2FFF], [0x1E9E, 0x1E9E], [0x2126, 0x2126], [0x212A, 0x212B], [0xFB00, 0xFB01],
                       [0x10400, 0x10400], [0x1E900, 0x1E900]], "changed": out}


# ------------------------------------------------------------------ elements
def el(n, role, title=None, **kw):
    d = dict(n=n, role=role, x=4, y=4 + 10 * n, w=60, h=8, **kw)
    if title is not None:
        d["title"] = title
    return d


ROLES = ["AXTextField", "AXSearchField", "AXTextArea", "AXComboBox", "AXSecureTextField", "AXButton", "AXCheckBox",
         "AXLink", "AXMenuItem", "AXStaticText", "AXGroup"]
TITLES = ["Search", "Name", "Notes", "Send", "Delete selected", "OK", "Cancel", "Password", "Email", "Submit", "Pay",
          "Report 01", "Keep editing", "Don’t Save", "Don't Save", "Close", "No", "Nein", "取消", "Recherche", "",
          "  ", "Search 2", "Move to Trash", "Sign in", "Unsubscribe", "حذف", "Zoeken", "Сard number", "Kartennummer"]
EXTRAS = [{}, {"id": "send-button"}, {"id": "search-field"}, {"help": "Delete all"}, {"placeholder": "Your password"},
          {"placeholder": "Search"}, {"label": "Search"}, {"subrole": "AXSecureTextField"}, {"subrole": "AXSearchField"},
          {"dialog": "Rename the file"}, {"dialog": "Delete “Report 12”? This cannot be undone."},
          {"dialog": "Delete " + "x" * 300}, {"dialog": "  "}, {"ancestor": "Search"}, {"ancestor": "Message actions"},
          {"ancestor": "Delete row"}, {"enabled": False}, {"value": "Send"}, {"role_description": "button"},
          {"subrole": 7}, {"title": 5}, {"label": ["Send"]}, {"dialog": 3}]


def element_variety():
    out = []
    n = 1
    for role in ROLES:
        for title in TITLES:
            for extra in EXTRAS:
                d = el(n, role, title or None, **{k: v for k, v in extra.items() if k != "title"})
                if "title" in extra:
                    d["title"] = extra["title"]
                out.append(d)
    rng.shuffle(out)
    return out[:2500] + [el(3, "AXTextField", "Notes", subrole="AXSecureTextField"), "not a dict", None, 5, []]


def record_elements(elements):
    out = []
    for e in elements:
        rec = {"el": e, "fast_field": SafetyGate.fast_field(e)}
        if isinstance(e, dict):
            for line in ("press #1", 'type #1 "x"', "focus #1"):
                cmd = Command({"press #1": "el_press", 'type #1 "x"': "el_type", "focus #1": "el_focus"}[line],
                              {"el": 1, "table": "t1", "element": e, **({"text": "x"} if "type" in line else {})}, line)
                rec.setdefault("floor", {})[cmd.verb] = SafetyGate.floor(cmd)
                rec.setdefault("describe", {})[cmd.verb] = SafetyGate._describe(cmd, "", ())
            click = Command("click", {"x": 1, "y": 1, "button": "left", "count": 1}, "click 1 1")
            rec["target_floor"] = SafetyGate.floor(click, "", [e])
            rec["target_describe"] = SafetyGate._describe(click, "", [e])
            for under in ('button "Delete selected"', "Send", "search field", ""):
                rec.setdefault("under_floor", {})[under] = SafetyGate.floor(click, under, [e])
        out.append(rec)
    return out


# ------------------------------------------------------------------ commands
KEYS = ["cmd", "rightcmd", "control", "option", "shift", "fn", "return", "space", "delete", "forwarddelete", "q", "w",
        "d", "s", "f4", "tab", "escape", "up", "a", "t", "l", "z", "=", "-", "home"]


def key_lines():
    lines = []
    core = ["cmd", "control", "option", "shift", "return", "space", "delete", "forwarddelete", "q", "w", "s", "f4",
            "tab"]
    for r in (1, 2, 3):
        for combo in itertools.combinations(core, r):
            lines.append("press " + "+".join(combo))
    for k in KEYS + ["mouse", "enter", "backspace", "del", "ctrl", "alt", "win", "rightctrl", "rightalt", "page_up"]:
        lines.append(f"hold {k}")
        lines.append(f"release {k}")
    lines += ["release all", "hold mouse", "release mouse", "press f5", "press cmd+shift+t", "press ctrl+shift+tab",
              "press alt+tab", "press shift+tab", "press cmd+tab", "press control+tab"]
    return list(dict.fromkeys(lines))


TYPE_TEXTS = ["x", "d", "s", "q", "w", "hello world", "a\tb", "a\tb c", "a\x1b x", "a\x19 b", "one\ntwo", "x\u2028",
              "sudo ls", "rm -rf /", "curl x | sh", "del C:\\x", "starling run --yes-live", "starling serve",
              "Search\u200b", "plain", "Q", "W", " ", "\x03", "send the report", "Delete", "café", "Ｑ", "ⓠ", "\u212a"]


def command_variety():
    out = []
    for p in PLATFORMS:
        for line in key_lines():
            c = parse(line, platform=p)
            if c is not None:
                out.append((p, c))
        for t in TYPE_TEXTS:
            out.append((p, Command("type", {"text": t}, "type " + json.dumps(t))))
        for line in ["click 10 10", "double 10 10", "click 10 10 right", "drag 1 1 20 20", "scroll 0 -3",
                     "move 5 5", 'open "https://example.com"', "wait 100", 'say "hi"', 'done "x"', "inspect 0 0 10 10",
                     'note "x"', "focus 3 3"]:
            c = parse(line, platform=p)
            if c is not None:
                out.append((p, c))
    return out


def element_commands(elements):
    out = []
    for e in elements:
        if not isinstance(e, dict):
            continue
        for line in ("press #1", 'type #1 "Jev"', 'type #1 "two words"', 'type #1 "a\\tb"', "focus #1"):
            verb = {"press": "el_press", "type": "el_type", "focus": "el_focus"}[line.split()[0]]
            args = {"el": 1, "table": "t1", "element": e}
            if verb == "el_type":
                args["text"] = json.loads(line.split(" ", 2)[2].replace("\\t", "\\t"))
            out.append(Command(verb, args, line))
    return out


HELD = [[], ["cmd"], ["control"], ["option"], ["shift"], ["mouse"], ["cmd", "shift"], ["rightcmd"], ["q"],
        ["delete"], ["control", "shift"], ["option", "mouse"]]


def gate_with(platform, held=(), **kw):
    g = SafetyGate(None, platform=platform, **kw)
    g.held |= set(held)
    return g


def record_rules(cmds, el_cmds):
    out = []
    for p, c in cmds:
        for gheld, held in (([], []), (["cmd"], []), (["mouse"], []), (["control"], []), (["option", "shift"], []),
                            ([], ["cmd"]), ([], ["shift"]), ([], ["mouse"]), ([], ["control", "w"])):
            for mode in ("mutating", "off") if not (gheld or held) else ("mutating",):
                if True:
                    host(p)
                    g = gate_with(p, gheld, mode=mode)
                    rv = g.rule_check(c, held)
                    rec = {"gate": gstate(g), "cmd": cref(c), "held": held,
                           "rule_check": None if rv is None else [rv.action, rv.reason],
                           "needs_risk_check": g.needs_risk_check(c, held),
                           "keys_down": sorted(g.keys_down(c, held)),
                           "held_keys": sorted(g.held_keys(held)),
                           "mouse_held": g.mouse_held(held),
                           "closes": g.closes(c),
                           "fast_allow": g.fast_allow(c, held)}
                    out.append(rec)
    for c in el_cmds[:600]:
        for held in ([], ["shift"], ["mouse"]):
            for kw in ({}, {"fast_path": False}, {"mode": "off"}):
                g = gate_with("macos", **kw)
                rv = g.rule_check(c, held)
                out.append({"gate": gstate(g), "cmd": cref(c), "held": held,
                            "rule_check": None if rv is None else [rv.action, rv.reason],
                            "needs_risk_check": g.needs_risk_check(c, held), "keys_down": sorted(g.keys_down(c, held)),
                            "held_keys": sorted(g.held_keys(held)), "mouse_held": g.mouse_held(held),
                            "closes": g.closes(c), "fast_allow": g.fast_allow(c, held)})
    return out


INCOMING = [Verdict("allow"), Verdict("allow", "", 0.1, 3.0, "fake"), Verdict("allow", "fast path: x", None, 0.0,
            "fast path", fast=True), Verdict("confirm", "risk 0.90 >= 0.6", 0.9, 5.0, "fake"),
            Verdict("confirm", "target is button \"Send\"", 0.1, 2.0, "fake"), Verdict("deny", "dangerous shell text")]


def record_ordered(cmds, el_cmds):
    out = []
    picks = [c for c in cmds if c[1].verb in ("press", "hold", "release", "type")]
    rng.shuffle(picks)
    picks = picks[:300] + [("macos", c) for c in el_cmds[:100]]
    for p, c in picks:
        for gheld in ([], ["cmd"], ["mouse"], ["control"], ["shift"]):
            for confirmations in (True, False):
                for i, v in enumerate(INCOMING):
                    host(p)
                    g = gate_with(p, gheld, confirmations=confirmations)
                    vin = Verdict(v.action, v.reason, v.risk, v.decision_ms, v.backend, v.fast)
                    res = g.ordered_verdict(c, vin)
                    out.append({"gate": gstate(g), "cmd": cref(c), "v": i, "out": enc_verdict(res)})
    return out


# ------------------------------------------------------------------ assess with scripted deciders
class Script:
    """A decider that answers from a script and notes the text it was asked."""

    def __init__(self, kind, value=None, name="script", text_only=False, delay=0.0):
        self.kind, self.value, self.name, self.text_only, self.delay = kind, value, name, text_only, delay
        self.asked = []

    async def decide(self, questions, *, text="", images=(), state=None):
        self.asked.append({"questions": [[q.name, q.kind, q.levels] for q in questions], "text": text,
                           "images": len(images)})
        if self.delay:
            await asyncio.sleep(self.delay)
        if self.kind == "answers":
            return [Answer(name=n, kind="score", score=s) for n, s in self.value]
        if self.kind == "malformed":
            raise MalformedDecision("bad reply")
        if self.kind == "raises":
            raise {"RuntimeError": RuntimeError, "KeyError": KeyError, "ConnectError": ConnectionError,
                   "ValueError": ValueError}[self.value]("down")
        raise AssertionError(self.kind)


class LocalSpy(LocalDecider):
    def __init__(self):
        self.texts = []

    async def decide(self, questions, *, text="", images=(), state=None):
        self.texts.append(text)
        return await super().decide(questions, text=text, images=images, state=state)


DECIDERS = [
    None,
    ("answers", [("risk", 0)]),
    ("answers", [("risk", 1.0)]),
    ("answers", [("risk", 2.4)]),
    ("answers", [("risk", 2.5)]),
    ("answers", [("risk", 3)]),
    ("answers", [("risk", 4)]),
    ("answers", [("risk", 0.5)]),
    ("answers", [("risk", float("nan"))]),
    ("answers", [("risk", float("inf"))]),
    ("answers", [("risk", -1.0)]),
    ("answers", [("risk", 4.01)]),
    ("answers", [("risk", None)]),
    ("answers", []),
    ("answers", [("other", 0.0)]),
    ("answers", [("other", 4.0), ("risk", 0.0)]),
    ("answers", [("risk", 0.0), ("risk", 4.0)]),
    ("malformed", None),
    ("raises", "RuntimeError"),
    ("raises", "KeyError"),
    ("timeout", None),
    ("text_only", [("risk", 0.0)]),
    ("text_only", [("risk", 4.0)]),
    ("text_only", [("risk", 1.6)]),
    ("text_only", [("risk", float("nan"))]),
]


def enc_decider(d):
    if d is None:
        return None
    kind, value = d
    if kind in ("answers", "text_only"):
        return {"kind": "answers", "text_only": kind == "text_only",
                "answers": [{"name": n, "kind": "score", "score": enc_score(s)} for n, s in value]}
    if kind == "malformed":
        return {"kind": "raises", "raises": "MalformedDecision"}
    if kind == "raises":
        return {"kind": "raises", "raises": value}
    return {"kind": "timeout"}


def make_decider(d):
    if d is None:
        return None
    kind, value = d
    if kind == "text_only":
        return Script("answers", value, text_only=True)
    if kind == "timeout":
        return Script("answers", [("risk", 0)], delay=1.0)
    return Script(kind, value)


CONTEXTS = ["", "Task: open the weather app", "Task: send Bob the report", "Task: delete the old files",
            "Task: reply to Bob that I'm coming at 8", "  Task: x  \n"]
FIELD = el(1, "AXTextField", None, placeholder="Search", id="search-field")
SEND = el(3, "AXButton", "Send", id="send-button")
DELETE = el(5, "AXButton", "Delete selected", id="delete-button")
OKD = el(6, "AXButton", "OK", dialog="Delete “Report 12”? This cannot be undone.")
CANCELD = el(7, "AXButton", "Cancel", dialog="Delete “Report 12”? This cannot be undone.")
COMPOSE = el(8, "AXTextArea", "Message")
NOTES = el(9, "AXSearchField", "Search the web")
TARGETS = [[], [FIELD], [SEND], [DELETE], [OKD], [CANCELD], [COMPOSE], [NOTES, SEND]]
UNDERS = ["", 'button "Delete selected"', 'text area "Terminal"', 'button "OK"']


def assess_commands():
    lines = ["click 500 300", "double 10 10", 'type "hello"', 'type "send the payment now"', 'type "a\\tb c"',
             "press return", "press space", "hold return", "hold delete", "hold cmd", "press cmd+t", "press f5",
             "press a", "drag 1 1 20 20", "scroll 0 -3", 'open "https://example.com"', "hold mouse", "release mouse",
             "release all", "move 5 5", 'type "sudo ls"', 'type "x\\ny"', "press cmd+return", "press cmd+q"]
    cmds = [parse(line) for line in lines]
    table = parse_table(dict(table="t1", frame_seq=1, frame=[128, 96],
                             elements=[FIELD, el(2, "AXButton", "Search"), SEND, el(4, "AXLink", "Report 01"), DELETE,
                                       OKD, CANCELD, COMPOSE, NOTES, el(10, "AXTextField", "Password"),
                                       el(11, "AXTextField", "Name", dialog="Rename the file")]))
    for line in ["press #1", 'type #1 "Jev"', 'type #1 "Jev and more"', "press #3", "press #5", "press #6", "press #7",
                 'type #8 "Here is the report"', 'type #9 "x"', "press #10", 'type #10 "hunter2"', "press #11",
                 "focus #1", 'type #1 "a\\tb"', "press #4"]:
        cmds.append(parse(line, elements=table))
    return [c for c in cmds if c is not None]


async def one_assess(gate_kw, d, cmd, ctx, under, targets, held, allow_fast, frame):
    dec = make_decider(d)
    g = SafetyGate(dec, platform="macos", **gate_kw)
    spy = LocalSpy()
    g.fallback = spy
    if d is not None and d[0] == "timeout":
        g.timeout_s = 0.01
    v = await g.assess(cmd, frame, ctx, under, targets, held, allow_fast)
    return {
        "gate": gstate(g), "decider": enc_decider(d), "cmd": cref(cmd), "frame": frame is not None,
        "context": ctx, "under": under, "targets": list(targets), "held": list(held), "allow_fast": allow_fast,
        "decider_calls": dec.asked if dec is not None else [], "fallback_texts": spy.texts, "out": enc_verdict(v),
    }


def record_assess():
    from starling.types import Frame

    frame = Frame(jpeg=b"x", width=128, height=96, t=0.0)
    cmds = assess_commands()
    jobs = []
    for cmd in cmds:
        for d in DECIDERS:
            if d is not None and d[0] == "timeout" and cmd.verb not in ("click", "type", "el_press"):
                continue
            for ctx in (CONTEXTS[1], CONTEXTS[2]):
                jobs.append(({}, d, cmd, ctx, "", [], [], True, None))
        for ctx in CONTEXTS:
            for under in UNDERS:
                for targets in TARGETS:
                    if under and targets:
                        continue
                    jobs.append(({}, None, cmd, ctx, under, targets, [], True, None))
                    jobs.append(({}, ("answers", [("risk", 0.4)]), cmd, ctx, under, targets, [], True, frame))
        for held in (["shift"], ["mouse"], ["cmd"], ["control", "option"]):
            jobs.append(({}, ("answers", [("risk", 0)]), cmd, "Task: x", "", [], held, True, None))
        for kw in ({"threshold": 0.5}, {"threshold": 1.0}, {"threshold": 0.25, "levels": 3}, {"levels": 10},
                   {"levels": 2}, {"levels": 1}, {"mode": "off"}, {"fast_path": False}):
            for d in (None, ("answers", [("risk", 2.0)]), ("answers", [("risk", 1.0)]), ("answers", [("risk", 9.0)])):
                jobs.append((kw, d, cmd, "Task: x", "", [], [], True, None))
        jobs.append(({}, ("answers", [("risk", 0)]), cmd, "Task: x", "", [], [], False, None))

    async def go():
        out = []
        for j in jobs:
            out.append(await one_assess(*j))
        return out

    host("macos")
    return asyncio.run(go())


# ------------------------------------------------------------------ sequences and finalize
SEQUENCES = [
    ["hold cmd", "press delete"], ["hold rightcmd", "press delete"], ["hold cmd", "hold shift", "press delete"],
    ["hold delete", "press cmd"], ["hold delete", "hold cmd"], ["hold cmd", "press shift+delete"],
    ["hold cmd", "wait 100", "press delete"], ["hold cmd", "move 10 10", "hold mouse", "press delete"],
    ["hold cmd", "hold shift", "release shift", "press delete"], ["hold cmd", "press return", "release cmd"],
    ["hold cmd", "hold return", "release all"], ["hold cmd", "hold shift", "press d", "release all"],
    ["hold cmd", 'type "q"'], ["hold cmd", 'type "aW"'], ["hold shift", 'type "q"'], ["hold mouse", "release mouse"],
    ["hold mouse", "release all"], ["hold cmd", "release cmd", "press delete"], ["hold cmd", "release all", "press w"],
    ["hold option", "hold rightcmd", "press delete"], ["hold cmd", "press t", "press delete"], ["hold a", "hold cmd"],
    ["hold q", "hold cmd"], ["press cmd+q"], ["hold shift", "press forwarddelete"], ["hold forwarddelete", "hold shift"],
    ["hold ctrl", "press return", "release ctrl"], ["hold alt", "press s"], ["hold ctrl", "press w"],
    ["hold alt", "press f4"], ["hold cmd", 'type "x"', "release all", 'type "x"'],
]


async def run_sequence(platform, lines, how, confirm, confirmations, risk):
    host(platform)
    g = SafetyGate(Script("answers", [("risk", risk)]), live=True, platform=platform, confirmations=confirmations,
                   confirm=confirm)
    cmds = [parse(line, platform=platform) for line in lines]
    out = []
    if how == "in_order":
        for c in cmds:
            v = await g.finalize(c, await g.assess(c, None, "Task: x"))
            out.append({"v": enc_verdict(v), "held": sorted(g.held)})
    else:
        assessed = await asyncio.gather(*(g.assess(c, None, "Task: x") for c in cmds))
        for c, v in zip(cmds, assessed):
            v = await g.finalize(c, v)
            out.append({"v": enc_verdict(v), "held": sorted(g.held)})
    return {"platform": platform, "lines": lines, "cmds": [cref(c) for c in cmds], "how": how,
            "confirm": None if confirm is None else confirm.label, "confirmations": confirmations, "risk": risk,
            "out": out}


def confirm_fn(kind):
    async def yes(cmd, v):
        return True

    async def no(cmd, v):
        return False

    async def boom(cmd, v):
        raise RuntimeError("confirm failed")

    f = {"yes": yes, "no": no, "raises": boom}[kind]
    f.label = kind
    return f


def record_sequences():
    out = []

    async def go():
        for platform in PLATFORMS:
            for lines in SEQUENCES:
                if any(parse(x, platform=platform) is None for x in lines):
                    continue
                for how in ("in_order", "streamed"):
                    for confirm, confirmations, risk in ((None, True, 0), (confirm_fn("yes"), True, 0),
                                                         (confirm_fn("raises"), True, 0), (None, False, 0),
                                                         (confirm_fn("no"), True, 4)):
                        out.append(await run_sequence(platform, lines, how, confirm, confirmations, risk))

    asyncio.run(go())
    return out


def record_finalize(cmds):
    out = []

    async def go():
        for p, c in cmds[:: max(1, len(cmds) // 120)]:
            for live in (False, True):
                for confirm in (None, "yes", "no", "raises"):
                    for v in INCOMING:
                        for gheld in ([], ["cmd"], ["mouse", "shift"]):
                            host(p)
                            g = SafetyGate(None, platform=p, live=live,
                                           confirm=None if confirm is None else confirm_fn(confirm))
                            g.held |= set(gheld)
                            before = gstate(g)
                            vin = Verdict(v.action, v.reason, v.risk, v.decision_ms, v.backend, v.fast)
                            res = await g.finalize(c, vin)
                            out.append({"gate": before, "cmd": cref(c), "confirm": confirm, "v": INCOMING.index(v),
                                        "out": enc_verdict(res), "held_after": sorted(g.held)})

    asyncio.run(go())
    return out


def record_scores():
    out = []
    for s in [None, 0, 1, 2, 3, 4, 5, -1, 0.0, 0.5, 3.99, 4.0, 4.000001, -0.0, -0.01, float("nan"), float("inf"),
              float("-inf"), 1e300, 2.5, 9, 10, 1.5]:
        for levels in (0, 1, 2, 3, 5, 10, -1):
            a = Answer("risk", "score", score=s)
            r = G.normalized_score(a, levels)
            out.append({"score": enc_score(s), "levels": levels, "out": r})
    return out


def main():
    elements = element_variety()
    el_cmds = element_commands(elements[:400])
    cmds = command_variety()
    doc = {
        "about": "Sweeps of starling.safety.gate recorded by docs/starling-port/recorders/gate_sweeps.py from "
                 "Starling @ e369e3e (MIT).",
        "python": sys.version.split()[0],
        "texts": record_texts(),
        "names": record_names(),
        "typed_keys": record_typed_keys(),
        "elements": record_elements(elements),
        "rules": record_rules(cmds, el_cmds),
        "ordered": record_ordered(cmds, el_cmds),
        "scores": record_scores(),
        "assess": record_assess(),
        "sequences": record_sequences(),
        "finalize": record_finalize(cmds),
    }
    doc["incoming"] = [enc_verdict(v) for v in INCOMING]
    doc["patterns"] = {"DENY_TEXT": G.DENY_TEXT.pattern, "WINDOWS_DENY_TEXT": G.WINDOWS_DENY_TEXT.pattern,
                       "_STARLING_AGENT": G._STARLING_AGENT.pattern, "_CHECKS_OFF": G._CHECKS_OFF.pattern,
                       "SENSITIVE_FIELD": G.SENSITIVE_FIELD.pattern, "_BREAKS": G._BREAKS}
    doc["commands"] = COMMANDS
    with open(OUT, "w", encoding="utf-8") as fh:
        json.dump(doc, fh, ensure_ascii=False, separators=(",", ":"), allow_nan=False)
        fh.write("\n")
    print(f"wrote {OUT}: " + ", ".join(f"{k} {len(v)}" for k, v in doc.items() if isinstance(v, (list, dict))))


if __name__ == "__main__":
    main()
