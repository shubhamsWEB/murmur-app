"""Records what starling/capture/gate.py (Starling @ e369e3e, MIT) does with Pillow, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/capture_gate.json: fit_size over sizes; Pillow's convert
(RGB/RGBA to L, RGBA to RGB) and BILINEAR resize (what downscale and thumbnail use) over seeded random images of
several sizes and modes, down, up and lopsided, as raw bytes in hex; thumbnail, downscale and diff_score; ChangeGate
check sequences over solid and random images; encode_jpeg's header and size class (the bytes are libjpeg's).

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/capture_gate.py
"""

from __future__ import annotations

import json
import random
from pathlib import Path

from PIL import Image

from starling.capture import gate as g

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/capture_gate.json"
rng = random.Random(395)


def rand_image(mode, w, h, smooth=False):
    bands = {"L": 1, "RGB": 3, "RGBA": 4}[mode]
    if smooth:
        data = bytes(((x * 7 + y * 3 + b * 50 + rng.randrange(8)) % 256) for y in range(h) for x in range(w)
                     for b in range(bands))
    else:
        data = bytes(rng.randrange(256) for _ in range(w * h * bands))
    return Image.frombytes(mode, (w, h), data)


def img(im):
    return {"mode": im.mode, "size": list(im.size), "hex": im.tobytes().hex()}


fit = []
for w, h, m in [(3024, 1964, 1280), (800, 600, 1280), (1280, 800, 1280), (1281, 1, 1280), (1, 5000, 1280),
                (2560, 1600, 1280), (1920, 1080, 1280), (3000, 3000, 1280), (100, 3, 10), (3, 100, 10), (5, 5, 1),
                (1000, 1, 3), (2, 3, 1), (1366, 768, 1280), (1500, 999, 1000), (1500, 1001, 1000), (7, 5, 2),
                (2880, 1800, 1280), (5120, 2880, 1280), (3456, 2234, 1280), (2000, 1250, 999), (0, 0, 10)]:
    fit.append({"args": [w, h, m], "out": list(g.fit_size(w, h, m))})

convert = []
for mode, w, h in [("RGB", 7, 5), ("RGBA", 6, 4), ("RGB", 16, 1), ("RGBA", 3, 3)]:
    im = rand_image(mode, w, h)
    convert.append({"src": img(im), "L": img(im.convert("L"))})
    if mode == "RGBA":
        convert.append({"src": img(im), "RGB": img(im.convert("RGB"))})

resize = []
for mode, (w, h), sizes in [
    ("L", (37, 23), [(10, 6), (36, 23), (37, 22), (74, 46), (5, 40), (1, 1), (96, 60), (13, 13)]),
    ("RGB", (37, 23), [(10, 6), (20, 12), (37, 11), (96, 60), (3, 2)]),
    ("RGB", (200, 100), [(96, 60), (100, 50), (128, 64), (7, 3)]),
    ("RGBA", (21, 13), [(10, 6), (42, 26), (7, 13)]),
    ("L", (1, 1), [(3, 2)]),
    ("RGB", (64, 48), [(16, 12)]),
    # Taller than wide: Pillow 13 runs the vertical pass first when the height shrinks by more than twice the width.
    ("L", (20, 90), [(7, 30), (19, 40), (20, 31), (40, 10), (18, 86)]),
    ("RGB", (30, 120), [(10, 40), (29, 50), (60, 20)]),
    ("RGBA", (12, 60), [(5, 20), (12, 7)]),
    ("L", (90, 20), [(30, 7), (89, 10)]),
]:
    for smooth in (False, True):
        im = rand_image(mode, w, h, smooth)
        for size in sizes:
            resize.append({"src": img(im), "size": list(size), "out": img(im.resize(size, Image.Resampling.BILINEAR))})
# Transparent pixels, then alpha 0 and 255 only.
rgba = Image.frombytes("RGBA", (4, 2), bytes([255, 0, 0, 0, 0, 255, 0, 255, 10, 20, 30, 128, 200, 100, 50, 1,
                                               0, 0, 0, 0, 255, 255, 255, 255, 1, 2, 3, 254, 90, 80, 70, 60]))
resize.append({"src": img(rgba), "size": [3, 1], "out": img(rgba.resize((3, 1), Image.Resampling.BILINEAR))})
resize.append({"src": img(rgba), "size": [8, 4], "out": img(rgba.resize((8, 4), Image.Resampling.BILINEAR))})

thumbs = []
for mode, w, h, smooth in [("RGB", 200, 100, False), ("RGB", 300, 190, True), ("RGBA", 50, 40, True), ("L", 96, 60, False),
                           ("RGB", 40, 20, True)]:
    im = rand_image(mode, w, h, smooth)
    thumbs.append({"src": img(im), "thumbnail": img(g.thumbnail(im))})

down = []
for mode, w, h, m in [("RGB", 300, 200, 128), ("RGB", 100, 300, 64), ("L", 50, 50, 64), ("RGBA", 90, 40, 30)]:
    im = rand_image(mode, w, h, True)
    down.append({"src": img(im), "max_edge": m, "out": img(g.downscale(im, m))})

diffs = []
a = g.thumbnail(rand_image("RGB", 120, 80, True))
b = g.thumbnail(rand_image("RGB", 120, 80, True))
diffs.append({"a": None, "b": img(b), "out": g.diff_score(None, b)})
diffs.append({"a": img(a), "b": img(b), "out": g.diff_score(a, b)})
diffs.append({"a": img(a), "b": img(a), "out": g.diff_score(a, a)})
black, white = Image.new("L", (96, 60), 0), Image.new("L", (96, 60), 255)
diffs.append({"a": img(black), "b": img(white), "out": g.diff_score(black, white)})

gates = []
for threshold, heartbeat, seq in [
    (2.0, 1.0, [("black", 0.0), ("black", 0.2), ("white", 0.4), ("white", 1.5)]),
    (1.5, 2.0, [("r1", 0.0), ("r1", 0.5), ("r2", 1.0), ("r2", 3.0), ("black", 3.1), ("black", 5.1), ("black", 5.0)]),
    (0.0, 10.0, [("black", 0.0), ("black", 0.1)]),
    (300.0, 0.5, [("white", 0.0), ("black", 0.4), ("black", 0.5), ("white", 0.6)]),
]:
    images = {"black": Image.new("RGB", (200, 100), "black"), "white": Image.new("RGB", (200, 100), "white"),
              "r1": rand_image("RGB", 60, 40, True), "r2": rand_image("RGB", 60, 40, False)}
    gate = g.ChangeGate(threshold, heartbeat)
    steps = []
    for name, t in seq:
        keep, changed, score = gate.check(images[name], t)
        steps.append({"image": name, "t": t, "out": [keep, changed, score]})
    gates.append({"threshold": threshold, "heartbeat_s": heartbeat,
                  "images": {k: img(v) for k, v in images.items() if k.startswith("r")}, "steps": steps})

jpeg = g.encode_jpeg(Image.new("RGB", (64, 32), (10, 200, 30)))
OUT.write_text(json.dumps({"module": "starling.capture.gate", "thumb": list(g.THUMB), "fit_size": fit,
                           "convert": convert, "resize": resize, "thumbnail": thumbs, "downscale": down,
                           "diff_score": diffs, "change_gate": gates,
                           "jpeg": {"head": jpeg[:2].hex(), "tail": jpeg[-2:].hex()}},
                          indent=1, allow_nan=False) + "\n", encoding="utf-8")
print(OUT, len(resize))
