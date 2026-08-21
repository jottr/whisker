"""Stage 1 -- backfill enclosed holes left by the original trace.

The vectorizer left two enclosed transparent gaps where the right whiskers meet
the head, about 1000px in total. They were invisible while nothing outlined
them, because a hole against a dark page just reads as slightly darker navy.
Once stage 2 started drawing an outline around the silhouette, it traced the
holes too and they showed up as dark wedges ringed in white.

Find them by flood-filling transparency inward from the image border: whatever
transparency that cannot reach is enclosed, and therefore a hole. Dilate each
one so it tucks under the surrounding artwork, trace it, and paint it navy
underneath everything.

Writes build/holepatch.svgfrag.
"""
import re
import subprocess
from collections import deque

import numpy as np
from PIL import Image

from common import BUILD, NAVY, SUPERSAMPLE, VIEW_W, WORDMARK, load_traced, path_attrs, wrap

DILATE = 3  # viewBox units to grow each patch, so it tucks under the artwork

BUILD.mkdir(exist_ok=True)
head, els = load_traced()
art = [e for i, e in enumerate(els) if i not in WORDMARK]
(BUILD / "art.svg").write_text(wrap(head, art))
subprocess.run(["rsvg-convert", "-w", str(VIEW_W * SUPERSAMPLE),
                "-o", BUILD / "art.png", BUILD / "art.svg"], check=True)

trans = np.array(Image.open(BUILD / "art.png").convert("RGBA"))[..., 3] < 128
h, w = trans.shape

outside = np.zeros_like(trans)
q = deque()
for y in range(h):
    for x in (0, w - 1):
        if trans[y, x] and not outside[y, x]:
            outside[y, x] = True
            q.append((y, x))
for x in range(w):
    for y in (0, h - 1):
        if trans[y, x] and not outside[y, x]:
            outside[y, x] = True
            q.append((y, x))
while q:
    y, x = q.popleft()
    for dy, dx in ((1, 0), (-1, 0), (0, 1), (0, -1)):
        ny, nx = y + dy, x + dx
        if 0 <= ny < h and 0 <= nx < w and trans[ny, nx] and not outside[ny, nx]:
            outside[ny, nx] = True
            q.append((ny, nx))

holes = trans & ~outside
print(f"enclosed hole pixels: {holes.sum()} (at {SUPERSAMPLE}x)")

m = holes
for _ in range(DILATE * SUPERSAMPLE):
    p = np.pad(m, 1)
    m = p[1:-1, 1:-1] | p[:-2, 1:-1] | p[2:, 1:-1] | p[1:-1, :-2] | p[1:-1, 2:]

if not m.any():
    (BUILD / "holepatch.svgfrag").write_text("")
    raise SystemExit("no holes found; nothing to patch")

Image.fromarray(np.where(m, 0, 255).astype(np.uint8)).save(BUILD / "holes.png")
subprocess.run(["vtracer", "-i", BUILD / "holes.png", "-o", BUILD / "holes.svg",
                "--colormode", "bw", "-m", "spline", "-f", "2",
                "--path_precision", "2"], check=True)

out = []
for el in re.findall(r"<path\b[^>]*/>", (BUILD / "holes.svg").read_text()):
    d, tf = path_attrs(el)
    out.append(f'<path d="{d}" fill="{NAVY}"{tf}/>')
frag = f'<g transform="scale({1 / SUPERSAMPLE:g})">' + "".join(out) + "</g>"
(BUILD / "holepatch.svgfrag").write_text(frag)
print(f"wrote {len(out)} patch paths -> build/holepatch.svgfrag")
