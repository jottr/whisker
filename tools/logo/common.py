"""Shared constants and helpers for the logo build scripts.

Everything here is keyed to logo-traced.svg, which is a fixed input, so the
path indices below are stable.
"""
import re
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
BUILD = HERE / "build"
TRACED = HERE / "logo-traced.svg"
OUT = ROOT / "docs" / "assets" / "logo.svg"

# Indices into the traced path list, in document order.
WORDMARK = [3, 4, 13, 9, 7, 5, 6, 8]  # traced glyphs w h i-dot i-stem s k e r
WHISKERS = [18, 19, 20, 21]           # the cream whiskers
SPARKLES = [22, 24, 25]               # the orange bursts, anchored to the 'r'

NAVY = "#031B39"
WHITE = "#FFFFFF"

# Geometry measured off the traced wordmark and artwork, in viewBox units.
INK_LEFT = 543.0
INK_RIGHT = 1357.0
ART_BOTTOM = 418.0    # the wordmark bottom-aligns to this
TRACED_BASE = 343.0   # baseline of the original traced wordmark

SUPERSAMPLE = 2       # raster stages work at 2x, then scale back down
VIEW_W = 1536

_PATH = re.compile(
    r'<path d="[^"]+" fill="#[0-9A-Fa-f]+" transform="translate\([-\d.]+,[-\d.]+\)"/>'
)


def load_traced():
    """Return (svg_open_tag, [path elements]) from the traced input."""
    src = TRACED.read_text()
    els = _PATH.findall(src)
    if len(els) != 31:
        raise SystemExit(f"{TRACED.name}: expected 31 paths, found {len(els)}")
    return re.search(r"<svg[^>]*>", src).group(0), els


def wrap(head, elements):
    return head + "".join(elements) + "</svg>"


def path_attrs(el):
    """Pull (d, transform) out of a path element; transform may be ''."""
    d = re.search(r'\sd="([^"]+)"', el).group(1)
    tf = re.search(r'\stransform="([^"]+)"', el)
    return d, (f' transform="{tf.group(1)}"' if tf else "")
