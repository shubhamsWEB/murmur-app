"""Records what starling/privacy.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/privacy.json. Frames are JPEGs Pillow writes (quality 70,
as the clients send) of dark screens with lit windows, gradients and noise; for each, the gray pixels Pillow decodes
(hex, to hold a port's JPEG decoder to libjpeg's), lit_outside over boxes (inside, edges, clipped, outside the
frame), lit_outside_rects over window rects and pads, and check() at limits. Also box_around, FrameGuard sequences
(rects learned per size, unknown sizes held, a tripped guard) and the `:g` and `:.2%` texts its messages use.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/privacy.py
"""

from __future__ import annotations

import io
import json
import random
from pathlib import Path

from PIL import Image, ImageDraw

from starling import privacy as p

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/privacy.json"
rng = random.Random(143)


def jpeg_of(im, quality=70, **options):
    buf = io.BytesIO()
    im.save(buf, format="JPEG", quality=quality, **options)
    return buf.getvalue()


def screen(w, h, windows, noise=0, mode="RGB", gradient=False):
    im = Image.new(mode, (w, h), 0 if mode == "L" else (0, 0, 0))
    d = ImageDraw.Draw(im)
    for x0, y0, x1, y1, color in windows:
        d.rectangle((x0, y0, x1, y1), fill=color if mode != "L" else color[0])
    if gradient:
        px = im.load()
        for y in range(h):
            for x in range(w // 3):
                v = (x * 255) // max(1, w // 3)
                px[x, y] = (v, v // 2, 255 - v) if mode != "L" else v
    for _ in range(noise):
        x, y = rng.randrange(w), rng.randrange(h)
        v = rng.randrange(256)
        im.putpixel((x, y), (v, v, v) if mode != "L" else v)
    return im


frames_spec = [
    ("dark", screen(64, 48, [])),
    ("one window", screen(64, 48, [(10, 8, 40, 30, (240, 240, 240))])),
    ("two windows", screen(96, 64, [(5, 5, 30, 25, (200, 220, 255)), (50, 30, 90, 60, (255, 255, 255))])),
    ("dim window", screen(64, 48, [(10, 10, 50, 40, (20, 25, 30))])),
    ("noise", screen(64, 48, [(10, 8, 40, 30, (240, 240, 240))], noise=60)),
    ("gradient", screen(80, 40, [(40, 5, 70, 35, (128, 200, 90))], gradient=True)),
    ("gray jpeg", screen(48, 32, [(4, 4, 20, 20, (180, 0, 0))], mode="L")),
    ("odd size", screen(33, 17, [(3, 2, 15, 10, (255, 0, 0)), (20, 5, 31, 16, (0, 255, 0))])),
]
boxes = [(10, 8, 40, 30), (0, 0, 63, 47), (-10, -10, 100, 100), (100, 100, 200, 200), (5, 5, 5, 5), (10, 8, 39, 29),
         (0, 0, 0, 0), (-5, 0, 20, 47), (40, 30, 10, 8)]
rect_sets = [[[10, 8, 31, 23]], [[10, 8, 30, 22]], [], [[0, 0, 64, 48]], [[5, 5, 26, 21], [50, 30, 41, 31]],
             [[-3, -3, 10, 10]], [[200, 200, 10, 10]]]

# Encodings the clients may send: other subsampling, quality, restart markers, sizes; and a progressive JPEG.
busy = screen(101, 67, [(10, 8, 60, 40, (240, 240, 240)), (70, 20, 99, 66, (30, 160, 250))], noise=300, gradient=True)
options = {"4:4:4": {"subsampling": 0}, "4:2:2": {"subsampling": 1}, "q95": {"quality": 95}, "q20": {"quality": 20},
           "restarts": {"restart_marker_blocks": 3}, "restart rows": {"restart_marker_rows": 1},
           "progressive": {"progressive": True}}
frames_spec += [(f"busy {k}", (busy, v)) for k, v in options.items()]
frames_spec += [("busy", busy), ("tiny", screen(1, 1, [(0, 0, 0, 0, (255, 255, 255))])),
                ("narrow", screen(3, 40, [(0, 5, 2, 30, (200, 100, 50))], noise=10)),
                ("wide", screen(70, 2, [(5, 0, 60, 1, (10, 250, 10))]))]

frames = []
for name, im in frames_spec:
    im, opts = im if isinstance(im, tuple) else (im, {})
    jpeg = jpeg_of(im, **opts)
    with Image.open(io.BytesIO(jpeg)) as dec:
        gray = dec.convert("L")
    row = {"name": name, "jpeg": jpeg.hex(), "progressive": bool(opts.get("progressive")), "size": list(gray.size),
           "gray": gray.tobytes().hex(),
           "lit_outside": [], "lit_outside_rects": [], "check": []}
    for b in boxes:
        try:
            row["lit_outside"].append({"box": list(b), "out": p.lit_outside(jpeg, b)})
        except ValueError as e:
            row["lit_outside"].append({"box": list(b), "error": str(e)})
    for rects in rect_sets:
        for pad in (0, 6, 20):
            row["lit_outside_rects"].append({"rects": rects, "pad": pad, "out": p.lit_outside_rects(jpeg, rects, pad)})
    for b in boxes[:4]:
        for limit in (0.0, 0.02, 1.0):
            try:
                p.check(jpeg, b, limit)
                row["check"].append({"box": list(b), "limit": limit, "error": None})
            except RuntimeError as e:
                row["check"].append({"box": list(b), "limit": limit, "error": str(e)})
    frames.append(row)

around = []
for pts, mx, my in [([(10, 20, 30, 40)], 60, 80), ([(10, 20, 30, 40), (100, 5, 10, 10), (-5, 50, 5, 5)], 60, 80),
                    ([(0, 0, 0, 0)], 0, 0), ([(5, 5, 1, 1), (7, 7, 1, 1)], 2, 3)]:
    around.append({"points": [list(x) for x in pts], "margin_x": mx, "margin_y": my, "out": list(p.box_around(pts, mx, my))})

jpegs = {r["name"]: bytes.fromhex(r["jpeg"]) for r in frames}


def guard_run(rects, size, limit, feeds):
    g = p.FrameGuard(rects, size=size, limit=limit) if size is not None else p.FrameGuard(rects, limit=limit)
    out = []
    for f in feeds:
        if f[0] == "learn":
            g.learn(f[1], f[2])
            out.append({"learn": [f[1], f[2]], "unknown": list(g.unknown) if g.unknown else None})
            continue
        ok = g(jpegs[f])
        out.append({"frame": f, "ok": ok, "passed": g.passed, "blocked": g.blocked, "held": g.held,
                    "tripped": g.tripped, "worst": g.worst, "unknown": list(g.unknown) if g.unknown else None})
    return {"rects": rects, "size": list(size) if size else None, "limit": limit, "feeds": out,
            "log": [list(x) for x in g.log]}


guards = [
    guard_run([[10, 8, 31, 23]], None, 0.005, ["one window", "dark", "two windows", "one window"]),
    guard_run([[10, 8, 31, 23]], (64, 48), 0.005, ["one window", "odd size", ("learn", (33, 17), [[0, 0, 33, 17]]),
                                                   "odd size", "noise"]),
    guard_run([], None, 0.005, ["dark", "one window"]),
    guard_run([[10, 8, 31, 23], [1, 2, 0, 5], "bad", [1, 2, 3]], (64, 48), 0.5, ["noise", "dark"]),
    guard_run([[5.7, 5.2, 26.9, 21.1], [50, 30, 41, 31]], (96, 64), 0.005, ["two windows", "dim window"]),
]

fmts = [[x, format(x, "g"), format(x, ".2%"), format(x, ".1%")] for x in
        (0.0, 2.0, 2.5, 0.005, 0.12345, 1.0, 0.00001, 123456789.0, 1e-7, 0.999999, 0.019999, 1 / 3)]

OUT.write_text(json.dumps({"module": "starling.privacy", "lit": p.LIT, "max_lit_outside": p.MAX_LIT_OUTSIDE,
                           "frames": frames, "box_around": around, "guards": guards, "formats": fmts},
                          ensure_ascii=False, indent=1, allow_nan=False) + "\n", encoding="utf-8")
print(OUT, len(frames), len(guards))
