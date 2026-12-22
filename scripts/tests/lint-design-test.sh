#!/usr/bin/env bash
# Seeds failing cases into a throwaway copy and checks lint-design.sh catches each.
set -euo pipefail
here="$(cd "$(dirname "$0")/../.." && pwd)"
: "${CLEAN_DEV_BUILDS:?}"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/lintdesign.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/scripts" "$tmp/Sources/TrackexUI/Views"
cp "$here/scripts/_common.sh" "$here/scripts/lint-design.sh" "$tmp/scripts/"
git -C "$tmp" init -q
run() { TRACKEX_ROOT="$tmp" bash "$tmp/scripts/lint-design.sh" >/dev/null 2>&1; }
rc() { run && echo 0 || echo $?; }
v="$tmp/Sources/TrackexUI/Views/V.swift"
printf 'import SwiftUI\nlet x = 1\n' > "$v"
run || { echo "FAIL: clean file rejected"; exit 1; }
for bad in 'let c = Circle().fill(.red)' 'let c = Circle().stroke(.blue)' 'let c = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)' \
           'let t = Text("a").font(.headline)' \
           'let t = Text("a").font(.caption2)'; do
  printf '%s\n' "$bad" > "$v"
  [ "$(rc)" = 1 ] || { echo "FAIL: not caught (exit 1 expected): $bad"; exit 1; }
done
printf 'let t = Text("a").font(Theme.body)\n' > "$v"
run || { echo "FAIL: design-system font rejected"; exit 1; }
mkdir -p "$tmp/App/iOS/Shell"
a="$tmp/App/iOS/Shell/Pairing.swift"
printf 'let t = Text("a").font(.headline)\n' > "$a"
[ "$(rc)" = 1 ] || { echo "FAIL: retired exception still permits bare font"; exit 1; }
printf 'let c = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)\n' > "$a"
[ "$(rc)" = 1 ] || { echo "FAIL: retired exception still permits CGColor"; exit 1; }
printf 'let c = UIColor(red: 1, green: 0, blue: 0, alpha: 1)\n' > "$a"
[ "$(rc)" = 1 ] || { echo "FAIL: shell file escaped the base pattern"; exit 1; }
# Outside a Git checkout, or with no Swift file, nothing was read, so the lint must fail rather than pass.
printf 'let x = 1\n' > "$a"
run || { echo "FAIL: clean tree rejected"; exit 1; }
rm -rf "$tmp/.git"
[ "$(rc)" = 1 ] || { echo "FAIL: passed outside a Git checkout"; exit 1; }
git -C "$tmp" init -q
rm "$a" "$v"
[ "$(rc)" = 1 ] || { echo "FAIL: passed with no Swift file"; exit 1; }
echo "ok"
