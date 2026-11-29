#!/usr/bin/env bash
# Frames the captured App Store screenshots (docs/appstore/screenshots.md).
#   tools/appstore/frame-screenshots.sh <output directory>
# Reads <out>/originals/iphone/appstore-*.png (from export-screenshots.sh) and the captions in
# tools/appstore/copy.json, and writes
#   <out>/framed/iphone-6.9/<scene>.png   1320x2868, asc-screens --kind iphone-latest, caption on top
#   <out>/framed/iphone-6.3/<scene>.png   1206x2622, the same picture scaled for the required medium size
#   <out>/framed/manifest.json            per picture: size, SHA-256, caption and the original's SHA-256
#   <out>/copy.json                       the captions used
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
compgen -G "$OUT/originals/iphone/appstore-*.png" >/dev/null || fail "no originals in $OUT/originals/iphone"

[ -n "${CLEAN_DEV_BUILDS:-}" ] || { echo "error: CLEAN_DEV_BUILDS is not set" >&2; exit 2; }
mkdir -p "$CLEAN_DEV_BUILDS/trackex/e2e"
work="$(mktemp -d "$CLEAN_DEV_BUILDS/trackex/e2e/frame.XXXXXX")"
trap 'rm -rf "$work"' EXIT
rm -rf "$OUT/framed/iphone-6.9" "$OUT/framed/iphone-6.3" "$OUT/framed/manifest.json"
mkdir -p "$OUT/framed/iphone-6.9" "$OUT/framed/iphone-6.3"
cp "$COPY" "$OUT/copy.json"

for src in "$OUT"/originals/iphone/appstore-*.png; do
  scene="$(basename "$src" .png)"
  run="$work/$scene"
  mkdir -p "$run/source/iphone"
  cp "$src" "$run/source/iphone/$scene.png"
  python3 -I - "$COPY" "$scene" "$run/copy.json" <<'PY' || fail "no en-GB caption for $scene in tools/appstore/copy.json"
import json, sys
scenes = json.load(open(sys.argv[1]))["scenes"]
caption = scenes[sys.argv[2]]["en-GB"]
json.dump({"en-GB": caption}, open(sys.argv[3], "w"))
PY
  "$ASC" "$run/source" --kind iphone-latest --template title-top --copy-file "$run/copy.json" --locale en-GB \
    --background "$BACKGROUND" --output-root "$run/out" >"$run/asc.log" 2>&1 \
    || { tail -n 20 "$run/asc.log" >&2; fail "asc-screens on $scene"; }
  framed="$(find "$run/out" -path '*_framed*' -prune -o -name '*.png' -print | head -n 1)"
  [ -n "$framed" ] || { tail -n 20 "$run/asc.log" >&2; fail "asc-screens wrote no picture for $scene"; }
  cp "$framed" "$OUT/framed/iphone-6.9/$scene.png"
  # 1320x2868 and 1206x2622 differ in aspect by 0.07 %, below one pixel of distortion.
  magick "$framed" -resize '1206x2622!' -alpha off "PNG24:$OUT/framed/iphone-6.3/$scene.png"
  echo "frame-screenshots: $scene"
done

"$ASC" --check "$OUT/framed/iphone-6.9" || fail "asc-screens --check on framed/iphone-6.9"
python3 -I - "$OUT" "$COPY" <<'PY'
import hashlib, json, os, struct, sys
out, copy = sys.argv[1], json.load(open(sys.argv[2]))["scenes"]
def size(path):
    with open(path, "rb") as f:
        head = f.read(26)
    return struct.unpack(">II", head[16:24]), head[25]
def sha(path):
    return hashlib.sha256(open(path, "rb").read()).hexdigest()
wanted = {"iphone-6.9": (1320, 2868), "iphone-6.3": (1206, 2622)}
entries, bad = [], []
for folder, dims in wanted.items():
    for name in sorted(os.listdir(os.path.join(out, "framed", folder))):
        path = os.path.join(out, "framed", folder, name)
        (w, h), colour_type = size(path)
        scene = os.path.splitext(name)[0]
        original = os.path.join(out, "originals", "iphone", name)
        if (w, h) != dims or colour_type in (4, 6):
            bad.append(f"{folder}/{name}: {w}x{h}, PNG colour type {colour_type}")
        entries.append({"file": path, "set": folder, "scene": scene, "width": w, "height": h,
                        "sha256": sha(path), "caption": copy[scene]["en-GB"],
                        "original": original, "original_sha256": sha(original)})
if bad:
    sys.exit("frame-screenshots: wrong size or alpha: " + "; ".join(bad))
json.dump({"format": 1, "screenshots": entries}, open(os.path.join(out, "framed", "manifest.json"), "w"), indent=2)
print(f"frame-screenshots: {len(entries)} framed pictures checked; manifest at {out}/framed/manifest.json")
PY
