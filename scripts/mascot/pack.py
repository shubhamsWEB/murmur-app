#!/usr/bin/env python3
"""Turns the mascot's rendered frames (scripts/mascot/render.py) into the ones the app shows.

    python3 scripts/mascot/pack.py RENDERED Resources/Mascot        (needs Pillow)

Each 480x640 render is cut to the part the bird ever uses and scaled to 236x260, twice LiveMascot.size in points,
as WebP with its clear background kept. LiveMascot.offset places that frame over the orb's centre.
"""
import glob
import os
import sys

from PIL import Image

LEFT, RIGHT, TOP, BOTTOM = 16, 464, 26, 520  # in the 480x640 render
SIZE = (236, 260)


def main(rendered: str, out: str) -> None:
    for clip in ["Idle", "Listening", "Thinking", "Done"]:
        os.makedirs(os.path.join(out, clip), exist_ok=True)
        for number, path in enumerate(sorted(glob.glob(os.path.join(rendered, clip, "*.png"))), 1):
            frame = Image.open(path).convert("RGBA").crop((LEFT, TOP, RIGHT, BOTTOM))
            # Scaled with colour weighted by how solid it is, so the edges don't pick up a dark fringe.
            small = frame.convert("RGBa").resize(SIZE, Image.LANCZOS).convert("RGBA")
            small.save(os.path.join(out, clip, f"{number:04d}.webp"), "WEBP", quality=90, method=6, alpha_quality=100)


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
