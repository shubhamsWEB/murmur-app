"""Records what starling/live/ (Starling @ e369e3e, MIT) does, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/live.json:

- base: PRICES and the other price tables; Usage total/cost/add; resample_pcm16 over rate pairs and PCM lengths
  (odd byte counts, one byte, empty); voiced over tones, noise, silence and thresholds.
- resolve: words(); candidate_text/describe/score_candidate; match_ax over targets x candidate sets x thresholds;
  ProviderGrounder.locate (prompt, frame, reply -> point) for the grid and the pixel spaces; Resolver.find with a
  scripted AX query, chooser and grounder (no waiting: wait_s=0).
- wire: OpenAI Realtime and Qwen Omni url/session_update, scripted sends (frames, crops, audio, text, tool results)
  recorded as the exact text frames sent; their events() over scripted server frames (bad JSON, non-dicts, close
  codes); Gemini Live's events() over scripted session messages, usage_from of both, send paths.
- agent: act_failed / _trailing_group over statuses; diff_box over JPEG pairs (with Pillow's decoded gray pixels, for
  the Swift port whose JPEG codec is the client's); _crop boxes and notes; the frames loop of
  test_openai_crops_keep_a_full_screen_in_context; LiveAgent tool calls and events against a stub session (results,
  what it emitted and acted, trace, metrics, refs) and summary().

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/live.py
"""

from __future__ import annotations

import array
import asyncio
import base64
import contextlib
import json
import math
import random
from io import BytesIO
from pathlib import Path
from unittest.mock import AsyncMock, Mock

from PIL import Image, ImageDraw

from starling.capture.ring import FrameRing
from starling.decide.base import Answer
from starling.live import TOOLS, LIVE_PROMPT, make_backend
from starling.live import agent as agent_mod
from starling.live import base as base_mod
from starling.live import gemini as gemini_mod
from starling.live import openai as openai_mod
from starling.live import resolve as resolve_mod
from starling.live.agent import LiveAgent, _trailing_group, act_failed, diff_box, voiced
from starling.live.base import PRICES, LiveEvent, Usage, resample_pcm16
from starling.live.fake import FakeLiveBackend
from starling.live.gemini import GeminiLiveBackend
from starling.live.openai import OpenAIRealtimeBackend
from starling.live.qwen import QwenOmniBackend
from starling.live.resolve import Found, ProviderGrounder, Resolver, match_ax
from starling.providers.base import ProviderError
from starling.types import Frame

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/live.json"
rng = random.Random(20261216)


def b64(b: bytes) -> str:
    return base64.b64encode(b).decode()


def exc(e: BaseException) -> dict:
    return {"error": type(e).__name__, "message": str(e)}


def no_nan(v):
    """NaN and the infinities as null: the ports' JSON values cannot hold them (Python's args dict can)."""
    if isinstance(v, float) and not math.isfinite(v):
        return None
    if isinstance(v, dict):
        return {k: no_nan(x) for k, x in v.items()}
    if isinstance(v, list):
        return [no_nan(x) for x in v]
    return v


def ev_dict(e: LiveEvent) -> dict:
    return {
        "kind": e.kind,
        "text": e.text,
        "final": e.final,
        "call_id": e.call_id,
        "name": e.name,
        "args": no_nan(e.args),
        "audio": b64(e.audio),
        "active": e.active,
        "usage": None if e.usage is None else dict(e.usage.__dict__),
    }


# --------------------------------------------------------------------------------------------------------- base
def pcm(samples) -> bytes:
    return array.array("h", samples).tobytes()


def tone(seconds, amp=0.3, rate=24000, freq=220):
    return pcm(int(amp * 32767 * math.sin(2 * math.pi * freq * i / rate)) for i in range(int(seconds * rate)))


base = {
    "prices": [[m, list(p.items())] for m, p in PRICES.items()],
    "decisions_per_m_input": base_mod.DECISIONS_PER_M_INPUT,
    "stt_per_min": list(base_mod.STT_PER_MIN.items()),
    "default_live": __import__("starling.live", fromlist=["DEFAULT_LIVE"]).DEFAULT_LIVE,
    "live_vendors": list(__import__("starling.live", fromlist=["LIVE_VENDORS"]).LIVE_VENDORS.items()),
}

usages = []
for i in range(60):
    vals = [rng.choice([0, 1, 7, rng.randrange(0, 10**4), rng.randrange(0, 10**8)]) for _ in range(5)]
    other = [rng.randrange(0, 10**6) for _ in range(5)]
    u = Usage(*vals)
    o = Usage(*other)
    costs = {m: u.cost(m) for m in [*PRICES, "unknown-model", ""]}
    tot = u.total()
    u.add(o)
    usages.append({"usage": vals, "other": other, "costs": costs, "total": tot, "added": list(u.__dict__.values())})
base["usage"] = usages

resample = []
rate_pairs = [(24000, 16000), (16000, 24000), (48000, 16000), (44100, 24000), (8000, 24000), (24000, 24000),
              (16000, 16000), (22050, 16000), (24000, 8000), (11025, 44100), (24000, 7), (30, 2400), (24000, 23999)]
for src, dst in rate_pairs:
    for n in (0, 1, 2, 3, 5, 17, 64, 301):
        samples = [rng.randrange(-32768, 32768) for _ in range(n)]
        raw = pcm(samples)
        for extra in ((b"",) if n else (b"", b"\x01")) + ((b"\x7f",) if n in (3, 17) else ()):
            data = raw + extra
            try:
                out = {"out": b64(resample_pcm16(data, src, dst))}
            except Exception as e:  # noqa: BLE001
                out = exc(e)
            resample.append({"pcm": b64(data), "src": src, "dst": dst, **out})
t = tone(0.1)
resample.append({"pcm": b64(t), "src": 24000, "dst": 16000, "out": b64(resample_pcm16(t, 24000, 16000))})
base["resample"] = resample

voiced_cases = []
inputs = [b"", b"\x01", tone(0.04), tone(0.04, amp=0.005), tone(0.2), b"\0" * 1920, b"\0" * 9601,
          tone(0.01, amp=0.0105), tone(0.01, amp=0.0095), pcm([32767, -32768] * 3000), pcm([100] * 7)]
for _ in range(30):
    n = rng.choice([1, 2, 3, 4, 5, 9, 100, 1200, 2399, 2400, 2401, 5000])
    amp = rng.choice([1, 50, 300, 330, 400, 3000, 32767])
    inputs.append(pcm(rng.randrange(-amp, amp + 1) for _ in range(n)) + (b"\x09" if rng.random() < 0.2 else b""))
THRESHOLDS = (0.01, 0.0, 0.001, 0.05, 0.5, 1.0)
for data in inputs:
    voiced_cases.append({"pcm": b64(data), "thresholds": THRESHOLDS, "out": [voiced(data, th) for th in THRESHOLDS]})
base["voiced"] = voiced_cases

# ------------------------------------------------------------------------------------------------------ resolve
FIXTURE = [
    dict(role="AXStaticText", value="Fixture", x=907, y=526, w=54, h=20),
    dict(role="AXTextField", placeholder="Search", id="search-field", x=907, y=558, w=259, h=20),
    dict(role="AXButton", label="Search", id="search-button", x=1172, y=558, w=57, h=20),
    dict(role="AXStaticText", id="result-label", value="Results for Jev", x=907, y=590, w=120, h=15),
    dict(role="AXButton", title="Jev result 1", id="result-1", x=907, y=612, w=90, h=16),
    dict(role="AXButton", title="Jev result 2", id="result-2", x=907, y=632, w=90, h=16),
    dict(role="AXButton", title="Jev result 3", id="result-3", x=907, y=652, w=90, h=16),
]
MAIL = [
    dict(role="AXButton", title="Send", x=10, y=10, w=40, h=20),
    dict(role="AXButton", title="Send", x=200, y=10, w=40, h=20, layer="sheet"),
    dict(role="AXButton", title="Send later", x=60, y=10, w=60, h=20),
    dict(role="AXMenuItem", title="Send Again", x=10, y=100, w=80, h=18, layer="menu"),
    dict(role="AXTextField", label="To", x=10, y=40, w=300, h=20, value="bob@example.com"),
    dict(role="AXTextArea", label="Message body", x=10, y=70, w=300, h=200),
    dict(role="AXCheckBox", title="Remember me", x=10, y=300, w=20, h=20),
    dict(role="AXLink", title="Forgot password?", x=40, y=300, w=100, h=16),
    dict(role="AXTab", title="Inbox", x=0, y=0, w=60, h=20),
    dict(role="AXRadioButton", title="Sent", x=60, y=0, w=60, h=20),
    dict(role="AXGroup", title="Toolbar", x=0, y=0, w=1000, h=40),
    dict(role="AXImage", label="avatar", x=900, y=5, w=30, h=30),
    dict(role="AXButton", title="Hidden", x=0, y=0, w=0, h=20),
    dict(role="AXButton", title="Flat", x=0, y=0, w=20, h=-1),
    dict(role="AXCell", value="Row one", x=10, y=400, w=200, h=20),
    dict(role="AXCell", value="Row two", x=10, y=420, w=200, h=20),
    dict(role="AXCell", value="Row three", x=220, y=403, w=200, h=20),
    dict(role="AXRow", title="Rows", x=10, y=399, w=410, h=60),
    dict(role="AXMenuBarItem", title="File", x=0, y=0, w=30, h=20),
    dict(role="AXPopUpButton", title="Font size", x=500, y=50, w=80, h=20),
    dict(role="AXComboBox", placeholder="Search mail", x=600, y=50, w=200, h=20),
    dict(role="AXSearchField", placeholder="Filter", id="filter", x=600, y=80, w=200, h=20.5),
    dict(role="AXDisclosureTriangle", title="Details", x=5.5, y=500.25, w=10, h=10),
    dict(title="No role", x=50, y=50, w=10, h=10),
    dict(role="AXButton", title=7, label=None, id=True, x=1, y=2, w=3, h=4),
    dict(role="AXStaticText", value="Größe ÄÖÜ café", x=3, y=600, w=100, h=20),
    dict(role="AXButton", label="Ｓｅｎｄ ＫＥＬＶＩＮ", x=3, y=630, w=100, h=20),
]
DUPES = [dict(role=r, title=f"Item {i}", x=(i % 3) * 50, y=(i // 3) * 7.9, w=40, h=10, **({"layer": "popover"} if i == 4 else {}))
         for i, r in enumerate(["AXButton", "AXButton", "AXStaticText", "AXButton", "AXCell", "AXCell", "AXCell", "AXButton"])]
SETS = {"fixture": FIXTURE, "mail": MAIL, "dupes": DUPES, "empty": []}
TARGETS = [
    "search field", "the Search button", "second result", "the second result in the list", "last result",
    "send button", "Send", "the send button", "send later", "send again menu", "first cell", "second row", "third row",
    "last row", "the to field", "message body", "body box", "remember me checkbox", "forgot password link",
    "inbox tab", "sent tab", "toolbar", "avatar image", "hidden button", "flat", "file menu", "font size menu",
    "search mail bar", "filter input", "details", "no role", "7", "true", "größe", "Größe", "café", "send kelvin",
    "", "the", "button", "field", "first", "last", "10th item", "item", "fifth item", "first item", "second item",
    "third button", "the 2nd button please", "results", "jev", "Jev result", "jevs", "results for jev", "fixture",
    "click the search", "press", "tab", "menu", "link", "checkbox", "searchbox", "textbox", "input", "bar", "box",
    "Item 4", "item 0", "items", "sss", "class", "glasses", "buses", "row", "rows", "a", "ab", "abc", "abcs",
    "İstanbul", "ǅ", "ﬁle", "ⅰ", "x²", "① result", "result ①", "second-result", "second_result", "SECOND RESULT",
]
resolve = {
    "words": [{"text": s, "out": resolve_mod.words(s)} for s in TARGETS + [
        "Hello, World!", "a1b2 C3", "dresses mess", "kiss ss s", "ÀBÇ", "K", "İ", "İi", "ß", "Σσς",
        "tabs\ttabs\nnew", "x" * 50 + "s", "1st 2nd", "'quoted' \"double\"", "émoji 😀 ok"]],
    "constants": {
        "text_roles": sorted(resolve_mod.TEXT_ROLES), "button_roles": sorted(resolve_mod.BUTTON_ROLES),
        "role_words": {k: sorted(v) for k, v in resolve_mod.ROLE_WORDS.items()},
        "ordinals": resolve_mod.ORDINALS, "stop": sorted(resolve_mod.STOP),
        "interactive": sorted(resolve_mod.INTERACTIVE), "ax_poll_s": resolve_mod.AX_POLL_S,
    },
    "candidates": [], "match": [],
}
for name, cands in SETS.items():
    for c in cands:
        resolve["candidates"].append({"c": c, "text": resolve_mod.candidate_text(c), "describe": resolve_mod.describe(c)})
for name in ("fixture", "mail", "dupes"):
    for target in TARGETS:
        toks = resolve_mod.words(target)
        roles = None
        for tk in toks:
            if tk in resolve_mod.ROLE_WORDS:
                roles = (roles or set()) | resolve_mod.ROLE_WORDS[tk]
        content = [tk for tk in toks if tk not in resolve_mod.STOP and tk not in resolve_mod.ORDINALS and tk not in resolve_mod.ROLE_WORDS]
        scores = [resolve_mod.score_candidate(content, roles, c) for c in SETS[name]]
        for th in (0.5, 0.0, 0.3, 0.9, 1.0):
            m = match_ax(target, SETS[name], th)
            resolve["match"].append({"set": name, "target": target, "threshold": th, "scores": scores if th == 0.5 else None,
                                     "out": None if m is None else [SETS[name].index(m[0]), m[1]]})
for target in ("second result", "x"):
    resolve["match"].append({"set": "empty", "target": target, "threshold": 0.5, "scores": [], "out": match_ax(target, [], 0.5)})


def type_error_case(cands, target):
    try:
        return {"out": match_ax(target, cands)}
    except Exception as e:  # noqa: BLE001
        return exc(e)


resolve["match_errors"] = [
    {"cands": cands, "target": target, **type_error_case(cands, target)}
    for cands, target in [
        ([dict(role="AXButton", title="Go", x=1, y=2, w="3", h=4)], "go"),
        ([dict(role="AXButton", title="Go", x=1, y=2, w=None, h=4)], "go"),
        ([dict(role="AXButton", title="Go", x=1, y=2, w=3, h=4.5)], "go"),
        ([dict(role="AXButton", title="Go", y=2, w=3, h=4)], "go"),
        ([dict(role="AXButton", title="Go", x=1, w=3, h=4), dict(role="AXButton", title="Go", x=1, y=5, w=3, h=4)], "second go"),
    ]
]


# Grounder
class StubProvider:
    def __init__(self, space, reply, timing=None):
        if space is not None:
            self.coordinate_space = space
        self.reply, self.timing, self.msgs, self.images, self.max_tokens = reply, timing, None, None, None

    async def stream(self, msgs, images=None, max_tokens=0):
        self.msgs, self.images, self.max_tokens = msgs, images, max_tokens
        for part in self.reply:
            yield part


def grounder(provider):
    g = ProviderGrounder.__new__(ProviderGrounder)
    g.provider, g.calls, g.input_tokens, g.output_tokens, g.name, g.spec = provider, 0, 0, 0, "stub", "stub"
    return g


class Timing:
    input_tokens = 11
    output_tokens = None


grounds = []
replies = [["click 500 500"], ["click 0 0"], ["click 1000 1000"], ["click 999 999"], ["click 1001 5"],
           ["Sure.\n", "click 12 ", "34\n"], ['say "not found"'], [""], ["double 10 20"], ["move 400 300"],
           ["scroll 10 10 0 5"], ["drag 1 2 3 4"], ["click #3"], ["click 10.5 20.7"], ["```\nclick 5 6\n```"],
           ["press enter\nclick 7 8"], ["click -5 10"], ["right 30 40"], ["click 300 200 extra"],
           ["  click 250 750  "], ["CLICK 9 9"], ["tap 9 9"], ["click 9"], ["click 9 9\nclick 1 1"]]
for space in ("norm1000", "pixels", None, "weird"):
    for w, h in ((1000, 800), (1280, 831), (333, 777), (1, 1)):
        for reply in replies:
            p = StubProvider(space, reply, Timing() if reply == ["click 0 0"] else None)
            g = grounder(p)
            frame = Frame(b"j", w, h, 0.0)
            try:
                out = {"out": asyncio.run(g.locate("the Search button", frame))}
            except Exception as e:  # noqa: BLE001
                out = exc(e)
            grounds.append({"space": space, "w": w, "h": h, "reply": reply,
                            "messages": [[m.role, m.content] for m in p.msgs], "max_tokens": p.max_tokens,
                            "calls": g.calls, "input_tokens": g.input_tokens, "output_tokens": g.output_tokens, **out})
resolve["grounder"] = grounds


# Resolver.find with no waiting
class Chooser:
    def __init__(self, answer):
        self.answer, self.questions = answer, []

    async def decide(self, qs, **kw):
        self.questions.append(qs)
        if isinstance(self.answer, Exception):
            raise self.answer
        return self.answer


class StubGrounder:
    name = "stub-g"

    def __init__(self, point):
        self.point, self.calls = point, []

    async def locate(self, target, frame):
        self.calls.append([target, frame.width])
        if isinstance(self.point, Exception):
            raise self.point
        return self.point


def ans(choice=None, probabilities=None, confidence=None, probability=None):
    a = Answer("target", "choice")
    a.choice, a.probabilities, a.confidence, a.probability = choice, (None if probabilities is None else dict(probabilities)), confidence, probability
    return a


CHOICE_CANDS = [dict(role="AXButton", title="OK", x=10, y=17, w=30, h=10),
                dict(role="AXTextField", label="Name", value="A long value that goes on and on past forty chars", x=50, y=12, w=100, h=12),
                dict(role="AXStaticText", value="it's", x=5, y=15, w=10, h=10),
                dict(role="AXButton", title="Zero", x=5, y=15, w=0, h=10),
                dict(role="AXCell", title="Late", x=1, y=40, w=10, h=10),
                dict(role="AXCell", title="Q\"uote", value='say "hi"', x=1, y=80, w=10, h=10)]
find_cases = []
scenarios = [
    ("ax hit", [FIXTURE], None, None, True, "second result"),
    ("ax none", [None], None, (5, 6), True, "anything"),
    ("ax none no frame", [None], None, (5, 6), False, "anything"),
    ("no ax query", "none", None, (7, 8), True, "x"),
    ("grounder miss", [[]], None, None, True, "x"),
    ("grounder error", [[]], None, RuntimeError("boom"), True, "x"),
    ("grounder zero", [[]], None, (0, 0), True, "x"),
    ("no grounder", [[]], None, "none", True, "x"),
]
answers = [
    ("choice 1", [ans("1. AXButton 'OK'")]),
    ("choice by prob", [ans("2. AXTextField 'Name' = 'A long value that goes on and on past fo'", [("2. AXTextField 'Name' = 'A long value that goes on and on past fo'", 0.9)])]),
    ("low prob", [ans("1. AXButton 'OK'", [("1. AXButton 'OK'", 0.39)])]),
    ("edge prob", [ans("1. AXButton 'OK'", [("1. AXButton 'OK'", 0.4)])]),
    ("prob missing uses confidence", [ans("1. AXButton 'OK'", [("other", 0.9)], confidence=0.2)]),
    ("confidence", [ans("1. AXButton 'OK'", None, confidence=0.5)]),
    ("none of these", [ans("none of these")]),
    ("unknown option", [ans("9. nothing")]),
    ("empty answers", []),
    ("no choice", [ans(None)]),
    ("empty choice", [ans("")]),
    ("error", ValueError("bad")),
    ("quote", [ans("""4. AXCell 'Q"uote' = 'say "hi"'""")]),
]
for label, script, chooser, point, has_frame, target in scenarios:
    for choose_label, answer in [("no chooser", None)] + answers[:3]:
        cands_script = list(script) if script != "none" else None
        chooser_obj = Chooser(answer) if answer is not None else None
        g = None if point == "none" else StubGrounder(point)

        async def run():
            calls = []

            async def ax_query():
                calls.append(1)
                return cands_script.pop(0) if cands_script else []

            r = Resolver(None if script == "none" else ax_query, g, (lambda: Frame(b"j", 640, 480, 0.0)) if has_frame else (lambda: None), chooser_obj)
            f = await r.find(target, wait_s=0)
            return f, r.stats, len(calls)

        f, stats, ncalls = asyncio.run(run())
        find_cases.append({
            "label": f"{label} / {choose_label}", "script": None if script == "none" else script, "point": None if point in (None, "none") or isinstance(point, Exception) else list(point),
            "grounder": "none" if point == "none" else ("error" if isinstance(point, Exception) else "ok"),
            "has_frame": has_frame, "target": target, "chooser": None if answer is None else choose_label,
            "found": None if f is None else {"x": f.x, "y": f.y, "label": f.label, "via": f.via, "score": f.score, "role": f.role},
            "stats": stats, "ax_calls": ncalls,
            "grounder_calls": None if g is None else g.calls,
            "questions": None if chooser_obj is None else [[[q.name, q.kind, q.instructions, q.options] for q in qs] for qs in chooser_obj.questions],
        })
for choose_label, answer in answers:
    for cands in (CHOICE_CANDS, [dict(role="AXButton", title="Zero", x=5, y=15, w=0, h=10)],
                  [dict(role="AXCell", title=f"C{i}", x=i, y=(i * 37) % 50, w=5, h=5) for i in range(45)]):
        chooser_obj = Chooser(answer)

        async def run():
            async def ax_query():
                return cands

            r = Resolver(ax_query, None, lambda: None, chooser_obj, max_choices=40)
            f = await r.find("the thing they want", wait_s=0)
            return f, r.stats

        f, stats = asyncio.run(run())
        find_cases.append({
            "label": f"choose / {choose_label}", "script": [cands], "point": None, "grounder": "none", "has_frame": False,
            "target": "the thing they want", "chooser": choose_label,
            "found": None if f is None else {"x": f.x, "y": f.y, "label": f.label, "via": f.via, "score": f.score, "role": f.role},
            "stats": stats, "ax_calls": 1, "grounder_calls": None,
            "questions": [[[q.name, q.kind, q.instructions, q.options] for q in qs] for qs in chooser_obj.questions],
        })
resolve["find"] = find_cases
resolve["chooser_answers"] = {label: (None if isinstance(a, Exception) else [
    {"choice": x.choice, "probabilities": None if x.probabilities is None else list(x.probabilities.items()), "confidence": x.confidence} for x in a]) for label, a in answers}
resolve["found_as_dict"] = [
    {"found": [x, y, label, via, ms], "out": Found(x, y, label, via, ms).as_dict()}
    for x, y, label, via, ms in [(1, 2, "a", "ax", 0.04), (3, 4, "b", "grounder:g", 12.25), (5, 6, "c", "ax", 12.35),
                                  (7, 8, "", "ax", 1e-9), (9, 10, "d", "ax", 1234.5678)]
]


# ---------------------------------------------------------------------------------------------------------- wire
class FakeWS:
    def __init__(self, incoming=(), close_code=1006):
        self.sent, self.incoming, self.close_code = [], list(incoming), close_code

    async def send(self, text):
        self.sent.append(text)

    async def recv(self):
        if self.incoming:
            return self.incoming.pop(0)
        from websockets.exceptions import ConnectionClosed
        from websockets.frames import Close

        raise ConnectionClosed(Close(self.close_code, "") if self.close_code else None, None)


class FakeCM:
    def __init__(self, ws):
        self.ws = ws

    async def __aenter__(self):
        return self.ws

    async def __aexit__(self, *a):
        pass


wire = {"openai": {}, "qwen": {}, "gemini": {}}
connects = []


def fake_connect(url, **kw):
    connects.append({"url": url, "headers": kw.get("additional_headers"), "max_size": kw.get("max_size"), "proxy": kw.get("proxy")})
    return FakeCM(FakeWS())


openai_mod.connect = fake_connect

for cls, key in ((OpenAIRealtimeBackend, "openai"), (QwenOmniBackend, "qwen")):
    rows = []
    for kw in ({}, {"model": "gpt-realtime-2.1-mini"}, {"model": "a b&c=d/é"}, {"base_url": "https://example.com/v1/"},
               {"base_url": "http://localhost:9/v1"}, {"base_url": "https://x.test/https://y"},
               {"silence_ms": 900, "speak": True}, {"transcribe": None}, {"transcribe": ""}, {"speak": True, "transcribe": "whisper-1"}):
        b = cls(api_key="k", **kw)
        rows.append({"kw": kw, "name": b.name, "model": b.model, "base_url": b.base_url, "url": b.url(),
                     "session_all": b.session_update("You are live.", TOOLS),
                     "session_none": b.session_update("", []),
                     "session_one": b.session_update("é\n\"q\"", TOOLS[:1]),
                     "max_fps": b.max_fps, "audio_rate": b.audio_rate, "prefers_crops": b.prefers_crops,
                     "keep_images": b.keep_images, "vendor": b.vendor, "function_call_event": b.function_call_event})
    wire[key]["construct"] = rows
    for k in (None, ""):
        try:
            cls(api_key=k)
        except ProviderError as e:
            wire[key]["no_key"] = str(e)

    # Scripted sends.
    scripts = []
    full = lambda n=1: Frame(bytes([n]) * 3, 320, 160, float(n))  # noqa: E731
    crop = lambda n=9: Frame(bytes([n]) * 2, 16, 16, float(n), meta={"crop": [8, 8, 16, 16]})  # noqa: E731
    plans = {
        "frames": [("frame", "full", ""), ("frame", "crop", "update"), ("frame", "crop", "update"), ("frame", "full", ""),
                   ("frame", "full", "note é"), ("frame", "crop", ""), ("frame", "full", "")],
        "crop first": [("frame", "crop", "x"), ("frame", "full", ""), ("frame", "crop", "")],
        "reconnect": [("frame", "full", ""), ("frame", "crop", "u"), ("reconnect",), ("frame", "crop", "u"), ("frame", "full", ""),
                      ("frame", "full", "")],
        "audio text tool": [("audio", 24000, 7), ("audio", 16000, 5), ("audio", 48000, 33), ("text", "hello \"there\" é"),
                            ("tool", "c1", "act", {"ok": True, "done": ["click 1 2 (ok)"]}),
                            ("tool", "", "say", {"ok": False, "error": "x", "n": 1.5, "u": "é", "z": None, "l": [1, 2.0, "3"]}),
                            ("tool", "c3", "check", {"ok": True, "answer": "yes", "probability": 0.83})],
    }
    for limit in (1, 2, 3):
        for name, plan in plans.items():
            if name == "audio text tool" and limit != 2:
                continue
            connects.clear()
            b = cls(api_key="k")
            b.keep_images = limit

            async def run():
                steps = []
                await b.connect("sys", TOOLS[:2])
                for st in plan:
                    before = len(b._ws.sent)
                    if st[0] == "frame":
                        f = full(len(steps) + 1) if st[1] == "full" else crop(len(steps) + 20)
                        out = await b.send_frame(f, st[2])
                        steps.append({"op": "frame", "kind": st[1], "note": st[2], "jpeg": b64(f.jpeg), "out": out,
                                      "prefers_crops": b.prefers_crops, "frames_sent": b.frames_sent, "images": list(b._images),
                                      "sent": b._ws.sent[before:]})
                    elif st[0] == "reconnect":
                        await b.close()
                        await b.connect("sys", [])
                        steps.append({"op": "reconnect", "sent": list(b._ws.sent),
                                      "prefers_crops": b.prefers_crops, "images": list(b._images)})
                    elif st[0] == "audio":
                        data = pcm(rng.randrange(-30000, 30000) for _ in range(st[2]))
                        await b.send_audio(data, st[1])
                        steps.append({"op": "audio", "pcm": b64(data), "rate": st[1], "sent": b._ws.sent[before:]})
                    elif st[0] == "text":
                        await b.send_text(st[1])
                        steps.append({"op": "text", "text": st[1], "sent": b._ws.sent[before:]})
                    elif st[0] == "tool":
                        await b.send_tool_result(st[1], st[2], st[3])
                        steps.append({"op": "tool", "call_id": st[1], "name": st[2], "result": st[3], "sent": b._ws.sent[before:]})
                return steps

            first_sent = None
            steps = asyncio.run(run())
            scripts.append({"name": name, "keep_images": limit, "connects": list(connects), "steps": steps})
    wire[key]["sends"] = scripts
    # Not connected.
    b = cls(api_key="k")
    try:
        asyncio.run(b.send_text("x"))
    except ProviderError as e:
        wire[key]["not_connected"] = str(e)

    # events()
    def call(call_id, status, arguments='{"text":"hello"}', name="say"):
        fields = dict(call_id=call_id, name=name, arguments=arguments)
        yield dict(type="response.function_call_arguments.done", **fields)
        yield dict(type="response.output_item.done", item=dict(type="function_call", status=status, **fields))

    streams = [
        [*call("c1", "completed"), *call("c2", "incomplete"), dict(type="response.done", response=dict(status="cancelled")),
         *call("c3", "completed"), dict(type="response.done", response=dict(status="completed"))],
        [dict(type="response.output_text.delta", delta="Hel"), dict(type="response.output_audio_transcript.delta", delta="lo"),
         dict(type="response.output_text.delta"), dict(type="response.output_audio.delta", delta=b64(b"\x01\x02\x03")),
         dict(type="response.output_audio.delta"), dict(type="response.output_audio.delta", delta="AQI"),
         dict(type="conversation.item.input_audio_transcription.delta", delta="sea"),
         dict(type="conversation.item.input_audio_transcription.completed", transcript="search for Jev"),
         dict(type="conversation.item.input_audio_transcription.completed"),
         dict(type="input_audio_buffer.speech_started"), dict(type="input_audio_buffer.speech_stopped"),
         dict(type="unknown.event", x=1), dict(nokind=True), dict(type="")],
        [*call("a1", "completed", arguments=""), *call("a2", "completed", arguments="not json"),
         *call("a3", "completed", arguments="[1, 2]"), *call("a4", "completed", arguments='{"lines": ["press enter"], "n": NaN}'),
         *call("a5", "completed", arguments=None), *call("", "completed", arguments='{"x":1}', name=""),
         dict(type="response.output_item.done", item=dict(type="message", status="completed")),
         dict(type="response.output_item.done"), dict(type="response.output_item.done", item=None),
         dict(type="response.function_call_arguments.done"),
         dict(type="response.output_item.done", item=dict(type="function_call", status="completed"))],
        [dict(type="response.done", response=dict(status="completed", usage=dict(
            input_token_details=dict(text_tokens=10, audio_tokens=20, image_tokens=30), output_token_details=dict(text_tokens=4, audio_tokens=5)))),
         dict(type="response.done", response=dict(status="cancelled", usage=dict(input_tokens=99, output_tokens=7))),
         dict(type="response.done", response=dict(usage=dict(input_tokens=99, output_tokens=7, input_token_details={}, output_token_details=None))),
         dict(type="response.done", response=dict(usage={})), dict(type="response.done", response=None), dict(type="response.done"),
         dict(type="response.done", response=dict(usage=dict(input_token_details=dict(text_tokens=None, audio_tokens=2.9)))),
         dict(type="error", error=dict(code="rate_limit", message="slow down")), dict(type="error", error=dict(message="m")),
         dict(type="error", error={}), dict(type="error"), dict(type="error", error=dict(code=0, message="")),
         dict(type="error", error=dict(code=429))],
    ]
    raw_streams = [[json.dumps(m) for m in s] for s in streams]
    raw_streams.append([json.dumps(dict(type="input_audio_buffer.speech_started")), "not json"])
    raw_streams.append([json.dumps([1, 2])])
    raw_streams.append([json.dumps(dict(type="response.output_audio.delta", delta="A"))])
    raw_streams.append([json.dumps(dict(type="response.output_audio.delta", delta="é"))])
    raw_streams.append([json.dumps(dict(type="response.output_audio.delta", delta="AQ=="))])
    raw_streams.append([json.dumps(dict(type="response.output_audio.delta", delta="A Q I D\n"))])
    raw_streams.append([json.dumps(dict(type="response.output_audio.delta", delta="AQID=extra"))])
    raw_streams.append([json.dumps(dict(type="response.done", response=dict(usage=dict(input_tokens="12"))))])
    raw_streams.append([json.dumps(dict(type="response.done", response=dict(usage=dict(input_tokens="x"))))])
    raw_streams.append([json.dumps(dict(type=5))])
    raw_streams.append(["null"])
    raw_streams.append(["\"str\""])
    raw_streams.append([])
    events_rows = []
    for msgs in raw_streams:
        for code in ((1006, 1000, 4001, None) if msgs == [] else (1006,)):
            b = cls(api_key="k")
            b._ws = FakeWS(msgs, code)

            async def run():
                out = []
                try:
                    async for e in b.events():
                        out.append(ev_dict(e))
                except Exception as e:  # noqa: BLE001
                    out.append({"raised": exc(e)})
                return out

            events_rows.append({"frames": msgs, "close_code": code, "events": asyncio.run(run())})
    wire[key]["events"] = events_rows

usage_cases = [
    {}, {"input_tokens": 5, "output_tokens": 3}, {"input_token_details": {"text_tokens": 1}, "input_tokens": 50},
    {"input_token_details": {}, "input_tokens": 50, "output_token_details": {}, "output_tokens": 2},
    {"input_token_details": {"audio_tokens": 10, "image_tokens": 5}, "output_token_details": {"text_tokens": 3}},
    {"input_token_details": {"text_tokens": 2.7, "audio_tokens": True}, "output_token_details": {"audio_tokens": "8"}},
    {"input_tokens": 0, "output_tokens": None}, {"input_tokens": " 12 ", "output_tokens": "1_000"},
    {"input_token_details": {"text_tokens": "x"}},
]
wire["openai"]["usage_from"] = []
for u in usage_cases:
    try:
        r = {"out": list(openai_mod.usage_from(u).__dict__.values())}
    except Exception as e:  # noqa: BLE001
        r = exc(e)
    wire["openai"]["usage_from"].append({"u": u, **r})

gem_usage = [
    {}, {"promptTokenCount": 10, "responseTokenCount": 2},
    {"promptTokensDetails": [{"modality": "AUDIO", "tokenCount": 1000}, {"modality": "IMAGE", "tokenCount": 2000},
                             {"modality": "TEXT", "tokenCount": 500}], "responseTokenCount": 30, "thoughtsTokenCount": 20},
    {"promptTokensDetails": [{"modality": "VIDEO", "tokenCount": 7}, {"tokenCount": 3}, {"modality": "AUDIO"}],
     "promptTokenCount": 99, "responseTokensDetails": [{"modality": "AUDIO", "tokenCount": 4}, {"modality": "TEXT", "tokenCount": 6}],
     "responseTokenCount": 77},
    {"promptTokensDetails": [], "promptTokenCount": 5, "responseTokensDetails": [], "responseTokenCount": 6, "thoughtsTokenCount": None},
    {"promptTokensDetails": None, "promptTokenCount": 5.9, "thoughtsTokenCount": "3"},
    {"promptTokensDetails": [{"modality": "AUDIO", "tokenCount": "x"}]},
]
wire["gemini"]["usage_from"] = []
for u in gem_usage:
    try:
        r = {"out": list(gemini_mod.usage_from(u).__dict__.values())}
    except Exception as e:  # noqa: BLE001
        r = exc(e)
    wire["gemini"]["usage_from"].append({"u": u, **r})


class StubGeminiSession:
    def __init__(self, msgs, end="closed"):
        self.msgs, self.end = list(msgs), end

    async def recv_message(self):
        if not self.msgs:
            raise ProviderError(self.end)
        return self.msgs.pop(0)


gem_streams = [
    [{"voiceActivity": {"type": "ACTIVITY_START"}}, {"serverContent": {"inputTranscription": {"text": "search for Jev"}}},
     {"toolCall": {"functionCalls": [{"id": "c1", "name": "act", "args": {"lines": ["press enter"]}}]}},
     {"serverContent": {"interrupted": True}},
     {"serverContent": {"outputTranscription": {"text": "Done."}, "turnComplete": True},
      "usageMetadata": {"promptTokenCount": 10, "responseTokenCount": 2}}],
    [{"serverContent": {"outputTranscription": {"text": "Thinking..."}, "turnComplete": True, "interactionStatus": "IN_PROGRESS"}},
     {"toolCallCancellation": {"ids": ["c99"]}},
     {"serverContent": {"outputTranscription": {"text": "Done."}, "turnComplete": True, "interactionStatus": "IDLE"}}],
    [{"serverContent": {"outputTranscription": {"text": "I was going to "}}},
     {"serverContent": {"interrupted": True, "modelTurn": {"parts": [{"text": "click the "}, {"inlineData": {"data": b64(b"ab")}}]},
                        "outputTranscription": {"text": "Send button"}}},
     {"serverContent": {"outputTranscription": {"text": "Okay, I stopped."}}}, {"serverContent": {"turnComplete": True}}],
    [{"error": {"status": "UNAVAILABLE", "code": 503}}, {"error": {"code": 400}}, {"error": {}},
     {"error": {"status": "", "code": 0}}, {"error": {"status": None, "code": "x"}}],
    [{"toolCall": {"functionCalls": [{"id": 7, "name": "find", "args": {"target": "x"}}, {"name": "say"}, {"id": None, "args": None},
                                     {"id": "c2", "name": "act", "args": []}]}},
     {"toolCall": {"functionCalls": None}}, {"toolCall": []}, {"toolCall": "x"},
     {"tool_call_cancellation": {"ids": [1, "b", None]}}, {"toolCallCancellation": {"ids": []}},
     {"toolCallCancellation": {}, "tool_call_cancellation": {"ids": ["z"]}}, {"toolCallCancellation": ["x"]}],
    [{"voiceActivity": {"type": "ACTIVITY_END"}}, {"voiceActivity": {}}, {"voiceActivity": "x"},
     {"serverContent": {"inputTranscription": {"text": "partial", "finished": False}}},
     {"serverContent": {"inputTranscription": {"text": "done", "finished": True}}},
     {"serverContent": {"inputTranscription": {"text": "", "finished": True}}},
     {"serverContent": {"inputTranscription": {"text": "one", "finished": 1}}},
     {"serverContent": {"inputTranscription": "x"}},
     {"serverContent": {"modelTurn": {"parts": [{"text": "a", "thought": True}, {"text": "b"}, "x", {"inlineData": {"data": ""}},
                                                 {"inlineData": {"data": b64(b"\xff\x00")}, "text": "c"}, {"inlineData": "x"}]}}},
     {"serverContent": {"modelTurn": {"parts": None}}}, {"serverContent": {"modelTurn": []}},
     {"serverContent": {"turnComplete": True, "interactionStatus": None}}, {"serverContent": {"turnComplete": 0}},
     {"serverContent": "x"}, {"usageMetadata": {"promptTokensDetails": [{"modality": "AUDIO", "tokenCount": 4}]}},
     {"usageMetadata": "x"}, {"setupComplete": {}}, {}],
    [{"serverContent": {"interrupted": True, "outputTranscription": {"text": "x"}, "turnComplete": True}},
     {"serverContent": {"interrupted": 0, "outputTranscription": {"text": "y"}}},
     {"toolCall": {"functionCalls": [{"id": "c1", "name": "act", "args": {}}]}, "serverContent": {"inputTranscription": {"text": "both"}},
      "voiceActivity": {"type": "ACTIVITY_START"}, "toolCallCancellation": {"ids": ["c0"]}, "usageMetadata": {}}],
    [{"serverContent": {"modelTurn": {"parts": [{"inlineData": {"data": "A"}}]}}}],
    [{"serverContent": {"modelTurn": {"parts": [{"inlineData": {"data": "AQID"}}]}}, "error": {"status": "X"}}],
    [],
]
wire["gemini"]["events"] = []
for msgs in gem_streams:
    for end in (("closed", "1011 internal error", "") if msgs == [] else ("closed",)):
        b = GeminiLiveBackend(api_key="k")
        b.session = StubGeminiSession(json.loads(json.dumps(msgs)), end)

        async def run():
            out = []
            try:
                async for e in b.events():
                    out.append(ev_dict(e))
            except Exception as e:  # noqa: BLE001
                out.append({"raised": exc(e)})
            return out

        wire["gemini"]["events"].append({"messages": msgs, "end": end, "events": asyncio.run(run())})

gem_construct = []
for kw in ({}, {"model": "models/gemini-4-live"}, {"model": "models/models/x"}, {"model": ""}, {"base_url": "https://g.test/v1"},
           {"silence_ms": None, "proactive_video": True, "thinking_level": "low", "media_resolution": None}):
    b = GeminiLiveBackend(api_key="k", **kw)
    c = b.config
    gem_construct.append({"kw": kw, "name": b.name, "model": b.model, "base_url": b.base_url,
                          "max_fps": b.max_fps, "audio_rate": b.audio_rate, "prefers_crops": b.prefers_crops,
                          "config": {"input_audio_transcription": c.input_audio_transcription, "silence_duration_ms": c.silence_duration_ms,
                                     "proactive_video": c.proactive_video, "thinking_level": c.thinking_level,
                                     "media_resolution": c.media_resolution, "max_reconnects": c.max_reconnects},
                          "reconnects": b.reconnects, "idle_s": b.idle_s})
wire["gemini"]["construct"] = gem_construct
wire["gemini"]["default_base_url"] = gemini_mod.DEFAULT_BASE_URL
for k in (None, ""):
    try:
        GeminiLiveBackend(api_key=k)
    except ProviderError as e:
        wire["gemini"]["no_key"] = str(e)

# Gemini sends through its session.
sess = AsyncMock()
sess.send_frame.side_effect = [True, False, True]
b = GeminiLiveBackend(api_key="k")
b.session = sess
audio = pcm(rng.randrange(-30000, 30000) for _ in range(240))


async def gem_sends():
    await b.send_audio(audio, 24000)
    await b.send_audio(audio, 16000)
    oks = [await b.send_frame(Frame(b"f", 2, 2, 0.0)) for _ in range(3)]
    await b.send_text("note")
    await b.send_tool_result("c1", "act", {"ok": True})
    return oks


oks = asyncio.run(gem_sends())
wire["gemini"]["sends"] = {
    "pcm": b64(audio),
    "audio": [[b64(c.args[0]), c.kwargs] for c in sess.send_audio.await_args_list],
    "frame_oks": oks, "frames_sent": b.frames_sent,
    "frame_kwargs": [c.kwargs for c in sess.send_frame.await_args_list],
    "text": [c.args for c in sess.send_text.await_args_list],
    "tool": [c.args for c in sess.send_tool_response.await_args_list],
}

# make_backend specs
specs = []
for spec in ("fake:fixture", "fake:", "fake", "FAKE : x", "nope:x", "", None, "gemini-live:x", "realtime:y", "qwen-omni:z", " Dashscope :m"):
    try:
        b = make_backend(spec, Mock(api_key=lambda v: None, base_url=lambda v: ""))
        specs.append({"spec": spec, "name": b.name, "model": b.model})
    except Exception as e:  # noqa: BLE001
        specs.append({"spec": spec, **exc(e)})
for spec in ("gemini-live:", "openai:", "qwen:", "gemini:models/g", "openai-realtime:m"):
    b = make_backend(spec, Mock(api_key=lambda v: f"key-{v}", base_url=lambda v: "" if v != "dashscope" else "https://dash.test/api-ws/v1"))
    specs.append({"spec": spec, "keyed": True, "name": b.name, "model": b.model, "base_url": b.base_url,
                  "key": getattr(b, "_key", None)})
wire["make_backend"] = specs

# --------------------------------------------------------------------------------------------------------- agent
agent = {"act_failed": [], "trailing_group": []}
statuses = [
    'type "busy" (ok)', 'type "error log" (ok, simulated)', 'type "access denied" (ok)', "click 1036 568 (ok)",
    "click 1 2 (denied: risk 1.00 (not confirmed))", "click 1 2 (error: stale_target)", "press escape (skipped: interrupted)",
    "press escape (refused: guide mode never acts)", "busy: a delegated task is running (task stop to cancel it)",
    "denied: scripted", "no result", 'point "go" (pointer error (offline), setup 1 ms)', 'point "go" (pointer done, 1 steps, setup 1 ms)',
    'point "go" (pointer pressed)', 'point "go" (pointer done)', 'point "go" (pointer)', 'point "go" (pointer  done)',
    'point "go" (pointer done,)', "press #3 (ok)", 'press #3 (denied: button "Send (ok) \\" (not confirmed)', "something unexpected",
    "click 10 10 (skipped: the same action already ran in the last two turns)", "", "   ", "(ok)", "ok", "x (ok", "x ok)",
    "x (OK)", "x (oka)", "x (okay then)", "x ( ok)", "x (busy)", "x (busyness)", "x (errors)", "x (denied)", "x (refused)",
    "x (skipped)", "x (fine)", "x ()", "x (ok) ", " x (ok)\n", 'x "(ok)"', 'x "a" (ok)', 'x "a\\"(" (ok)', 'x "a\\\\" (ok)',
    "x ((ok))", "x (a (ok))", "x (ok (denied))", "x (denied (ok))", 'click 5 5 (denied: risk 1.00 for button "A (ok" (not confirmed))',
    "))", "(", ")", "x (pointer error)", "x (pointer done)", "x (pointer pressed, now)", "no result (ok)", " x (ok) ",
]
for name in ['button "Send (ok)"', 'button "Delete (ok, undo)"', 'link "Pay now (ok)"']:
    statuses.append(f"press #3 (denied: risky element {name} (not confirmed))")
from starling.commands import quote  # noqa: E402

for name in ["Send (ok) \\", "Send (ok)\\\\", "\\", '(ok) \\"']:
    statuses.append(f"press #3 (denied: risky element button {quote(name)} (not confirmed))")
    statuses.append(f"press #3 (denied: button {quote(name)})")
alphabet = ['"', "\\", "(", ")", "ok", "busy", "x", " ", "denied", "pointer ", "done", ",", "error", "pressed"]
for _ in range(400):
    statuses.append("".join(rng.choice(alphabet) for _ in range(rng.randrange(1, 9))) + rng.choice(["", ")", "(ok)", " (ok)"]))
for s in statuses:
    agent["act_failed"].append({"status": s, "out": act_failed(s)})
    agent["trailing_group"].append({"text": s, "out": _trailing_group(s)})
agent["consts"] = {"raw_tolerance_px": agent_mod.RAW_TOLERANCE_PX, "act_fail": list(agent_mod._ACT_FAIL),
                   "ref_verbs": sorted(agent_mod.REF_VERBS), "prompt": LIVE_PROMPT,
                   "tools": [{"name": t.name, "description": t.description, "parameters": t.parameters} for t in TOOLS]}


# diff_box over JPEG pairs
def jpeg_of(img, **kw):
    b = BytesIO()
    img.save(b, "JPEG", **kw)
    return b.getvalue()


def gray_of(data):
    with Image.open(BytesIO(data)) as im:
        return im.convert("RGB").convert("L")


def scene(w, h, seed, mode="RGB", shapes=4):
    r = random.Random(seed)
    img = Image.new(mode, (w, h), (r.randrange(256),) * (1 if mode == "L" else 3) if mode == "L" else tuple(r.randrange(256) for _ in range(3)))
    d = ImageDraw.Draw(img)
    for _ in range(shapes):
        x0, y0 = r.randrange(w), r.randrange(h)
        x1, y1 = min(w, x0 + r.randrange(1, max(2, w // 2))), min(h, y0 + r.randrange(1, max(2, h // 2)))
        color = r.randrange(256) if mode == "L" else tuple(r.randrange(256) for _ in range(3))
        (d.ellipse if r.random() < 0.4 else d.rectangle)((x0, y0, x1, y1), fill=color)
    return img


def changed(img, box, color):
    out = img.copy()
    ImageDraw.Draw(out).rectangle(box, fill=color)
    return out


images = {}
pairs = []


def add_image(key, data):
    images[key] = {"jpeg": b64(data)}
    g = gray_of(data)
    images[key]["w"], images[key]["h"] = g.size
    images[key]["gray"] = b64(g.tobytes())


specs_img = [((320, 160), 1), ((200, 120), 2), ((100, 50), 3), ((161, 90), 4), ((37, 23), 5), ((1, 1), 6), ((160, 1), 7),
             ((300, 199), 8), ((159, 300), 9), ((2, 400), 10)]
for (w, h), seed in specs_img:
    a = scene(w, h, seed)
    variants = {
        "same": a,
        "small": changed(a, (w // 3, h // 3, w // 3 + max(1, w // 10), h // 3 + max(1, h // 10)), (255, 0, 0)),
        "corner": changed(a, (w - max(1, w // 8), h - max(1, h // 8), w, h), (0, 255, 255)),
        "big": scene(w, h, seed + 100),
        "faint": changed(a, (0, 0, w // 2, h // 2), tuple(min(255, c + 12) for c in a.getpixel((0, 0)))),
    }
    akey = f"{w}x{h}-{seed}"
    add_image(akey, jpeg_of(a))
    for vname, v in variants.items():
        for q in ((75,) if vname != "same" else (75, 30)):
            vkey = f"{akey}-{vname}-q{q}"
            add_image(vkey, jpeg_of(v, quality=q))
            pairs.append([akey, vkey])
    pairs.append([None, akey])
gray_img = scene(120, 80, 11, mode="L")
add_image("gray-120x80", jpeg_of(gray_img))
add_image("gray-120x80-b", jpeg_of(changed(gray_img, (10, 10, 30, 30), 255)))
pairs += [["gray-120x80", "gray-120x80-b"], ["320x160-1", "200x120-2"], ["gray-120x80", "320x160-1"]]
add_image("sub422", jpeg_of(scene(96, 64, 12), subsampling=1))
add_image("sub444", jpeg_of(scene(96, 64, 13), subsampling=0))
add_image("prog", jpeg_of(scene(96, 64, 14), progressive=True))
pairs += [["sub422", "sub444"], ["sub444", "prog"], [None, "prog"]]
diffs = []
for a, bkey in pairs:
    prev = None if a is None else gray_of(base64.b64decode(images[a]["jpeg"])).convert("RGB")
    cur = gray_of(base64.b64decode(images[bkey]["jpeg"])).convert("RGB")
    for th in (24, 0, 5, 200):
        frac, box = diff_box(prev, cur, th)
        diffs.append({"prev": a, "cur": bkey, "threshold": th, "frac": frac, "box": None if box is None else list(box)})
agent["images"] = images
agent["diff_box"] = diffs

crops = []
for key in ("320x160-1", "200x120-2", "37x23-5", "1x1-6"):
    data = base64.b64decode(images[key]["jpeg"])
    with Image.open(BytesIO(data)) as im:
        img = im.convert("RGB")
    f = Frame(data, img.width, img.height, 3.5, seq=4, meta={"a": 1})
    for box in ((10, 10, 20, 20), (0, 0, img.width, img.height), (img.width - 1, img.height - 1, img.width, img.height),
                (30, 5, 31, 100), (100, 100, 400, 400)):
        try:
            crop_frame, note = LiveAgent._crop(None, f, img, box)
        except ValueError as e:
            crops.append({"image": key, "box": list(box), **exc(e)})
            continue
        crops.append({"image": key, "box": list(box), "note": note, "w": crop_frame.width, "h": crop_frame.height,
                      "t": crop_frame.t, "seq": crop_frame.seq, "meta": crop_frame.meta})
agent["crops"] = crops


# The frames loop of test_openai_crops_keep_a_full_screen_in_context
def frames_scenario():
    screen = Image.new("RGB", (320, 160))
    frames = []
    boxes = [None, (16, 16, 48, 48), (256, 96, 288, 128), (0, 0, 320, 160), (80, 64, 112, 96)]
    for seq, box in enumerate(boxes, 1):
        if box:
            screen.paste("black" if seq == 5 else "white", box)
        buf = BytesIO()
        screen.save(buf, "JPEG")
        frames.append(Frame(buf.getvalue(), *screen.size, t=float(seq), seq=seq))
    out = {"frames": [], "runs": []}
    for f in frames:
        key = f"loop-{f.seq}"
        add_image(key, f.jpeg)
        out["frames"].append(key)
    for limit in (1, 2, 3):
        async def run():
            session = Mock()
            session.ring.wait_for = AsyncMock(side_effect=frames)
            session.ring.newest.side_effect = frames
            backend = OpenAIRealtimeBackend(api_key="k")
            backend.keep_images = limit
            backend._ws = AsyncMock()
            a = LiveAgent(session, backend, None, None)
            a.frame_gap = lambda: 0
            try:
                await a._frames()
            except StopAsyncIteration:
                pass
            return [json.loads(c.args[0]) for c in backend._ws.send.await_args_list], a.metrics

        msgs, metrics = asyncio.run(run())
        wire_msgs = []
        for m in msgs:
            if m["type"] == "conversation.item.delete":
                wire_msgs.append(["delete", m["item_id"]])
            else:
                content = m["item"]["content"]
                wire_msgs.append(["create", m["item"]["id"], "C" if content[0]["type"] == "input_text" else "F",
                                  content[0]["text"] if content[0]["type"] == "input_text" else None,
                                  content[-1]["image_url"] if content[0]["type"] != "input_text" else None])
        out["runs"].append({"keep_images": limit, "messages": wire_msgs, "frames_sent": metrics.frames_sent,
                            "crops_sent": metrics.crops_sent, "frames_skipped": metrics.frames_skipped})
    return out


agent["frames_loop"] = frames_scenario()


# LiveAgent against a stub session
class FixedClock:
    def now(self):
        return 12.5


class StubTasks:
    def __init__(self):
        self.added = []

    def add(self, text):
        self.added.append(text)
        return Mock(id=40 + len(self.added))

    def recent(self, n):
        return [{"id": i, "text": f"task {i}"} for i in range(1, 4)][:n]

    def get(self, task_id):
        return {"id": task_id}


def outcome(line):
    if "DENY" in line or line.startswith("press return"):
        return [f"{line} (denied: risk 1.00 (not confirmed))"]
    if line.startswith("box"):
        return [f"{line} (not drawn: no overlay)"]
    if "BUSY" in line:
        return ["busy: another action is running"]
    if "EMPTY" in line:
        return []
    if "ERRWORD" in line:
        return [f"{line} (error: stale)"]
    return [f"{line} (ok)"]


class StubSession:
    def __init__(self, held=True, frame=True):
        self.clock = FixedClock()
        self.ring = FrameRing()
        if frame:
            self.ring.push(Frame(b"jpg", 1280, 831, 100.0))
        self.emitted, self.acted, self.held, self.turns = [], [], held, 0
        self.tasks = StubTasks()
        self.job = None
        self.live = None
        self.started, self.stops, self.published = [], 0, 0

    async def emit(self, kind, **data):
        self.emitted.append([kind, data])

    async def emit_media(self, kind, payload):
        self.emitted.append(["media", {"kind": kind, "payload": b64(payload)}])

    @contextlib.contextmanager
    def live_turn(self):
        self.turns += 1
        yield self.held

    async def live_act(self, lines):
        self.acted.append(list(lines))
        out = []
        for line in lines:
            out += outcome(line)
        return out

    async def start(self, text, user=True):
        self.started.append([text, user])
        if "busy" in text:
            raise ValueError("busy: another action is running")
        return {"task_id": 7, "state": "active"}

    async def publish_tasks(self):
        self.published += 1

    async def stop(self):
        self.stops += 1

    def describe(self, t):
        return {"id": t["id"], "state": "done", "notes": ["n1", "last note"], "text": t.get("text", "")}


class StubResolver:
    def __init__(self, cands):
        self.cands, self.finds, self.stats = cands, [], {"ax": 0, "ax_choice": 0, "grounder": 0, "miss": 0}

    async def find(self, target, *, wait_s=1.5):
        self.finds.append([target, wait_s])
        m = match_ax(target, self.cands)
        if m is None:
            self.stats["miss"] += 1
            return None
        c, s = m
        self.stats["ax"] += 1
        return Found(int(c["x"] + c["w"] / 2), int(c["y"] + c["h"] / 2), resolve_mod.describe(c), "ax", 0.0, s, c.get("role", ""))


class StubDecider:
    def __init__(self):
        self.asked = []

    async def decide(self, qs, *, text="", images=(), state=None):
        q = qs[0]
        self.asked.append([q.name, q.kind, q.instructions, len(images)])
        s = q.instructions
        if "boom" in s:
            raise RuntimeError("boom")
        if "none" in s:
            return []
        a = Answer("check", "predicate")
        a.probability = None if "nullp" in s else 0.5 if "half" in s else 0.834 if "yes" in s else 0.2
        return [a]


def found_dict(f):
    return {"x": f.x, "y": f.y, "label": f.label, "via": f.via, "score": f.score, "role": f.role}


SCRIPTS = {
    "find and act": [
        ("tool", "find", {"target": "Search button"}), ("tool", "act", {"lines": ["click @t1"]}),
        ("tool", "act", {"lines": ["click 1200 567"]}), ("tool", "act", {"lines": ["click 100 100"]}),
        ("tool", "act", {"lines": ["click @t9"]}), ("tool", "find", {"target": "nothing at all"}),
        ("tool", "act", {"lines": ['click @"search field"', 'type "Jev"', "press enter"]}),
        ("tool", "act", {"lines": ['click @"second result"']}), ("tool", "act", {"lines": ["click @'second result'"]}),
        ("tool", "act", {"lines": ['double @"Search button"', "move @t1", 'scroll @"search field" 0 5']}),
        ("tool", "act", {"lines": ['drag @"search field" @"Search button"', "drag @t1 @t2", "drag @t1 100 100", "drag 1200 568 100 100"]}),
        ("tool", "act", {"lines": ["point @t1", 'point @"search field"', 'point @t1 "Press here, not @t2"', 'point "see @t1"']}),
        ("tool", "act", {"lines": ['type "alice@t1"', 'type "bob@t99, hi"', 'type "ping @t1"', "type 'ask @\"Search button\"'", 'say "Look at @t1"']}),
    ],
    "act lines": [
        ("tool", "act", {"lines": 'type "a"\n\n  press tab  \n'}), ("tool", "act", {"lines": ""}), ("tool", "act", {"lines": []}),
        ("tool", "act", {}), ("tool", "act", {"lines": ["press return", 'type "after"']}),
        ("tool", "act", {"lines": ['type "busy"', 'type "error log"']}), ("tool", "act", {"lines": ['type "DENY me"', "press tab"]}),
        ("tool", "act", {"lines": ["press BUSY"]}), ("tool", "act", {"lines": ['type "EMPTY"']}),
        ("tool", "act", {"lines": ['type "ERRWORD"']}), ("tool", "act", {"lines": [f"wait {i}" for i in range(1, 16)]}),
        ("tool", "act", {"lines": ["  - click @t1", "1. press tab", "`press enter`", "* wait 10"]}),
        ("tool", "act", {"lines": ["hello there", "", "click", "click @\"x"]}),
        ("tool", "act", {"lines": ["clik 10 10", "Click @\"Search button\"", "CLICK @t1", "tap @t1"]}),
        ("tool", "act", {"lines": ["click @tx", "click @t1x", "click (@t1)", "click,@t1", "click @t1,", "click @t1)"]}),
        ("tool", "act", {"lines": ["click @\"\"", "click @''", 'click @"Search button"@t1']}),
        ("tool", "act", {"lines": [5]}), ("tool", "act", {"lines": 5}), ("tool", "act", {"lines": ["x"], "extra": 1}),
        ("tool", "act", {"lines": [None, "press tab"]}), ("tool", "act", ["press tab"]), ("tool", "say", "hi"),
        ("tool", "act", {"lines": {"a": 1}}), ("tool", "act", {"lines": 0}), ("tool", "act", {"lines": True}),
        ("tool", "draw", {"lines": 2.5}), ("tool", "say", {"text": None}), ("tool", "say", {"text": ["a", "b"]}),
        ("tool", "say", {"text": {"x": 1}}), ("tool", "find", {"target": None}), ("tool", "check", {"question": 0}),
        ("tool", "task", {"op": 5}), ("tool", "task", {"op": "delegate", "text": 5}), ("tool", "task", {"op": "add", "text": 5}),
        ("tool", "act", {"lines": "\n".join(f"wait {i}" for i in range(1, 16))}),
    ],
    "draw": [
        ("tool", "draw", {"lines": ['circle @"Search button" 30']}), ("tool", "draw", {"lines": ["click 10 10"]}),
        ("tool", "draw", {"lines": ["box 1 1 5 5 @x"]}), ("tool", "draw", {"lines": ["box 1 1 20 20"]}),
        ("tool", "draw", {"lines": ['circle @"nothing" 30']}), ("tool", "draw", {"lines": ["circle @t1 30"]}),
        ("tool", "draw", {"lines": ['arrow 40 40 @"search field"', 'label @"Search button" "This one"', 'step 1 @"search field" "Type here"']}),
        ("tool", "draw", {"lines": 'answer "a written answer"\nclear'}), ("tool", "draw", {"lines": []}), ("tool", "draw", {}),
        ("tool", "draw", {"lines": ["circle @t9 30"]}), ("tool", "draw", {"lines": ["hello"]}),
        ("tool", "draw", {"lines": ['circle 10 10 30 "DENY"']}), ("tool", "draw", {"lines": ["draw box 1 1 20 20"]}),
        ("tool", "draw", {"lines": ["ink circle 5 5 10"]}), ("tool", "draw", {"lines": ["circle 5000 5000 10"]}),
        ("tool", "draw", {"lines": ['label @"x" "a"']}),
    ],
    "check say task": [
        ("tool", "check", {"question": "yes it is"}), ("tool", "check", {"question": "it is not"}), ("tool", "check", {}),
        ("tool", "check", {"question": "half way"}), ("tool", "check", {"question": "none at all"}),
        ("tool", "check", {"question": "nullp"}), ("tool", "check", {"question": "boom"}),
        ("tool", "act", {"lines": ["press tab"]}), ("tool", "check", {"question": "yes after act"}),
        ("tool", "say", {"text": "Hello"}), ("tool", "say", {"text": "x" * 400}), ("tool", "say", {}),
        ("tool", "task", {}), ("tool", "task", {"op": "add", "text": "buy milk"}), ("tool", "task", {"op": "status"}),
        ("tool", "task", {"op": "stop"}), ("tool", "task", {"op": "delegate", "text": "  "}),
        ("tool", "task", {"op": "delegate"}), ("tool", "task", {"op": "delegate", "text": "busy work"}),
        ("tool", "task", {"op": "weird", "text": "x"}), ("tool", "nope", {"a": 1}), ("tool", "say", {"text": "hi", "loud": True}),
        ("tool", "find", {"target": ""}), ("tool", "find", {}),
    ],
    "events": [
        ("event", LiveEvent("transcript_in", text="sea")), ("event", LiveEvent("transcript_in", text="rch")),
        ("event", LiveEvent("transcript_in", text="search for Jev", final=True)),
        ("event", LiveEvent("transcript_in", text="x" * 450)), ("event", LiveEvent("activity", active=True)),
        ("event", LiveEvent("transcript_out", text="I was going to ")), ("event", LiveEvent("interrupted")),
        ("event", LiveEvent("turn_complete")), ("event", LiveEvent("transcript_out", text="Okay, ")),
        ("event", LiveEvent("transcript_out", text="I stopped.")), ("event", LiveEvent("turn_complete")),
        ("event", LiveEvent("transcript_out", text="   ")), ("event", LiveEvent("turn_complete")),
        ("event", LiveEvent("transcript_out", text="y" * 450)), ("event", LiveEvent("turn_complete")),
        ("event", LiveEvent("audio_out", audio=b"\x01\x02")), ("event", LiveEvent("activity", active=False)),
        ("event", LiveEvent("usage", usage=Usage(1, 2, 3, 4, 5))), ("event", LiveEvent("usage", usage=Usage(10, 0, 0, 0, 1))),
        ("event", LiveEvent("usage")), ("event", LiveEvent("error", text="e" * 250)), ("event", LiveEvent("error", text="bad")),
        ("event", LiveEvent("tool_cancel", args={"ids": ["zz", 5]})), ("event", LiveEvent("closed")),
        ("event", LiveEvent("unknown", text="x")),
    ],
}


def run_script(name, steps, speak=False, held=True):
    s = StubSession(held=held)
    backend = FakeLiveBackend()
    resolver = StubResolver(FIXTURE)
    decider = StubDecider()
    a = LiveAgent(s, backend, resolver, decider, speak=speak)
    out_steps = []

    async def run():
        for i, st in enumerate(steps):
            mark = (len(s.emitted), len(s.acted), len(backend.results), len(a.trace), len(resolver.finds))
            if st[0] == "tool":
                ev = LiveEvent("tool_call", call_id=f"c{i}", name=st[1], args=st[2])
                await a._tool(ev)
                rec = {"tool": st[1], "args": st[2]}
            else:
                await a._on_event(st[1])
                rec = {"event": ev_dict(st[1])}
            rec.update({
                "replies": [[n, r] for n, r in backend.results[mark[2]:]], "emitted": s.emitted[mark[0]:],
                "acted": s.acted[mark[1]:], "trace": a.trace[mark[3]:], "finds": resolver.finds[mark[4]:],
                "user_text": a.user_text, "agent_text": a.agent_text, "last_act_t": a.last_act_t,
            })
            out_steps.append(rec)
        # Let a delegate watcher finish.
        await asyncio.gather(*list(a.tasks), return_exceptions=True)
        while not backend.q.empty():
            backend.q.get_nowait()

    asyncio.run(run())
    m = a.metrics
    return {
        "name": name, "speak": speak, "held": held, "steps": out_steps,
        "refs": {k: found_dict(f) for k, f in a.refs.items()},
        "metrics": {"tool_calls": m.tool_calls, "decisions": m.decisions, "interrupts": m.interrupts, "errors": m.errors,
                    "speech_events": m.speech_events, "usage": dict(m.usage.__dict__)},
        "decider": decider.asked, "turns": s.turns, "started": s.started, "stops": s.stops, "published": s.published,
        "tasks_added": s.tasks.added, "texts_sent": [],
    }


runs = []
for name, steps in SCRIPTS.items():
    runs.append(run_script(name, steps))
runs.append(run_script("act not held", [("tool", "act", {"lines": ["press tab"]}), ("tool", "draw", {"lines": ["box 1 1 20 20"]})], held=False))
runs.append(run_script("speak", [("event", LiveEvent("audio_out", audio=b"\x01\x02\x03"))], speak=True))
agent["runs"] = runs


# Delegate note
async def delegate():
    s = StubSession()
    backend = FakeLiveBackend()
    a = LiveAgent(s, backend, StubResolver(FIXTURE), StubDecider())
    r = await a.tool_task("delegate", "research cats")
    await asyncio.gather(*list(a.tasks))
    notes = []
    while not backend.q.empty():
        notes.append(ev_dict(backend.q.get_nowait()))
    return r, notes, s.started


r, notes, started = asyncio.run(delegate())
agent["delegate"] = {"result": r, "backend_events": notes, "started": started}


# summary()
def summary_case(frames_sent, minutes, usage, model, errors):
    s = StubSession()
    backend = FakeLiveBackend(model)
    resolver = StubResolver(FIXTURE)
    resolver.stats = {"ax": 3, "ax_choice": 1, "grounder": 2, "miss": 4}
    a = LiveAgent(s, backend, resolver, None)
    a.metrics.started_t = 12.5 - minutes * 60
    a.metrics.frames_sent, a.metrics.crops_sent, a.metrics.audio_s = frames_sent, 3, 61.25
    a.metrics.tool_calls = [{}] * 4
    a.metrics.usage = Usage(*usage)
    a.metrics.decisions, a.metrics.interrupts, a.metrics.errors = 2, 1, errors
    return {"frames_sent": frames_sent, "minutes": minutes, "usage": usage, "model": model, "errors": errors, "out": a.summary()}


agent["summary"] = [
    summary_case(10, 1.0, [1, 2, 3, 4, 5], "gemini-4-live", ["a"]),
    summary_case(7, 0.0, [1000, 2000, 500, 50, 0], "gemini-4-live", [str(i) for i in range(9)]),
    summary_case(3, 2.5, [12345, 678, 90, 1234, 567], "gpt-realtime-2.1", []),
    summary_case(0, 1e-9, [0, 0, 0, 0, 0], "fixture", []),
    summary_case(25, 7.3, [10**7, 10**6, 333, 10**5, 7], "qwen3.8-omni-flash-realtime", ["x"]),
]

# frame_gap
gaps = []
for max_fps in (1.0, 0.5, 0.01, 30.0):
    for idle in (3.0, 0.5):
        for voice_ago, tool_ago, tasks in ((1e9, 1e9, False), (0.5, 1e9, False), (1.0, 1e9, False), (1e9, 3.9, False),
                                           (1e9, 4.0, False), (1e9, 1e9, True)):
            s = StubSession()
            backend = FakeLiveBackend()
            backend.max_fps = max_fps
            a = LiveAgent(s, backend, None, None, idle_gap_s=idle)
            a.last_voice_t = 12.5 - voice_ago
            a.last_tool_t = 12.5 - tool_ago
            if tasks:
                a.tasks.add(object())
            gaps.append({"max_fps": max_fps, "idle_gap_s": idle, "voice_ago": voice_ago, "tool_ago": tool_ago, "tasks": tasks,
                         "out": a.frame_gap()})
agent["frame_gap"] = gaps

# The fake backend's script.
from starling.live import fake as fake_mod  # noqa: E402

agent["fake_script"] = fake_mod.FIXTURE_SCRIPT

fixture = {"base": base, "resolve": resolve, "wire": wire, "agent": agent, "match_fixture": FIXTURE}
OUT.write_text(json.dumps(fixture, ensure_ascii=False, separators=(",", ":"), allow_nan=False))
print(OUT, OUT.stat().st_size)
