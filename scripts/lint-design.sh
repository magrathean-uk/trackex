#!/usr/bin/env bash
# Fails on a hard-coded colour or font outside Sources/TrackexUI/DesignSystem/.
set -euo pipefail
. "$(dirname "$0")/_common.sh"

pattern='Color\((red|white|hue|\.sRGB|\.displayP3|\.init)|Color\(\s*(red|white):|UIColor\(|NSColor\(|Color\(#colorLiteral|#colorLiteral|\.system\(size:|\.custom\(|Font\.system\(size|UIFont\(|NSFont\(|Color\.(red|green|blue|black|white|orange|yellow|pink|purple|gray|brown|cyan|mint|teal|indigo)\b|\.(foreground|background|tint|fill|stroke)Style\(\.(red|green|blue|black|white|orange|yellow|pink|purple|gray)\b|\.(foregroundColor|foregroundStyle|background|tint)\(\.(red|green|blue|black|white|orange|yellow|pink|purple|gray)\)'
newpattern='CGColor\(|\.font\(\.(largeTitle|title|title2|title3|headline|subheadline|body|callout|footnote|caption|caption2)\b'
# Temporary allowlist of existing offenders of newpattern only; every file is
# still checked against pattern. Owning tasks empty it (M08-T04, T12, T13, T14,
# T15; the pilot file has no owner yet) and it is removed when M08 is done.
# Entries are repository-relative paths.
allow=(
  Sources/TrackexUI/Map/Render/GlowRenderCore.swift # CGColor
  App/Watch/Pilot/PilotViews.swift # bare fonts
  App/Watch/UI/WatchStatusView.swift
  App/WatchWidget/TrackexWatchWidget.swift
  App/iOS/Import/ImportView.swift
  App/iOS/Shell/Onboarding.swift
  App/iOS/Shell/Pairing.swift
  App/iOS/Shell/SettingsScreen.swift
)
found=0
while IFS= read -r f; do
  case "$f" in Sources/TrackexUI/DesignSystem/*) continue ;; esac
  [ -f "$f" ] || continue
  skip=0
  for a in "${allow[@]}"; do [ "$f" = "$a" ] && skip=1; done
  if grep -HnE -- "$pattern" "$f"; then found=1; fi
  [ "$skip" -eq 0 ] || continue
  if grep -HnE -- "$newpattern" "$f"; then found=1; fi
done < <(git ls-files -co --exclude-standard -- 'Sources/*.swift' 'App/*.swift')
[ "$found" -eq 0 ] || fail "hard-coded colour or font outside Sources/TrackexUI/DesignSystem/"
