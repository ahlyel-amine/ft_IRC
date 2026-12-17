#!/bin/bash
# Render every diagrams/*.svg to png/*.png at 2x with headless Chrome.
# Usage: docs/article/render.sh [name.svg ...]
set -e
cd "$(dirname "$0")"
CHROME="${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
mkdir -p png
files=("$@")
[ ${#files[@]} -eq 0 ] && files=(diagrams/*.svg)
for svg in "${files[@]}"; do
  svg="diagrams/$(basename "$svg")"
  w=$(sed -n 's/.*<svg[^>]* width="\([0-9]*\)".*/\1/p' "$svg" | head -1)
  h=$(sed -n 's/.*<svg[^>]* height="\([0-9]*\)".*/\1/p' "$svg" | head -1)
  out="png/$(basename "${svg%.svg}").png"
  "$CHROME" --headless=new --disable-gpu --hide-scrollbars --virtual-time-budget=1500 \
    --force-device-scale-factor=2 --window-size="$w,$h" \
    --default-background-color=00000000 \
    --screenshot="$PWD/$out" "file://$PWD/$svg" >/dev/null 2>&1
  echo "$out (${w}x${h} @2x)"
done
