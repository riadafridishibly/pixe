#!/usr/bin/env bash
# Rebuilds icons.ttf: the Lucide icons pixe uses (ISC, see LICENSE-lucide),
# cut from lucide-static's icon font. Add a codepoint here and to ui.Icon.
#   e0f5 house
#   e06e chevron-left
#   e06f chevron-right
#   e0f9 info
#   e1b2 x
#   e111 map-pin
#   e09e copy
#   e06c check
#   e0d7 folder
#   e29a sliders-horizontal
#   e148 rotate-ccw
#   e0ff layout-grid
#   e1d9 layout-list
#   e063 calendar
set -euo pipefail
cd "$(dirname "$0")"
version=1.84.0
codepoints=U+E0F5,U+E06E,U+E06F,U+E0F9,U+E1B2,U+E111,U+E09E,U+E06C,U+E0D7,U+E29A,U+E148,U+E0FF,U+E1D9,U+E063
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -sSfL -o "$tmp/lucide.ttf" "https://unpkg.com/lucide-static@$version/font/lucide.ttf"
curl -sSfL -o LICENSE-lucide "https://unpkg.com/lucide-static@$version/LICENSE"
# Its ligature table doesn't parse with fontTools, and pixe doesn't need it.
uv run -q --with fonttools python -I - "$tmp/lucide.ttf" "$codepoints" <<'PY'
import sys
from fontTools.ttLib import TTFont
from fontTools import subset
font = TTFont(sys.argv[1])
for t in ("GSUB", "GPOS", "FFTM"):
    if t in font: del font[t]
opts = subset.Options()
opts.hinting = False
opts.name_IDs = ["*"]
opts.notdef_outline = True
s = subset.Subsetter(opts)
s.populate(unicodes=subset.parse_unicodes(sys.argv[2]))
s.subset(font)
font.save("icons.ttf")
PY
