"""Records what starling/point/ (wire, gestures, dexter, __init__; Starling @ e369e3e, MIT) does, for its Rust and
Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/point.json:
- wire_encode: every encoder (config, view, warmup, session, instruction, obs, keepalive) over many inputs, as hex
  (msgpack bytes) or the ValueError's text.
- wire_decode: decode() over the tests' messages and hostile sweeps (every field of every message swapped for every
  msgpack type, missing and extra fields, bytes keys, duplicate keys, bad UTF-8, float32, ext and timestamp types,
  truncation, trailing bytes, deep nesting), as (kind, value) or the WireError's text.
- classify / to_px / presses_twice / lane: gestures.py over the tests' cases and random sweeps.
- steps: dexter._Steps scripts (due, requested, take).
- summary: PointResult.summary over many results.
- urls: check_url, is_loopback, cleartext_remote; pointer_url and get_pointer over configs; guard_for's box text.
- images: lit_bbox over raw RGB images and Pillow JPEGs; the cursor Pillow draws (ImageDraw.polygon); _encode's crop
  and cursor before the JPEG step (raw RGB).

The session itself (sockets, timing, the sender and receiver) is checked by the ports of tests/test_pointer.py.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/point.py
"""

from __future__ import annotations

import base64
import json
import math
import random
import struct
from io import BytesIO
from pathlib import Path

import msgpack
from msgpack import ExtType, Timestamp
from PIL import Image, ImageDraw

from starling.config import Config
from starling.point import PointerError, get_pointer, guard_for, pointer_url
from starling.point import dexter as dx
from starling.point import gestures as gs
from starling.point import wire
from starling.point.dexter import PointResult, check_url, cleartext_remote, is_loopback, lit_bbox
from starling.point.gestures import Gesture, Lane, classify, presses_twice, to_px
from starling.point.wire import Rect, WireError

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/point.json"
rng = random.Random(106)


def hx(b: bytes) -> str:
    return b.hex()


def b64(b: bytes) -> str:
    return base64.b64encode(b).decode("ascii")


def flt(v):
    """A float for JSON (finite only in these fixtures); ints stay ints."""
    return v


# ------------------------------------------------------------------ encode
encode = []


def enc(fn, args, call):
    try:
        out = {"out": hx(call())}
    except (ValueError, TypeError, OverflowError) as exc:
        out = {"error": f"{type(exc).__name__}: {exc}"}
    encode.append({"fn": fn, "args": args, **out})


for pv in ("starling-0.2.0", "", "starling", "é漢字🙂" * 3, "x" * 40, "y" * 300, "z" * 70000):
    enc("config", [pv], lambda pv=pv: wire.config(pv))
for d, w in [
    ((0, 0, 400, 300), (100, 80, 200, 140)),
    ((0, 0, 1, 1), (0, 0, 1, 1)),
    ((-5, -200, 3000, 70000), (127, 128, 255, 256)),
    ((-32, -33, 65535, 65536), (-129, -32768, 4294967295, 4294967296)),
    ((-2147483648, -2147483649, 2**53, -(2**63)), (0, 0, 2**63 - 1, 1)),
]:
    enc("view", [list(d), list(w)], lambda d=d, w=w: wire.view(Rect(*d), Rect(*w)))
for jp in (b"", b"\xff\xd8\xff", bytes(range(256)), b"j" * 300, b"k" * 70000):
    enc("warmup", [b64(jp)], lambda jp=jp: wire.warmup(jp))
for kind in ("session_begin", "session_end", "session", "obs", ""):
    for sid in ("ff_0123456789abcdef0123", "a", "A-z_9", "x" * 64, "x" * 65, "", "../x", "ab\n", "ab\n\n", "\n",
                "ab c", "é", "x" * 64 + "\n", "ab\r", "\nab"):
        enc("session", [kind, sid], lambda kind=kind, sid=sid: wire.session(kind, sid))
for text in ('Click the "Search" button', "", "   ", "\t\n　\x1c", "​", "a", "é漢字🙂", "x" * 300):
    for fid in (0, 1, 127, 128, 65536, -1, -33, 2**32, -(2**40)):
        enc("instruction", ["ff_s", text, fid], lambda text=text, fid=fid: wire.instruction("ff_s", text, fid))
states = [
    (0.5, 0.5, 0.0, 0.0, 0.0),
    (0, 1, 0, 1, -3),
    (0.1, 0.2, 0.3, 0.4, 0.5),
    (1e300, -1e-300, 5e-324, -0.0, 123456789.125),
    (0.5, 0.5, 0.0, 0.0),
    (0.5, 0.5, 0.0, 0.0, 0.0, 0.0),
    (),
]
for st in states:
    for fid, t, req in ((0, 0.0, True), (3, 0.1, False), (300, 10.0, True), (70000, 2333.3333333333335, False),
                        (-1, -0.5, True), (2**33, 1e10, False)):
        enc("obs", ["ff_s", b64(b"\xff\xd8jpeg"), list(st), fid, t, req],
            lambda st=st, fid=fid, t=t, req=req: wire.obs("ff_s", b"\xff\xd8jpeg", st, fid, t, req))
enc("obs", ["ff_s", b64(b""), [1, 2, 3, 4, 5], 7, 1, 1],
    lambda: wire.obs("ff_s", b"", (1, 2, 3, 4, 5), 7, 1, 1))  # ints become floats, 1 becomes True
enc("keepalive", [], wire.keepalive)

# ------------------------------------------------------------------ decode
decode = []


def pyval(v):
    """A decoded msgpack value as tagged JSON (for the value the decoder returns)."""
    if isinstance(v, Rect):
        return {"rect": [v.x, v.y, v.w, v.h]}
    if isinstance(v, wire.ServerConfig):
        return {"server_config": {k: getattr(v, k) for k in v.__dataclass_fields__}}
    if isinstance(v, wire.Actions):
        return {"actions": {"session_id": v.session_id, "rows": [list(r) for r in v.rows],
                            "first_frame_id": v.first_frame_id, "read_frame_id": v.read_frame_id,
                            "inference_ms": v.inference_ms, "step_status": v.step_status}}
    if isinstance(v, tuple):
        return {"pair": [v[0], v[1]]}
    return v  # None or str


def dec(raw: bytes, note: str = ""):
    try:
        kind, value = wire.decode(raw)
        out = {"kind": kind, "value": pyval(value)}
    except WireError as exc:
        out = {"error": str(exc)}
    decode.append({"in": hx(raw), "note": note, **out})


def pk(obj, **kw):
    return msgpack.packb(obj, use_bin_type=True, **kw)


SERVER_CONFIG = dict(
    type="server_config",
    protocol_version=106,
    control_hz=30,
    image_schedule=dict(request_stride=4, images_per_request=1, image_stride=1, image_on_every_capture=True),
    play=dict(button_threshold=0.5, cursor_deadzone=0.0, scroll_threshold=0.5, scroll_gain=1.0),
    combine=dict(name="play_steps", numbers={}),
    model="dexter-1-0.8b",
    allowed_features=[],
)


def rows(x, y, left=(0, 0, 0, 0), right=0, scroll=0):
    return [[x, y, float(left[i]), float(right if i == 0 else 0), float(scroll if i == 0 else 0)] for i in range(4)]


ACTIONS = dict(type="actions", session_id="s1", rows=rows(0.5, 0.5), first_frame_id=3, read_frame_id=1,
               inference_ms=9.0)
BASE = {
    "server_config": SERVER_CONFIG,
    "view_set": dict(type="view_set", capture=dict(x=50, y=40, w=300, h=220)),
    "view_refused": dict(type="view_refused", reason="too big"),
    "warmup_done": dict(type="warmup_done"),
    "keepalive": dict(type="keepalive"),
    "session_ready": dict(type="session_ready", session_id="ff_abc"),
    "session_ended": dict(type="session_ended", session_id="ff_abc"),
    "obs_ack": dict(type="obs_ack", session_id="ff_abc", frame_id=12),
    "actions": ACTIONS,
}

# The tests' own cases.
dec(pk(SERVER_CONFIG), "test: server_config")
dec(pk({**SERVER_CONFIG, "protocol_version": 105}), "test: protocol 105")
dec(pk(ACTIONS), "test: good actions")
for bad in (
    {**ACTIONS, "rows": [[0.5, 0.5, 0, 0]]},
    {**ACTIONS, "rows": [[float("nan"), 0.5, 0, 0, 0]]},
    {**ACTIONS, "first_frame_id": 1},
    {**ACTIONS, "step_status": "maybe"},
    {**ACTIONS, "step_status": ["complete"]},
    {**ACTIONS, "step_status": {"complete": True}},
    {**ACTIONS, "session_id": "../x"},
    {**ACTIONS, "rows": [[True, 0.5, 0, 0, 0]]},
):
    dec(pk(bad), "test: bad actions")
dec(b"\xc1not msgpack", "test: not msgpack")
dec(pk({"type": "shell", "cmd": "rm"}), "test: unknown type")
for kind, base in BASE.items():
    dec(pk(base), f"base {kind}")
for status in (None, "none", "complete", "impossible"):
    m = dict(ACTIONS)
    if status is not None:
        m["step_status"] = status
    dec(pk(m), f"status {status}")
dec(pk({**ACTIONS, "step_status": None}), "status explicit nil")

# Every value type in every field.
VALUES = [
    None, True, False, 0, 1, -1, 5, 106, 240, 241, 1000, 1001, 2**20, 2**20 + 1, -(2**20), -(2**20) - 1,
    2**53, 2**53 + 1, -(2**53), -(2**53) - 1, 2**63 - 1, 2**64 - 1, -(2**63),
    0.0, -0.0, 0.5, 1.5, 106.0, 30.0, 1e300, -1e-300, float("inf"), float("-inf"), float("nan"),
    "", "s1", "play_steps", "complete", "ab\n", "x" * 64, "x" * 65, "é　🙂", "x" * 400, "\x00\x7f퟿",
    b"", b"bytes", b"s1", [], [1, 2], [[0.5, 0.5, 0, 0, 0]], {}, {"a": 1}, {"x": 1, "y": 2, "w": 3, "h": 4},
    ExtType(5, b"\x01\x02"), ExtType(127, b""), Timestamp(1, 5), Timestamp(-1, 999999999),
]


def walk(base, path):
    """Yield (note, message) with the value at `path` replaced by every VALUE and removed."""
    def setp(obj, keys, value, remove=False):
        obj = json.loads(json.dumps(obj))  # deep copy (plain JSON values)
        cur = obj
        for k in keys[:-1]:
            cur = cur[k]
        if remove:
            del cur[keys[-1]]
        else:
            cur[keys[-1]] = value
        return obj
    try:
        yield "/".join(map(str, path)) + " removed", setp(base, path, None, remove=True)
    except (KeyError, IndexError):
        pass
    for v in VALUES:
        try:
            m = setp(base, path, None)
        except Exception:
            continue
        cur = m
        for k in path[:-1]:
            cur = cur[k]
        cur[path[-1]] = v
        yield "/".join(map(str, path)) + f" = {type(v).__name__}", m


PATHS = {
    "server_config": [["type"], ["protocol_version"], ["control_hz"], ["image_schedule"],
                      ["image_schedule", "request_stride"], ["image_schedule", "images_per_request"],
                      ["image_schedule", "image_stride"], ["image_schedule", "image_on_every_capture"],
                      ["play"], ["play", "button_threshold"], ["play", "cursor_deadzone"],
                      ["play", "scroll_threshold"], ["play", "scroll_gain"], ["combine"], ["combine", "name"],
                      ["model"]],
    "view_set": [["capture"], ["capture", "x"], ["capture", "y"], ["capture", "w"], ["capture", "h"]],
    "view_refused": [["reason"]],
    "session_ready": [["session_id"]],
    "session_ended": [["session_id"]],
    "obs_ack": [["session_id"], ["frame_id"]],
    "actions": [["session_id"], ["rows"], ["rows", 0], ["rows", 0, 0], ["rows", 0, 2], ["rows", 3, 4],
                ["first_frame_id"], ["read_frame_id"], ["inference_ms"], ["step_status"]],
}
for kind, paths in PATHS.items():
    for path in paths:
        for note, m in walk(BASE[kind], path):
            dec(pk(m), f"{kind}: {note}")

# Rect sizes and ranges.
for x, y, w, h in [(0, 0, 1, 1), (0, 0, 0, 5), (0, 0, 5, 0), (-(2**20), -(2**20), 2**20, 2**20),
                   (-(2**20) - 1, 0, 1, 1), (0, 0, 2**20 + 1, 1), (0, 0, -1, 1)]:
    dec(pk(dict(type="view_set", capture=dict(x=x, y=y, w=w, h=h))), "rect range")
# Server config ranges.
for hz in (0, 1, 240, 241):
    dec(pk({**SERVER_CONFIG, "control_hz": hz}), "control_hz range")
for stride in (0, 1, 1000, 1001):
    sched = {**SERVER_CONFIG["image_schedule"], "request_stride": stride}
    dec(pk({**SERVER_CONFIG, "image_schedule": sched}), "stride range")
dec(pk({**SERVER_CONFIG, "protocol_version": 106.0}), "protocol 106.0")
dec(pk({**SERVER_CONFIG, "protocol_version": 106}, use_single_float=True), "single floats")
dec(pk({k: v for k, v in SERVER_CONFIG.items() if k != "protocol_version"}), "no protocol_version")
dec(pk({**SERVER_CONFIG, "model": None}), "model nil")
dec(pk({**SERVER_CONFIG, "model": 5}), "model int")
dec(pk({**SERVER_CONFIG, "extra": [1, {"deep": b"x"}]}), "extra field")
# Rows.
for n in (0, 1, 2, 63, 64, 65):
    dec(pk({**ACTIONS, "rows": [[0.1 * i, 0.2, 0, 0, 0] for i in range(n)]}), f"{n} rows")
for row in ([0.5, 0.5, 0, 0, 0, 0], [0.5, 0.5, 0, 0], "abcde", {"a": 1}, [0.5, 0.5, 0, 0, None],
            [0.5, 0.5, 0, 0, "1"], [0.5, 0.5, 0, 0, 2**64 - 1], [0.5, 0.5, 0, 0, -(2**63)],
            [1e308, -1e308, 5e-324, 0.0, -0.0], [0.5, 0.5, 0, 0, False]):
    dec(pk({**ACTIONS, "rows": [row]}), "row shape")
for first, read in ((2, 1), (1, 1), (0, 1), (2**53, 2**53 - 1), (-(2**53) + 1, -(2**53)), (2**53 + 1, 0)):
    dec(pk({**ACTIONS, "first_frame_id": first, "read_frame_id": read}), "frame ids")
dec(pk({**ACTIONS, "rows": rows(0.5, 0.5)}, use_single_float=True), "rows as float32")
dec(pk({**ACTIONS, "rows": [[0.1, 0.2, 0.3, 0.7, -0.6]]}, use_single_float=True), "float32 values")
# Strings and reasons.
for reason in ("", "x" * 299, "x" * 300, "x" * 301, "é" * 400, "🙂" * 301, "a\x00b"):
    dec(pk({"type": "view_refused", "reason": reason}), "reason length")
for kind in ("", "Actions", "actions ", "server_config\x00", "é", "x" * 100, "shell", "config", "obs"):
    dec(pk({"type": kind}), "type text")
# Non-map messages and odd keys.
for obj in (None, 1, "actions", b"actions", [], ["type", "keepalive"], [{"type": "keepalive"}], 1.5, True):
    dec(pk(obj), f"top {type(obj).__name__}")
dec(pk({b"type": "keepalive"}), "bytes key")
dec(pk({b"type": "keepalive", "type": "warmup_done"}), "bytes and str key")
dec(pk({"type": "obs_ack", b"session_id": "s", "frame_id": 1}), "bytes field key")
dec(b"\x81\x01\xa1x", "int key")
dec(b"\x82\xa4type\xa9keepalive\xc0\xa1x", "nil key")
dec(b"\x81\x91\x01\xa1x", "array key")
dec(b"\x81\xc3\xa1x", "bool key")
dec(b"\x81\xcb" + struct.pack(">d", 1.0) + b"\xa1x", "float key")
dec(b"\x81\xd4\x05\x00\xa1x", "ext key")
dec(b"\x82\xa4type\xabwarmup_done\xa4type\xa9keepalive", "duplicate type: last wins")
dec(b"\x84\xa4type\xa7obs_ack\xaasession_id\xa2s1\xaasession_id\xa3../\xa8frame_id\x01", "duplicate field")
dec(b"\x84\xa4type\xa7obs_ack\xaasession_id\xa3../\xa8frame_id\x01\xaasession_id\xa2s1", "duplicate fixes")
# Bad msgpack.
for raw, note in [
    (b"", "empty"), (b"\xc1", "reserved"), (pk(BASE["keepalive"]) + b"\x00", "trailing byte"),
    (pk(SERVER_CONFIG)[:-1], "truncated"), (b"\x81\xa4type\xa2\xff\xfe", "bad utf-8 value"),
    (b"\x81\xa4ty\xffe\xa9keepalive", "bad utf-8 key"), (b"\x81\xa4type\xa3\xed\xa0\x80", "surrogate utf-8"),
    (b"\x81\xa4type\xc4\x09keepalive", "bin type value"), (b"\xdf\xff\xff\xff\xff", "huge map"),
    (b"\xdd\x00\x00\x00\x05\x01", "array too short"), (b"\xd9\x05ab", "str8 too short"),
    (b"\x81\xa4type\xd9\x09keepalive", "str8 value"), (b"\x81\xa4type\xda\x00\x09keepalive", "str16 value"),
    (b"\x81\xa4type\xdb\x00\x00\x00\x09keepalive", "str32 value"),
    (b"\xde\x00\x01\xa4type\xa9keepalive", "map16"), (b"\xdf\x00\x00\x00\x01\xa4type\xa9keepalive", "map32"),
    (b"\x81\xa4type\xa9keepalive\x81", "trailing map"),
]:
    dec(raw, note)
# Ext and timestamp forms as a protocol_version (repr in the error) and as a status.
for raw_ext, note in [
    (b"\xd4\x05\x01", "fixext1"), (b"\xd5\x05\x01\x02", "fixext2"), (b"\xd6\x05" + b"\x00" * 4, "fixext4"),
    (b"\xd7\x05" + b"\x01" * 8, "fixext8"), (b"\xd8\x05" + b"\x02" * 16, "fixext16"),
    (b"\xc7\x03\x7f" + b"abc", "ext8"), (b"\xc8\x00\x02\x80" + b"ab", "ext16"),
    (b"\xc9\x00\x00\x00\x01\xfe" + b"z", "ext32"), (b"\xc7\x00\x01", "ext8 empty"),
    (b"\xd6\xff" + struct.pack(">I", 1700000000), "timestamp32"),
    (b"\xd7\xff" + struct.pack(">Q", (999999999 << 34) | 5), "timestamp64"),
    (b"\xd7\xff" + struct.pack(">Q", (1000000000 << 34) | 5), "timestamp64 bad ns"),
    (b"\xc7\x0c\xff" + struct.pack(">Iq", 7, -5), "timestamp96"),
    (b"\xc7\x0c\xff" + struct.pack(">Iq", 1000000000, 1), "timestamp96 bad ns"),
    (b"\xd4\xff\x01", "timestamp bad length 1"), (b"\xc7\x05\xff" + b"\x00" * 5, "timestamp bad length 5"),
    (b"\xd8\xff" + b"\x00" * 16, "timestamp bad length 16"),
]:
    dec(b"\x82\xa4type\xadserver_config\xb0protocol_version" + raw_ext, "protocol " + note)
    body = pk({k: v for k, v in ACTIONS.items()})
    dec(b"\x87" + body[1:] + b"\xabstep_status" + raw_ext, "status " + note)
# Reprs of nested values in the protocol error.
for v in ([1, [2, [3, {}]]], {"a": [b"\x00'\"\\\t\n\r\x7f\x80\xff"], b"k": None}, "it's", 'say "hi"', "both ' \"",
          b"it's", b'say "hi"', b"both ' \"", "\x00\x1f\x7f\x80\x9f\xa0\xad ퟿\U0001f600\U000e0001",
          [1.0, 1e16, 1.5e-7, 123456789012345680.0, 0.1, -0.0, 1e22, 2.5e-5, 1e-4], {"": {}}, [True, False, None]):
    dec(pk({**SERVER_CONFIG, "protocol_version": v}), "repr " + type(v).__name__)
# Deep nesting at the unpacker's stack limit.
for depth in (10, 500, 1023, 1024, 1025, 3000):
    nested = b"\x91" * depth + b"\x00"
    dec(b"\x82\xa4type\xa7actions\xa4rows" + nested, f"depth {depth}")
    dec(b"\x82\xa4type\xa9keepalive\xa1x" + nested, f"depth {depth} extra")
# Random hostile messages: random structures under the real keys.
KEYS = ["type", "session_id", "rows", "frame_id", "first_frame_id", "read_frame_id", "inference_ms", "step_status",
        "capture", "x", "y", "w", "h", "reason", "protocol_version", "control_hz", "image_schedule", "play",
        "combine", "name", "model", "request_stride", "images_per_request", "image_stride",
        "image_on_every_capture", "button_threshold", "cursor_deadzone", "scroll_threshold", "scroll_gain"]
TYPES = list(BASE) + ["config", "x"]


def rand_value(depth=0):
    r = rng.random()
    if depth > 3 or r < 0.5:
        return rng.choice(VALUES[:46] + [rng.uniform(-2, 2), rng.randint(-5, 300), rng.choice(TYPES)])
    if r < 0.75:
        return [rand_value(depth + 1) for _ in range(rng.randint(0, 6))]
    return {rng.choice(KEYS): rand_value(depth + 1) for _ in range(rng.randint(0, 5))}


for i in range(1500):
    kind = rng.choice(list(BASE))
    m = json.loads(json.dumps(BASE[kind]))
    for _ in range(rng.randint(1, 3)):
        target = m
        keys = [k for k in target if k != "type"] or ["x"]
        k = rng.choice(keys)
        if isinstance(target.get(k), dict) and rng.random() < 0.5:
            target = target[k]
            k = rng.choice(list(target) or ["x"])
        target[k] = rand_value()
    if rng.random() < 0.1:
        m["type"] = rng.choice(TYPES)
    try:
        raw = pk(m, use_single_float=rng.random() < 0.2)
    except Exception:
        continue
    dec(raw, f"random {i}")
for i in range(300):  # random byte strings
    dec(bytes(rng.randrange(256) for _ in range(rng.randint(0, 24))), f"bytes {i}")
for i in range(300):  # valid messages with one byte changed
    raw = bytearray(pk(BASE[rng.choice(list(BASE))]))
    raw[rng.randrange(len(raw))] = rng.randrange(256)
    dec(bytes(raw), f"flip {i}")

# ------------------------------------------------------------------ gestures
cls = []


def rcls(rws, held, *thr):
    try:
        g = classify(rws, held, *thr)
        out = {"out": [g.kind, g.x, g.y, str(g.ticks)]}
    except (ValueError, OverflowError) as exc:
        out = {"error": f"{type(exc).__name__}: {exc}"}
    cls.append({"rows": [list(r) for r in rws], "held": held, "thr": list(thr), **out})


for held in (False, True):
    rcls(rows(0.2, 0.3), held)
    rcls(rows(0.2, 0.3, left=(1, 0, 0, 0)), held)
    rcls(rows(0.2, 0.3, left=(1, 0, 1, 0)), held)
    rcls(rows(0.2, 0.3, right=1), held)
    rcls(rows(0.2, 0.3, scroll=1), held)
    rcls(rows(0.2, 0.3, scroll=-1), held)
    rcls(rows(0.2, 0.3, left=(1, 1, 1, 1)), held)
    rcls(rows(0.2, 0.3, left=(0, 1, 1, 1)), held)
    rcls(rows(0.2, 0.3, left=(0, 0, 0, 1)), held)
    rcls(rows(0.2, 0.3, left=(1, 1, 0, 0)), held)
LEVELS = [0.0, 0.49, 0.5, 0.51, 1.0, -1.0, -0.5, -0.49, 2.5, -3.7, 0.25]
for i in range(1500):
    n = rng.randint(1, 6)
    rws = [[rng.random(), rng.random(), rng.choice(LEVELS), rng.choice(LEVELS) if rng.random() < 0.2 else 0.0,
            rng.choice(LEVELS) if rng.random() < 0.4 else 0.0] for _ in range(n)]
    thr = rng.choice([(), (0.5,), (0.5, 0.5, 1.0), (0.3, 0.7, 2.0), (0.0, 0.0, 0.5), (0.9, 0.2, -1.5),
                      (0.5, 0.5, 0.3)])
    rcls(rws, rng.random() < 0.3, *thr)
for big in ([1e308] * 4, [-1e308] * 4, [1e300], [3.9], [-3.9], [0.6, 0.6], [-0.6, 0.6], [0.6, -0.6, 0.6]):
    rcls([[0.5, 0.5, 0.0, 0.0, s] for s in big], False)
rcls([[0.5, 0.5, 0.0, 0.0, 1e308], [0.5, 0.5, 0.0, 0.0, 1e308]], False, 0.5, 0.5, 0.0)
rcls([[0.5, 0.5, 0.0, 0.0, 1.0]], False, 0.5, 0.5, 1e308)
rcls([[0.5, 0.5, 0.0, 0.0, 1.0]], False, 0.5, 0.5, 0.0)
for seq in ([1e16, 1.0, -1e16], [0.6, 1e16, 0.6, -1e16], [1e308, 1e308, -1e308], [0.7, 0.7, 0.7, -2.1], [1e100, 1.0, -1e100, 1.0],
            [3.0, 1e-300, -3.0], [-0.0, -0.0], [0.5, -0.5], [2.0**53, 1.0, 1.0], [-(2.0**53), -1.0, -1.0, 0.5]):
    rcls([[0.5, 0.5, 0.0, 0.0, s] for s in seq], False, 0.5, 0.0, 1.0)
    rcls([[0.5, 0.5, 0.0, 0.0, s] for s in seq], False, 0.5, 0.0, 0.1)
rcls([[0.5, 0.5, 0.0, 0.0, 1e300]], False, 0.5, 0.5, 1e10)
rcls([[0.5, 0.5, 0.0, 0.0, 1e300], [0.5, 0.5, 0.0, 0.0, -1e300]], False, 0.5, 0.5, 1e10)

px = []
caps = [(0, 0, 300, 200), (50, 40, 300, 200), (-10, -20, 7, 3), (0, 0, 1, 1), (3, 5, 301, 199), (100, 80, 201, 141)]
XS = [0.0, 1.0, 0.5, -0.1, 1.1, 1e300, -1e300, 0.001, 0.999, 0.5033, 0.501, 1 / 3, 2 / 3, 0.25, 0.75, 0.125,
      5e-324, -0.0]
for cap in caps:
    for x in XS:
        for y in (0.5, x):
            px.append({"cap": list(cap), "x": x, "y": y, "out": list(to_px(x, y, Rect(*cap)))})
for i in range(800):
    cap = (rng.randint(-50, 50), rng.randint(-50, 50), rng.randint(1, 999), rng.randint(1, 999))
    x, y = rng.random() * 1.2 - 0.1, rng.choice([rng.random(), rng.randint(0, 8) / 8])
    px.append({"cap": list(cap), "x": x, "y": y, "out": list(to_px(x, y, Rect(*cap)))})

twice = []
for i in range(800):
    n = rng.randint(0, 6)
    rws = [[0.5, 0.5, rng.choice(LEVELS), rng.choice(LEVELS), 0.0] for _ in range(n)]
    thr = rng.choice([None, 0.5, 0.25, 1.0])
    out = presses_twice(rws) if thr is None else presses_twice(rws, thr)
    twice.append({"rows": rws, "thr": thr, "out": out})

lanes = []
KINDS = ["move", "hold", "release", "click", "double", "right", "scroll"]
lane_scripts = [
    ((0, 0, 300, 200), None, [("move", i * 2 / 300, 0.5, 0) for i in range(11)]),
    ((0, 0, 300, 200), None, [("move", 0.5, 0.5, 0), ("move", 0.5033, 0.5, 0), ("move", 0.5, 0.5, 0)]),
    ((50, 40, 300, 200), None, [("move", 0.5, 0.5, 0), ("move", 0.501, 0.5, 0), ("click", 0.0, 0.0, 0),
                                ("double", 1.0, 1.0, 0), ("right", 0.5, 0.5, 0), ("scroll", 0.5, 0.5, 2),
                                ("scroll", 0.5, 0.5, -1), ("hold", 0.1, 0.1, 0), ("hold", 0.5, 0.1, 0),
                                ("release", 0.9, 0.1, 0), ("hold", 0.1, 0.1, 0), ("release", 0.1, 0.1, 0)]),
    ((0, 0, 100, 100), None, [("release", 0.5, 0.5, 0), ("hold", 0.2, 0.2, 0), ("move", 0.9, 0.9, 0),
                              ("release", 0.9, 0.9, 0), ("scroll", 0.1, 0.1, int(1e30)), ("scroll", 0.1, 0.1, -int(1e40)),
                              ("scroll", 0.1, 0.1, 0), ("scroll", 0.1, 0.1, int(2.0**60)), ("scroll", 0.1, 0.1, -int(2.0**53) - 2)]),
    ((0, 0, 100, 100), (50, 50), [("move", 0.51, 0.5, 0), ("move", 0.52, 0.5, 0), ("move", 0.53, 0.5, 0),
                                  ("hold", 0.5, 0.5, 0), ("release", 0.52, 0.51, 0), ("hold", 0.5, 0.5, 0),
                                  ("release", 0.52, 0.52, 0)]),
]
for i in range(400):
    cap = (rng.randint(-20, 20), rng.randint(-20, 20), rng.randint(1, 400), rng.randint(1, 400))
    cursor = None if rng.random() < 0.7 else (rng.randint(-5, 400), rng.randint(-5, 400))
    script = []
    for _ in range(rng.randint(1, 25)):
        k = rng.choice(KINDS)
        script.append((k, rng.choice([rng.random(), rng.random() * 0.03 + 0.5, -0.2, 1.2]),
                       rng.choice([rng.random(), rng.random() * 0.03 + 0.5]),
                       rng.randint(-5, 5) if k == "scroll" else 0))
    lane_scripts.append((cap, cursor, script))
for cap, cursor, script in lane_scripts:
    lane = Lane(Rect(*cap), cursor=cursor)
    steps = []
    for k, x, y, t in script:
        out = lane.lines(Gesture(k, x, y, t))
        steps.append({"g": [k, x, y, str(t)], "out": out, "cursor": list(lane.cursor) if lane.cursor else None,
                      "hold_from": list(lane.hold_from) if lane.hold_from else None, "held": lane.held})
    lanes.append({"cap": list(cap), "cursor": list(cursor) if cursor else None, "steps": steps, "sent": lane.sent})

# ------------------------------------------------------------------ steps
steps_scripts = []


def actions(n, offset, double=False):
    rws = [[0.5, 0.5, 0.0, 0.0, 0.0] for _ in range(n)]
    if double and n >= 3:
        rws[0][2] = rws[2][2] = 1.0
    return wire.Actions("s", tuple(tuple(r) for r in rws), 10 + offset, 10, 1.0, None)


for i in range(200):
    st = dx._Steps(rng.choice([1, 2, 4, 5]))
    ops = []
    frame = 0
    for _ in range(rng.randint(1, 40)):
        frame += rng.choice([0, 1, 1, 1, 2, 5])
        op = rng.random()
        if op < 0.5:
            ops.append({"op": "due", "frame": frame, "out": st.due(frame)})
        elif op < 0.7:
            st.requested(frame)
            ops.append({"op": "requested", "frame": frame})
        else:
            n, off, dbl = rng.randint(1, 8), rng.randint(1, 6), rng.random() < 0.3
            st.take(actions(n, off, dbl), frame)
            ops.append({"op": "take", "frame": frame, "n": n, "offset": off, "double": dbl})
        ops[-1]["state"] = {"last_request": st.last_request, "awaiting": st.awaiting,
                            "request_after": st.request_after, "steps_end": st.steps_end,
                            "rows": [f for f, _ in st.rows]}
        if rng.random() < 0.2:  # the session takes the rows due by this frame
            while st.rows and st.rows[0][0] <= frame:
                st.rows.popleft()
            ops.append({"op": "drain", "frame": frame,
                        "state": {"last_request": st.last_request, "awaiting": st.awaiting,
                                  "request_after": st.request_after, "steps_end": st.steps_end,
                                  "rows": [f for f, _ in st.rows]}})
    steps_scripts.append({"stride": st.stride, "ops": ops})

# ------------------------------------------------------------------ summary
summaries = []
for i in range(300):
    r = PointResult(rng.choice(["done", "pressed", "impossible", "timeout", "stopped", "error"]),
                    rng.choice(["", "interrupted", "press limit (2 clicks, 10 scrolls) reached", "é 🙂"]))
    r.steps = rng.randint(0, 50)
    r.step_ms = [rng.choice([rng.uniform(0, 500), 0.5, 1.5, 2.5, 99.5, 1e20, 123.456])
                 for _ in range(rng.choice([0, 0, 1, 2, 3, 6]))]
    r.inference_ms = [rng.choice([12.5, 13.5, rng.uniform(0, 100), 0.0]) for _ in range(rng.choice([0, 1, 4]))]
    r.setup_ms = rng.choice([0.0, 0.5, 1.5, 250.4999, rng.uniform(0, 5000), 1e16])
    r.first_press_ms = rng.choice([None, None, 0.0, 0.5, 2.5, rng.uniform(0, 3000)])
    summaries.append({"status": r.status, "detail": r.detail, "steps": r.steps, "step_ms": r.step_ms,
                      "inference_ms": r.inference_ms, "setup_ms": r.setup_ms, "first_press_ms": r.first_press_ms,
                      "out": r.summary()})

# ------------------------------------------------------------------ urls and config
at = chr(64)
URLS = [
    "ws://127.0.0.1:8770/ws", "wss://gpu.example:443/ws", "ws://localhost:8770/ws", "ws://LOCALHOST/ws",
    "ws://[::1]:8770/ws", "ws://127.0.0.2:8770/ws", "ws://10.0.0.5:8765/ws", "ws://gpu.local:8765/ws",
    "wss://gpu.example/ws", "http://x/ws", "ws://x/other", "ws://x/ws?a=1", "ws://x/ws#f", "ws://x/ws?",
    "ws:///ws", "ws://:80/ws", "/ws", "", "ws", "ws://x/ws/", "ws://x/WS", "WS://x/ws", "Wss://X/ws",
    "http://user:hunter2" + at + "gpu.example/ws", "wss://user:hunter2" + at + "gpu.example/ws",
    "user:hunter2" + at + "gpu.example/ws", "ftp://hunter2" + at + "gpu.example", "ws://hunter2" + at + "gpu.example:99999/ws",
    "ws://[hunter2/ws", "http://hunter2.example/ws", "wss://me:secret" + at + "gpu.example/ws",
    "ws://x/ws" + at + "y", "ws://x" + at + "/ws", "ws://x/a" + at + "b/ws", "ws://x:99999/ws", "ws://x:abc/ws",
    "ws://[::ffff:127.0.0.1]/ws", "ws://[::ffff:10.0.0.1]/ws", "ws://127.255.255.254/ws", "ws://0.0.0.0/ws",
    "ws://[fe80::1%25eth0]/ws", "ws://[::1%lo]/ws", "ws://127.1/ws", "ws://2130706433/ws", "ws://localhost./ws",
    " ws://127.0.0.1/ws", "ws://127.0.0.1/ws ", "ws://127.0.0.1\t/ws", "ws://127.0.0.1/w\ns", "ws://éxample/ws",
    "ws://[::1]]/ws", "ws://[::1/ws", "ws://::1]/ws", "ws://x＃/ws", "ws://x/ws\x00",
    "wss://h:8765/ws", "ws://[0:0:0:0:0:0:0:1]/ws", "ws://[::2]/ws", "ws://[::]/ws",
]
urls = []
for u in URLS:
    row = {"url": u}
    try:
        row["check_url"] = check_url(u)
    except PointerError as exc:
        row["check_url_error"] = str(exc)
    try:
        row["cleartext_remote"] = cleartext_remote(u)
    except ValueError as exc:
        row["cleartext_remote_error"] = str(exc)
    urls.append(row)
HOSTS = [None, "", "localhost", "LocalHost", "127.0.0.1", "127.9.9.9", "::1", "::ffff:127.0.0.1", "10.0.0.1",
         "0.0.0.0", "gpu.local", "localhost.", "127.1", "fe80::1%eth0", "::1%lo", "[::1]", " 127.0.0.1",
         "127.0.0.01", "::", "0:0:0:0:0:0:0:1", "1.2.3.4.5", "lOcAlHoSt", "İ"]
hosts = [{"host": h, "out": is_loopback(h)} for h in HOSTS]

cfgs = []
SPECS = ["", "dexter", "dexter:ws://127.0.0.1:8770/ws", " Dexter : wss://gpu.example:443/ws ", "other",
         "dexter:http://x/ws", "dexter:ws://x/other", "dexter:ws://x/ws?a=1", "dexter:ws://10.0.0.5:8765/ws",
         "dexter:ws://gpu.example:8765/ws", "off", " OFF ", "none", "None", "dexter:", "DEXTER", ":", "é:x",
         "dexter:wss://me:secret" + at + "gpu.example/ws", "dexter:ws://localhost:8770/ws", "dexter:ws://[::1]:8770/ws",
         "dexter:ws://[hunter2/ws", "openai:gpt"]
for dexter_url in ("", "ws://127.0.0.1:8770/ws", "ws://10.1.2.3:8765/ws", "http://bad/ws"):
    for allow in (False, True):
        cfg = Config(dexter_url=dexter_url, dexter_allow_cleartext=allow, pointer_max_seconds=7.5,
                     pointer_max_presses=3)
        for spec in SPECS:
            row = {"spec": spec, "dexter_url": dexter_url, "allow": allow}
            try:
                row["pointer_url"] = pointer_url(spec, cfg)
            except PointerError as exc:
                row["pointer_url_error"] = str(exc)
            try:
                p = get_pointer(spec, cfg)
                row["get_pointer"] = None if p is None else {
                    "url": p.url, "max_seconds": p.max_seconds, "max_presses": p.max_presses,
                    "max_scrolls": p.max_scrolls, "package_version": p.package_version, "guard": p.guard is not None,
                    "draw_cursor": p.draw_cursor, "name": p.name}
            except PointerError as exc:
                row["get_pointer_error"] = str(exc)
            cfgs.append(row)

guards = []
for box in ("", "100,80,300,220", " 1, 2 ,3,4", "1_0,2,3,4", "+1,-2,3,4", "١,2,3,4", "1,2,3", "1,2,3,4,5",
            "a,b,c,d", "1.0,2,3,4", "0x1,2,3,4", ",,,", "1,2,3,4,", "  ", "１,2,3,4", "1 0,2,3,4", "-0,0,0,0",
            "99999999999999999999,0,0,0", "1__0,2,3,4", "_1,2,3,4", "1\n,2,3,4"):
    row = {"box": box}
    try:
        g = guard_for(Config(pointer_guard_box=box))
        row["guard"] = g is not None
        if g is not None:
            vals = [int(v) for v in box.split(",")]
            row["parsed"] = [str(v) for v in vals]
    except PointerError as exc:
        row["error"] = str(exc)
    guards.append(row)

# ------------------------------------------------------------------ images
images = {"lit_bbox": [], "jpeg_bbox": [], "cursor": None, "encode": []}


def raw_image(w, h, fill_fn):
    data = bytearray()
    for y in range(h):
        for x in range(w):
            data += bytes(fill_fn(x, y))
    return Image.frombytes("RGB", (w, h), bytes(data))


NEAR = [(0, 0, 0), (24, 24, 24), (25, 25, 25), (23, 25, 24), (0, 0, 120), (0, 40, 0), (40, 0, 0), (0, 0, 130),
        (31, 20, 22), (255, 255, 255), (10, 30, 25), (24, 25, 24), (0, 62, 0), (0, 0, 207), (97, 0, 0)]
for i in range(120):
    w, h = rng.randint(1, 24), rng.randint(1, 24)
    density = rng.choice([0.0, 0.01, 0.05, 0.3])
    img = raw_image(w, h, lambda x, y: rng.choice(NEAR) if rng.random() < density else (0, 0, 0))
    bb = lit_bbox(img)
    images["lit_bbox"].append({"w": w, "h": h, "rgb": b64(img.tobytes()), "out": list(bb) if bb else None})

W, H = 400, 300
APP = (100, 80, 300, 220)


def masked_jpeg(outside=False, quality=90, app=APP, gray=(200, 200, 200), mode="RGB"):
    im = Image.new("RGB", (W, H), "black")
    im.paste(gray, app)
    if outside:
        im.paste((255, 255, 255), (0, 0, 60, 60))
    if mode != "RGB":
        im = im.convert(mode)
    buf = BytesIO()
    im.save(buf, "JPEG", quality=quality)
    return buf.getvalue()


for args in ({}, {"outside": True}, {"quality": 50}, {"app": (0, 0, 400, 300)}, {"app": (399, 299, 400, 300)},
             {"gray": (30, 30, 30)}, {"gray": (20, 20, 20)}, {"mode": "L"}, {"app": (10, 290, 390, 300)},
             {"quality": 10, "gray": (40, 40, 40)}):
    jp = masked_jpeg(**args)
    with Image.open(BytesIO(jp), formats=["JPEG"]) as im:
        im.load()
        img = im.convert("RGB")
    bb = lit_bbox(img)
    images["jpeg_bbox"].append({"args": {k: list(v) if isinstance(v, tuple) else v for k, v in args.items()},
                                "jpeg": b64(jp), "out": list(bb) if bb else None})

# The cursor Pillow draws: offsets from the cursor point, on a gray canvas.
canvas = Image.new("RGB", (60, 60), (128, 128, 128))
ImageDraw.Draw(canvas).polygon([(20 + a, 20 + b) for a, b in dx.CURSOR], fill=(255, 255, 255), outline=(0, 0, 0))
cursor_px = []
for y in range(60):
    for x in range(60):
        p = canvas.getpixel((x, y))
        if p != (128, 128, 128):
            cursor_px.append([x - 20, y - 20, p[0]])
images["cursor"] = cursor_px


class _P(dx.DexterPointer):
    pass


ptr = _P("ws://127.0.0.1:8770/ws")
for i in range(80):
    w, h = rng.randint(4, 48), rng.randint(4, 40)
    src = raw_image(w, h, lambda x, y: (rng.randrange(256), rng.randrange(256), rng.randrange(256)))
    cx0, cy0 = rng.randint(0, w - 1), rng.randint(0, h - 1)
    cap = Rect(cx0, cy0, rng.randint(1, w - cx0), rng.randint(1, h - cy0))
    if rng.random() < 0.15:  # a capture that runs past the image (Pillow pads with black)
        cap = Rect(rng.randint(-5, w), rng.randint(-5, h), rng.randint(1, 30), rng.randint(1, 30))
    cursor = rng.choice([None, (cap.x + rng.randint(-25, cap.w + 5), cap.y + rng.randint(-25, cap.h + 5)),
                         (cap.x + cap.w // 2, cap.y + cap.h // 2)])
    draw = rng.random() < 0.85
    ptr.draw_cursor = draw
    crop = src.crop((cap.x, cap.y, cap.x + cap.w, cap.y + cap.h))
    if draw and cursor is not None:
        cxx, cyy = cursor[0] - cap.x, cursor[1] - cap.y
        ImageDraw.Draw(crop).polygon([(cxx + a, cyy + b) for a, b in dx.CURSOR], fill=(255, 255, 255),
                                     outline=(0, 0, 0))
    jp = ptr._encode(src, cap, cursor)
    with Image.open(BytesIO(jp)) as im:
        assert im.size == (cap.w, cap.h)
    images["encode"].append({"w": w, "h": h, "rgb": b64(src.tobytes()), "cap": [cap.x, cap.y, cap.w, cap.h],
                             "cursor": list(cursor) if cursor else None, "draw": draw, "out": b64(crop.tobytes())})

consts = {
    "PROTOCOL_VERSION": wire.PROTOCOL_VERSION, "STATE_WIDTH": wire.STATE_WIDTH, "MAX_ROWS": wire.MAX_ROWS,
    "MOVE_MIN_PX": gs.MOVE_MIN_PX, "DRAG_MIN_PX": gs.DRAG_MIN_PX, "SCROLL_PX": gs.SCROLL_PX,
    "JPEG_QUALITY": dx.JPEG_QUALITY, "LIT": dx.LIT, "WARMUP_TIMEOUT_S": dx.WARMUP_TIMEOUT_S,
    "STEP_TIMEOUT_S": dx.STEP_TIMEOUT_S, "OPEN_TIMEOUT_S": dx.OPEN_TIMEOUT_S, "CURSOR": dx.CURSOR,
    "PRESSES": list(dx.PRESSES),
}

doc = {"module": "starling.point", "consts": consts, "wire_encode": encode, "wire_decode": decode, "classify": cls,
       "to_px": px, "presses_twice": twice, "lanes": lanes, "steps": steps_scripts, "summary": summaries,
       "urls": urls, "hosts": hosts, "configs": cfgs, "guards": guards, "images": images}
text = json.dumps(doc, ensure_ascii=False, indent=None, allow_nan=False, separators=(",", ":"))
OUT.write_text(text + "\n", encoding="utf-8")
print(OUT, len(text), {k: len(v) for k, v in doc.items() if isinstance(v, list)})
