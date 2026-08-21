# Logo build

This directory generates `docs/assets/logo.svg`, the logo in the project
README. The generated SVG is committed. You only need these scripts when you
want to change the logo.

## Usage

```sh
just logo              # or: ./tools/logo/build.sh
```

The build writes `docs/assets/logo.svg`. Check the result before you commit
it. The outline is invisible on a light page by design, so render it on a dark
background to inspect it:

```sh
rsvg-convert -w 3072 -b '#0D1117' -o /tmp/logo.png docs/assets/logo.svg
```

## Requirements

| Tool | Install | Used for |
|---|---|---|
| `uv` | `brew install uv` | Runs the Python stages with their dependencies |
| `rsvg-convert` | `brew install librsvg` | Rasterises SVG for the mask stages |
| `vtracer` | `cargo install vtracer` | Traces masks back to paths |

The Python dependencies are not installed globally. `build.sh` passes them to
`uv run --with`, so they live in an ephemeral environment.

`build.sh` downloads the Rubik variable font into `build/` on first run. Rubik
is licensed under the SIL Open Font License 1.1. The font is a build input, so
it is not committed. `build/` is ignored by git.

## Input

`logo-traced.svg` is the source artwork. It holds 31 paths: the cat, the
terminal window, the sparkles, and a traced version of the wordmark. The build
keeps the artwork and replaces the wordmark.

The build identifies paths by index into that file. `common.py` records which
index means what. Those indices are stable because the input never changes. If
you replace `logo-traced.svg`, you must re-derive them.

The artwork came from a raster logo. A vectoriser produced these paths after a
cleanup pass removed a near-black rim and about 29,000 anti-aliasing colours.
The original PNG is not in the working tree. You can recover it from commit
`17643d6` if you ever need to re-trace.

## Stages

`build.sh` runs three scripts in order. Each one depends on the previous.

### 1. `holepatch.py` — fill holes in the trace

The vectoriser left two enclosed transparent gaps where the right whiskers meet
the head. Nothing revealed them until stage 2 drew an outline. The outline then
traced each gap, and they appeared as dark wedges ringed in white.

The script flood-fills transparency inward from the image border. Transparency
that the fill cannot reach is enclosed, so it is a hole. The script grows each
hole by 3 units, traces it, and paints it navy under everything else. The
growth makes each patch tuck under the surrounding artwork.

### 2. `arthalo.py` — outline the artwork

The obvious approach is to stroke every artwork path white, then draw the whole
stroke group under every fill. Interior edges get painted over, and only the
outer silhouette survives. That approach works, but it outlines the whiskers
too.

The cream whiskers must not get an outline. They already read at 18:1 contrast
against a dark page. You cannot drop them from a per-path stroke pass, because
the navy under-strokes beneath them belong to the cat's main body contour. Path
0 has only three subpaths, and two of them are the holes from stage 1. No
subpath corresponds to a whisker.

So this stage builds the outline from the rendered silhouette instead. It
rasterises everything except the cream whiskers, grows the mask by half the
stroke width, and traces the result. The navy whisker strokes stay in the mask
and keep an outer edge. They need one, because navy on a dark page sits at
1.10:1 contrast. The cream on top of them gets no outline.

`--open R` applies a morphological opening first. An opening drops any
protrusion thinner than its radius. It is off by default. `--open 12` removes
the navy whisker outlines as well, which is usually wrong.

### 3. `setword.py` — set the wordmark, assemble the file

The traced wordmark carried the anti-aliasing wobble of the original raster.
This stage replaces those eight traced glyph paths with real Rubik outlines. It
shapes the word through HarfBuzz, so the kerning is the font's own. It then
converts the glyphs to paths. The finished SVG has no font dependency.

The stage holds the wordmark's ink box fixed at x 543 to 1357, which is where
the traced wordmark sat. It does not match the traced x-height. Rubik's
proportions differ from the original face, so one or the other must give.
Holding the width keeps the lockup with the cat intact. The cost is a slightly
smaller x-height: 108.5 against the traced 118.

The wordmark bottom-aligns with the artwork at y 418. The sparkles are anchored
to the `r`, so the stage shifts them by the same amount.

## Layer order

The order below makes the outlines work. Do not reorder it.

| Layer | What it does |
|---|---|
| artwork halo | Stage 2. A filled white silhouette. |
| hole patches | Stage 1. Navy. Hides the halo inside enclosed holes. |
| artwork fills | The cat and terminal. Hides all interior halo. |
| glyph halo | Stroked, as one group. |
| glyph fills | Navy, on top. |

The glyph halo is one group, drawn under all the glyph fills. A per-glyph
`paint-order` would let one letter's stroke bite into its neighbour. Rubik Bold
sets the letters close enough for that to happen.

## Changing the logo

| Change | How |
|---|---|
| Font weight | `./build.sh --weight 500`. Rubik's `wght` axis spans 300 to 900. |
| Outline width | `./build.sh --stroke 8`. Use `--stroke 0` to remove all outlines. |
| Outline colour | `WHITE` in `common.py`. The artwork's own outlines are cream `#FEFAE1`. |
| Vertical alignment | `ART_BOTTOM` in `common.py`. |
| Wordmark position | `INK_LEFT` and `INK_RIGHT` in `common.py`. |
| The word itself | `WORD` in `setword.py`. |

Both scripts ignore flags that belong to the other one. `build.sh` forwards
every flag to both.
