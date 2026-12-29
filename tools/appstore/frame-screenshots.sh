#!/usr/bin/env bash
# Frames the captured App Store screenshots (docs/appstore/screenshots.md).
#   tools/appstore/frame-screenshots.sh <output directory>
# Reads <out>/originals/iphone/appstore-*.png (from export-screenshots.sh) and the captions in
# tools/appstore/copy.json, and writes
#   <out>/framed/iphone-6.9/<scene>.png   1320x2868, asc-screens --kind iphone-latest, caption on top
#   <out>/framed/iphone-6.3/<scene>.png   1206x2622, the same picture scaled for the required medium size
#   <out>/framed/manifest.json            per picture: size, SHA-256, caption and the original's SHA-256
#   <out>/copy.json                       the captions used
# Only the seven store scenes are framed (STORE_SCENES in tools/appstore/stage_screenshots.py); appstore-review-*
# pictures are left alone. Every scene needs its original and caption. The new files replace the previous ones
# only when all of them are made and checked.
# asc-screens takes one caption per locale per run, so each scene runs on its own. The originals are never
# changed. Watch screenshots stay unframed: App Store Connect takes them only at the watch's own screen size.
# Needs asc-screens, ImageMagick (magick) and Apple Frames (frames doctor); one light process, no simulator.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
[ "$#" -eq 1 ] && [ -n "$1" ] || { echo "usage: tools/appstore/frame-screenshots.sh <output directory>" >&2; exit 2; }
OUT="$(cd -- "$1" && pwd)" || { echo "error: no such directory '$1'" >&2; exit 2; }
COPY="$ROOT/tools/appstore/copy.json"
# Night instrument: surfaceBase into surfaceControl into the amber accent (docs/design/DESIGN.md).
BACKGROUND="${TRACKEX_SHOTS_BACKGROUND:-#08090B,#1C1F23,#FFA845}"
ASC="${ASC_SCREENS_BIN:-asc-screens}"
fail() { echo "frame-screenshots: FAIL: $*" >&2; exit 1; }
command -v magick >/dev/null || fail "ImageMagick (magick) is not on PATH"
command -v "$ASC" >/dev/null || fail "asc-screens is not on PATH"
STAGE="$ROOT/tools/appstore/stage_screenshots.py"

[ -n "${CLEAN_DEV_BUILDS:-}" ] || { echo "error: CLEAN_DEV_BUILDS is not set" >&2; exit 2; }
mkdir -p "$CLEAN_DEV_BUILDS/trackex/e2e"
work="$(mktemp -d "$CLEAN_DEV_BUILDS/trackex/e2e/frame.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/framed/iphone-6.9" "$work/framed/iphone-6.3"
scenes="$(python3 -I -B "$STAGE" plan "$OUT" "$COPY" "$work/scenes")" || fail "the captions or originals are not complete"

for scene in $scenes; do
  run="$work/scenes/$scene"
  "$ASC" "$run/source" --kind iphone-latest --template title-top --copy-file "$run/copy.json" --locale en-GB \
    --background "$BACKGROUND" --output-root "$run/out" >"$run/asc.log" 2>&1 \
    || { tail -n 20 "$run/asc.log" >&2; fail "asc-screens on $scene"; }
  framed="$(find "$run/out" -path '*_framed*' -prune -o -name '*.png' -print | head -n 1)"
  [ -n "$framed" ] || { tail -n 20 "$run/asc.log" >&2; fail "asc-screens wrote no picture for $scene"; }
  cp "$framed" "$work/framed/iphone-6.9/$scene.png"
  # 1320x2868 and 1206x2622 differ in aspect by 0.07 %, below one pixel of distortion.
  magick "$framed" -resize '1206x2622!' -alpha off "PNG24:$work/framed/iphone-6.3/$scene.png"
  echo "frame-screenshots: $scene"
done

"$ASC" --check "$work/framed/iphone-6.9" || fail "asc-screens --check on framed/iphone-6.9"
python3 -I -B "$STAGE" frame "$work/framed" "$OUT" "$COPY"
