#!/usr/bin/env bash
# Fails on a hard-coded colour or font outside Sources/TrackexUI/DesignSystem/.
set -euo pipefail
. "$(dirname "$0")/_common.sh"

pattern='Color\((red|white|hue|\.sRGB|\.displayP3|\.init)|Color\(\s*(red|white):|UIColor\(|NSColor\(|Color\(#colorLiteral|#colorLiteral|\.system\(size:|\.custom\(|Font\.system\(size|UIFont\(|NSFont\(|Color\.(red|green|blue|black|white|orange|yellow|pink|purple|gray|brown|cyan|mint|teal|indigo)\b|\.(foreground|background|tint|fill|stroke)Style\(\.(red|green|blue|black|white|orange|yellow|pink|purple|gray)\b|\.(foregroundColor|foregroundStyle|background|tint|fill|stroke)\(\.(red|green|blue|black|white|orange|yellow|pink|purple|gray)\)'
newpattern='CGColor\(|\.font\(\.(largeTitle|title|title2|title3|headline|subheadline|body|callout|footnote|caption|caption2)\b'
# Read the list first: a failing git inside a process substitution would pass as "no files, no findings".
files="$(git ls-files -co --exclude-standard -- 'Sources/*.swift' 'App/*.swift' 'magra/app/MagraUI/*.swift')" \
  || fail "git cannot list the Swift files (is $ROOT a Git checkout?)"
[ -n "$files" ] || fail "no Swift file found to check"
found=0
while IFS= read -r f; do
  case "$f" in Sources/TrackexUI/DesignSystem/*|magra/app/MagraUI/*) continue ;; esac
  [ -f "$f" ] || continue
  if grep -HnE -- "$pattern" "$f"; then found=1; fi
  if grep -HnE -- "$newpattern" "$f"; then found=1; fi
done <<<"$files"
[ "$found" -eq 0 ] || fail "hard-coded colour or font outside Sources/TrackexUI/DesignSystem/"
