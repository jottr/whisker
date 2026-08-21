#!/usr/bin/env bash
# Regenerate docs/assets/logo.svg. See README.md in this directory.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build

for tool in rsvg-convert vtracer uv; do
    command -v "$tool" >/dev/null || {
        echo "missing: $tool (see tools/logo/README.md)" >&2
        exit 1
    }
done

# Rubik, SIL OFL 1.1. Not committed: it is a build input, not a source file.
if [ ! -f build/Rubik-VF.ttf ]; then
    echo "fetching Rubik variable font"
    curl -fsSL -o build/Rubik-VF.ttf \
        "https://github.com/google/fonts/raw/main/ofl/rubik/Rubik%5Bwght%5D.ttf"
    curl -fsSL -o build/Rubik-OFL.txt \
        "https://github.com/google/fonts/raw/main/ofl/rubik/OFL.txt"
fi

RASTER="--with numpy --with pillow"
GLYPH="--with fonttools --with uharfbuzz"

uv run --quiet $RASTER python holepatch.py
uv run --quiet $RASTER python arthalo.py "$@"
uv run --quiet $GLYPH  python setword.py "$@"
