"""Stage 2 -- build the white outline that sits behind the cat and terminal.

The obvious approach is to stroke each artwork path white and draw the whole
stroke group under every fill, so interior edges get painted over and only the
outside survives. That works, but it outlines the whiskers too, and the cream
whiskers should not be outlined: they already read at 18:1 against a dark page.

The cream whiskers cannot simply be dropped from the stroke pass, because the
navy under-strokes beneath them are welded into the cat's main body contour --
path 0 has only three subpaths and two of them are the holes stage 1 patches.
There is no subpath to exclude.

So build the outline from the rendered silhouette instead: raster everything
except the cream whiskers, grow it by the stroke half-width, and trace that.
The navy whisker strokes stay in and keep an outer edge, which they need, being
near-invisible on dark. The cream on top of them does not get one.

--open R applies a morphological opening of radius R first, which drops
anything thinner than the structuring element. It is off by default; R=12 also
strips the navy whiskers, which is usually not what you want.

Writes build/arthalo.svgfrag.
"""
import argparse
import re
import subprocess

import numpy as np
from PIL import Image

from common import (BUILD, SPARKLES, SUPERSAMPLE, VIEW_W, WHISKERS, WHITE,
                    WORDMARK, load_traced, path_attrs, wrap)

ap = argparse.ArgumentParser()
ap.add_argument("--stroke", type=float, default=5.0, help="outline width in viewBox units")
ap.add_argument("--open", type=float, default=0.0, dest="opening",
                help="morphological opening radius; drops protrusions thinner than it")
args, _ = ap.parse_known_args()  # build.sh forwards flags meant for setword.py too

BUILD.mkdir(exist_ok=True)
head, els = load_traced()
# The wordmark is replaced later, the sparkles are decoration that moves with
# it, and the cream whiskers are deliberately left un-outlined.
skip = set(WORDMARK) | set(SPARKLES) | set(WHISKERS)
art = [e for i, e in enumerate(els) if i not in skip]
patch = (BUILD / "holepatch.svgfrag").read_text()
(BUILD / "sil.svg").write_text(wrap(head, [patch] + art))
subprocess.run(["rsvg-convert", "-w", str(VIEW_W * SUPERSAMPLE),
                "-o", BUILD / "sil.png", BUILD / "sil.svg"], check=True)

mask = np.array(Image.open(BUILD / "sil.png").convert("RGBA"))[..., 3] > 128


def grow(a, steps):
    """Octagonal approximation of a disc: alternate 4- and 8-neighbour passes."""
    for i in range(int(round(steps))):
        p = np.pad(a, 1)
        b = p[1:-1, 1:-1] | p[:-2, 1:-1] | p[2:, 1:-1] | p[1:-1, :-2] | p[1:-1, 2:]
        if i % 2:
            b |= p[:-2, :-2] | p[:-2, 2:] | p[2:, :-2] | p[2:, 2:]
        a = b
    return a


def shrink(a, steps):
    return ~grow(~a, steps)


sil = mask
if args.opening > 0:
    sil = grow(shrink(sil, args.opening * SUPERSAMPLE), args.opening * SUPERSAMPLE)
halo = grow(sil, args.stroke / 2 * SUPERSAMPLE)
print(f"silhouette {mask.sum()}px -> halo {halo.sum()}px (at {SUPERSAMPLE}x)")

Image.fromarray(np.where(halo, 0, 255).astype(np.uint8)).save(BUILD / "halo.png")
subprocess.run(["vtracer", "-i", BUILD / "halo.png", "-o", BUILD / "halo.svg",
                "--colormode", "bw", "-m", "spline", "-f", "8",
                "--path_precision", "2"], check=True)

out = []
for el in re.findall(r"<path\b[^>]*/>", (BUILD / "halo.svg").read_text()):
    d, tf = path_attrs(el)
    out.append(f'<path d="{d}" fill="{WHITE}"{tf}/>')
frag = f'<g transform="scale({1 / SUPERSAMPLE:g})">' + "".join(out) + "</g>"
(BUILD / "arthalo.svgfrag").write_text(frag)
print(f"wrote {len(out)} halo paths -> build/arthalo.svgfrag")
