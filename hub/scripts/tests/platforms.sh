#!/usr/bin/env bash
# Which hub wheel belongs to which platform, matched on operating system and architecture.
# Sourced by wheels.sh. Run by itself, it feeds synthetic names to every selector (fast, no build).

# wheel_runs_on <macos|linux-x86_64|linux-aarch64> <wheel file name>
wheel_runs_on() {
  case "$1" in
    macos) [[ "$2" == *-py3-none-macosx_*universal2*.whl ]] ;;
    linux-x86_64) [[ "$2" == *-py3-none-*manylinux*_x86_64*.whl ]] ;;
    linux-aarch64) [[ "$2" == *-py3-none-*manylinux*_aarch64*.whl ]] ;;
    *) return 1 ;;
  esac
}

# wheel_platform <wheel file name>: the one platform it is for, or "unknown".
wheel_platform() {
  local platform
  for platform in macos linux-x86_64 linux-aarch64; do
    if wheel_runs_on "$platform" "$1"; then echo "$platform"; return; fi
  done
  echo unknown
}

[ "${BASH_SOURCE[0]}" = "$0" ] || return 0
set -euo pipefail

prefix=trackex_hub-0.0.0-py3-none
names=(
  "$prefix-macosx_13_0_arm64.macosx_13_0_universal2.macosx_13_0_x86_64.whl"
  "$prefix-manylinux_2_17_x86_64.manylinux2014_x86_64.musllinux_1_1_x86_64.whl"
  "$prefix-manylinux_2_17_aarch64.manylinux2014_aarch64.musllinux_1_1_aarch64.whl"
)
platforms=(macos linux-x86_64 linux-aarch64)
bad=0
for i in 0 1 2; do
  matched=()
  for name in "${names[@]}"; do
    if wheel_runs_on "${platforms[$i]}" "$name"; then matched+=("$name"); fi
  done
  if [ "${#matched[@]}" != 1 ] || [ "${matched[0]}" != "${names[$i]}" ]; then
    echo "not ok - the ${platforms[$i]} selector takes: ${matched[*]:-nothing}" >&2
    bad=1
  fi
  [ "$(wheel_platform "${names[$i]}")" = "${platforms[$i]}" ] \
    || { echo "not ok - ${names[$i]} is taken for $(wheel_platform "${names[$i]}")" >&2; bad=1; }
done
[ "$bad" -eq 0 ] || exit 1
echo "ok - each platform selector takes only its own wheel"
