#!/usr/bin/env bash
# Tests the hub's PyPI package (hub/pyproject.toml, hub/scripts/build-wheels.sh).
#
# Usage: wheels.sh                static: scripts parse and pass shellcheck, the package metadata
#                                 (name, version from Cargo, licence, binary bindings, pins), the
#                                 release step, the guides, and build-wheels.sh against a stub
#                                 maturin (no build, fast)
#        wheels.sh <wheel dir>    also checks every built trackex_hub wheel in <wheel dir> (default
#                                 output of build-wheels.sh: $CLEAN_DEV_BUILDS/trackex/hub-wheels/
#                                 <version>): its binary, architecture, metadata and licence files;
#                                 then installs each wheel this computer can run into a fresh pipx
#                                 home and runs `trackex-hub --version` and `--help` from it.
# pipx is the one on PATH, else pipx from PyPI through uvx. Nothing is uploaded or installed
# outside a temporary directory. Runs on macOS and on Linux (WSL2 included).
set -euo pipefail

hub_dir="$(cd "$(dirname "$0")/../.." && pwd)"
repo_dir="$(cd "$hub_dir/.." && pwd)"
bad=0
fail() { echo "not ok - $*" >&2; bad=1; }
pass() { echo "ok - $*"; }
tmp="$(mktemp -d "${TMPDIR:-/tmp}/trackex-wheels-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
version="$(sed -n 's/^version = "\([^"]*\)"$/\1/p' "$hub_dir/Cargo.toml" | head -n 1)"
pipx_spec="pipx==1.19.1"
# shellcheck source=hub/scripts/tests/platforms.sh
. "$hub_dir/scripts/tests/platforms.sh"

# 1. Scripts parse and pass shellcheck.
for f in "$hub_dir/scripts/build-wheels.sh" "$hub_dir/scripts/tests/platforms.sh" "$0"; do
  bash -n "$f" || fail "bash -n $f"
  [ -x "$f" ] || fail "$f is not executable"
  if command -v shellcheck >/dev/null; then shellcheck -x -P "$repo_dir" "$f" || fail "shellcheck $f"; fi
done
pass "scripts parse"
"$hub_dir/scripts/tests/platforms.sh" || fail "platform selectors"

# 2. Package metadata: name, the version taken from Cargo, licence, binary bindings, pinned
# maturin (the same pin in the build backend and the build script).
py="$hub_dir/pyproject.toml"
grep -qx 'name = "trackex-hub"' "$py" || fail "pyproject name is not trackex-hub"
grep -qx 'dynamic = \["version"\]' "$py" || fail "pyproject does not take the version from Cargo"
! grep -q '^version' "$py" || fail "pyproject repeats a version"
grep -qx 'license = "AGPL-3.0-only"' "$py" || fail "pyproject licence is not AGPL-3.0-only"
grep -qx 'license-files = \["LICENSE", "NOTICE", "THIRD-PARTY-NOTICES.md"\]' "$py" || fail "pyproject licence files"
grep -qx 'bindings = "bin"' "$py" || fail "pyproject does not use bin bindings"
grep -qx 'readme = "PYPI-README.md"' "$py" || fail "pyproject readme"
pin="$(sed -n 's/^requires = \["maturin==\([0-9.]*\)"\]$/\1/p' "$py")"
[ -n "$pin" ] || fail "maturin is not pinned exactly in pyproject"
grep -q "maturin_spec=\"maturin\[zig\]==$pin\"" "$hub_dir/scripts/build-wheels.sh" || fail "build-wheels.sh pins another maturin than pyproject ($pin)"
# The zig that links the Linux wheels is fixed by a cut-off date, and the Rust version by the toolchain file.
grep -qE '^tools_before="[0-9]{4}-[0-9]{2}-[0-9]{2}T00:00:00Z"$' "$hub_dir/scripts/build-wheels.sh" || fail "build-wheels.sh sets no cut-off date for zig"
# shellcheck disable=SC2016 # the literal text of the script
grep -qF 'uvx --exclude-newer "$tools_before" --from "$maturin_spec"' "$hub_dir/scripts/build-wheels.sh" || fail "build-wheels.sh does not apply the cut-off date"
grep -qE '^channel = "[0-9]+\.[0-9]+\.[0-9]+"$' "$hub_dir/rust-toolchain.toml" || fail "rust-toolchain.toml names no exact version"
for script in build-wheels build-macos build-linux; do
  grep -q '^toolchain=.*/rust-toolchain\.toml")"$' "$hub_dir/scripts/$script.sh" || fail "$script.sh does not use the version in rust-toolchain.toml"
done
grep -qx 'license = "AGPL-3.0-only"' "$hub_dir/Cargo.toml" || fail "Cargo licence differs"
grep -qx 'strip = "symbols"' "$hub_dir/Cargo.toml" || fail "the release profile does not strip symbols"
grep -q -- '--remap-path-prefix=' "$hub_dir/scripts/build-wheels.sh" || fail "build-wheels.sh does not remap build paths"
grep -qx 'rust = false' "$py" || fail "pyproject does not turn the wheel SBOM off"
[ -s "$hub_dir/packaging/pypi/README.md" ] || fail "PyPI readme missing"
grep -q 'pipx install trackex-hub' "$hub_dir/packaging/pypi/README.md" || fail "PyPI readme does not show the install"
pass "pyproject: trackex-hub, version from Cargo ($version), AGPL-3.0-only, bin bindings, maturin $pin"

# 3. The release builds the wheels and never uploads them; the guides lead with pipx.
# shellcheck disable=SC2016 # the literal text of the script
grep -q '"$scripts/build-wheels.sh" --out' "$hub_dir/scripts/release-hub.sh" || fail "release-hub.sh does not build the wheels"
if grep -nE '(twine|maturin) (upload|publish)|^[^#]*[^"]uv publish' "$hub_dir/scripts/release-hub.sh" "$hub_dir/scripts/build-wheels.sh" \
  | grep -vE ':[[:space:]]*say "PyPI[ ,:]'; then
  fail "a release script uploads"
fi
[ -s "$repo_dir/docs/hub/install-pipx.md" ] || fail "docs/hub/install-pipx.md missing"
grep -q 'pipx install trackex-hub' "$repo_dir/docs/hub/install-pipx.md" || fail "install-pipx.md lacks the install command"
grep -q 'trackex-hub setup' "$repo_dir/docs/hub/install-pipx.md" || fail "install-pipx.md lacks setup"
# shellcheck disable=SC2016 # backticks are Markdown here
for order in 'App first, then `setup`' '`setup` first, then the app'; do
  grep -qF -- "- **$order**" "$repo_dir/docs/hub/install-pipx.md" || fail "install-pipx.md lacks the order \"$order\" with the Mac app"
done
grep -qF 'In the Mac app choose **Stop Hub**.' "$repo_dir/docs/hub/maintenance.md" || fail "maintenance.md Restore lacks the Mac app's Stop Hub step"
grep -q 'uv publish' "$hub_dir/README.md" || fail "hub/README.md does not document the upload"
first="$(grep -oE 'install-(pipx|mac|debian|docker)\.md' "$repo_dir/docs/hub/README.md" | head -n 1)"
[ "$first" = install-pipx.md ] || fail "docs/hub/README.md does not lead with pipx (first: $first)"
pass "release builds the wheels without uploading; guides lead with pipx"

# 4. build-wheels.sh against a stub maturin: one non-empty file per platform, or it fails.
stubs="$tmp/stubs"
mkdir -p "$stubs"
printf '#!/bin/sh\necho Darwin\n' > "$stubs/uname"
printf '#!/bin/sh\nexit 0\n' > "$stubs/rustup"
# The listing of a wheel that carries the binary.
cat > "$stubs/unzip" <<'EOF'
#!/bin/sh
echo "  1  2026-01-01 00:00   trackex_hub-$STUB_VERSION.data/scripts/trackex-hub"
EOF
# maturin: writes the files of one target, or the sdist, as STUB_BUILD asks.
cat > "$stubs/uvx" <<'EOF'
#!/bin/sh
out="" target="" kind=wheel
while [ $# -gt 0 ]; do
  case "$1" in
    --out) out="$2"; shift ;;
    --target) target="$2"; shift ;;
    sdist) kind=sdist ;;
  esac
  shift
done
wheel="$out/trackex_hub-$STUB_VERSION-py3-none"
case "$kind $target" in
  "sdist "*) set -- "$out/trackex_hub-$STUB_VERSION.tar.gz" ;;
  *universal2*) set -- "$wheel-macosx_13_0_arm64.macosx_13_0_universal2.macosx_13_0_x86_64.whl" ;;
  *x86_64*) set -- "$wheel-manylinux_2_17_x86_64.manylinux2014_x86_64.musllinux_1_1_x86_64.whl" ;;
  *) set -- "$wheel-manylinux_2_17_aarch64.manylinux2014_aarch64.musllinux_1_1_aarch64.whl" ;;
esac
case "${STUB_BUILD:-}" in
  "missing $kind") exit 0 ;;
  "empty $kind") : > "$1"; exit 0 ;;
  "double $kind") echo second > "$wheel-macosx_14_0_arm64.macosx_14_0_universal2.macosx_14_0_x86_64.whl" ;;
esac
echo built > "$1"
EOF
chmod +x "$stubs"/*
built="$tmp/built"
build() { # <STUB_BUILD> [args...]: runs build-wheels.sh with the stubs; output in $tmp/build.log
  local how="$1"; shift
  set +e
  env -u CARGO_TARGET_DIR PATH="$stubs:$PATH" CLEAN_DEV_BUILDS="$tmp/builds" STUB_VERSION="$version" STUB_BUILD="$how" \
    "$hub_dir/scripts/build-wheels.sh" --out "$built" "$@" > "$tmp/build.log" 2>&1
  code=$?
  set -e
}
expect_build() { # <want exit> <want text> <STUB_BUILD> [args...]
  local want="$1" text="$2"; shift 2
  build "$@"
  if [ "$code" != "$want" ] || ! grep -qF -- "$text" "$tmp/build.log"; then
    fail "build-wheels.sh ($*): exit $code (want $want, \"$text\"): $(cat "$tmp/build.log")"
  fi
}
count() { find "$built" -type f | wc -l | tr -d ' '; }
expect_build 0 "wheels in " ""
[ "$(count)" = 4 ] || fail "build-wheels.sh: $(count) files for three platforms and the sdist, not 4"
# A wheel an earlier build left for the platform goes first, so it does not count as a second one.
echo old > "$built/trackex_hub-$version-py3-none-macosx_12_0_universal2.whl"
expect_build 0 "wheels in " "" --no-sdist macos
[ "$(count)" = 4 ] || fail "build-wheels.sh macos: the old wheel is still there"
rm -r "$built"
expect_build 0 "wheels in " "" --no-sdist linux-x86_64
[ "$(count)" = 1 ] || fail "build-wheels.sh --no-sdist linux-x86_64: $(count) files, not 1"
for platform in macos linux-x86_64 linux-aarch64; do
  expect_build 1 "no trackex_hub-$version-py3-none-" "missing wheel" "$platform"
  expect_build 1 "is empty" "empty wheel" "$platform"
done
expect_build 1 "2 files match trackex_hub-$version-py3-none-macosx_*universal2*.whl" "double wheel" macos
rm -r "$built"
expect_build 1 "no trackex_hub-$version.tar.gz" "missing sdist" macos
expect_build 1 "trackex_hub-$version.tar.gz is empty" "empty sdist" macos
expect_build 0 "wheels in " "missing sdist" --no-sdist macos
pass "build-wheels.sh takes one non-empty file per platform and refuses a missing, empty or second one"

[ "$bad" -eq 0 ] || exit 1
[ "$#" -gt 0 ] || exit 0

# ---- built wheels -------------------------------------------------------------------------------
dir="$1"
[ -d "$dir" ] || { echo "not ok - no directory $dir" >&2; exit 1; }
wheels=()
while IFS= read -r w; do wheels+=("$w"); done < <(find "$dir" -maxdepth 1 -name "trackex_hub-$version-*.whl" | LC_ALL=C sort)
[ "${#wheels[@]}" -gt 0 ] || { echo "not ok - no trackex_hub $version wheels in $dir" >&2; exit 1; }
if command -v pipx >/dev/null; then pipx_cmd=(pipx); else pipx_cmd=(uvx --from "$pipx_spec" pipx); fi
case "$(uname -s)-$(uname -m)" in
  Darwin-*) runs_here=macos ;;
  Linux-x86_64) runs_here=linux-x86_64 ;;
  Linux-aarch64|Linux-arm64) runs_here=linux-aarch64 ;;
  *) runs_here=none ;;
esac
ran=0
for wheel in "${wheels[@]}"; do
  name="$(basename "$wheel")"
  x="$tmp/x-$name"
  mkdir -p "$x"
  python3 -I -m zipfile -e "$wheel" "$x" || { fail "$name is not a zip"; continue; }
  bin="$x/trackex_hub-$version.data/scripts/trackex-hub"
  info="$x/trackex_hub-$version.dist-info"
  [ -s "$bin" ] || fail "$name: no trackex-hub binary"
  for f in LICENSE NOTICE THIRD-PARTY-NOTICES.md; do
    [ -s "$info/licenses/$f" ] || fail "$name: no licenses/$f"
  done
  meta="$info/METADATA"
  if ! grep -qx 'Name: trackex-hub' "$meta" || ! grep -qx "Version: $version" "$meta" \
    || ! grep -qx 'License-Expression: AGPL-3.0-only' "$meta"; then
    fail "$name: METADATA name, version or licence"
  fi
  grep -q 'pipx install trackex-hub' "$meta" || fail "$name: METADATA lacks the readme"
  [ -z "$(find "$x" -name '*.py' -o -name '*.so' -o -name '*.sqlite' -o -name 'config.toml' -o -name 'sboms')" ] || fail "$name: carries more than the binary"
  # No build-machine path: a home directory (macOS /Users/, Linux /home/) in the binary or any
  # other file of the wheel names the person who built it.
  leaks="$(LC_ALL=C grep -a -o -h -E '/(Users|home)/[[:alnum:]._-]+' -r "$x" | sort -u | head -n 5 || true)"
  [ -z "$leaks" ] || fail "$name: carries build paths: $(tr '\n' ' ' <<<"$leaks")"
  kind="$(file -b "$bin")"
  case "$(wheel_platform "$name")" in
    macos) want='Mach-O universal binary with 2 architectures' ;;
    linux-x86_64) want='ELF 64-bit LSB*x86-64*static' ;;
    linux-aarch64) want='ELF 64-bit LSB*ARM aarch64*static' ;;
    *) want='unknown platform' ;;
  esac
  # shellcheck disable=SC2053 # $want is a pattern on purpose
  [[ "$kind" == $want* ]] || fail "$name: binary is $kind (want $want)"
  case "$name" in
    *manylinux*) [[ "$name" == *musllinux_1_1* ]] || fail "$name: not also tagged musllinux" ;;
  esac
  pass "$name: binary ($kind), metadata and licence files"

  wheel_runs_on "$runs_here" "$name" || continue
  home="$tmp/pipx-$ran"
  mkdir -p "$home/bin" "$home/man"
  if ! PIPX_HOME="$home" PIPX_BIN_DIR="$home/bin" PIPX_MAN_DIR="$home/man" \
      "${pipx_cmd[@]}" install "$wheel" > "$tmp/pipx.log" 2>&1; then
    fail "$name: pipx install failed: $(cat "$tmp/pipx.log")"
    continue
  fi
  got="$("$home/bin/trackex-hub" --version 2>&1)" || true
  [ "$got" = "trackex-hub $version" ] || fail "$name: trackex-hub --version printed '$got'"
  grep -q 'setup --uninstall' < <("$home/bin/trackex-hub" --help) || fail "$name: --help lacks setup"
  PIPX_HOME="$home" PIPX_BIN_DIR="$home/bin" PIPX_MAN_DIR="$home/man" \
    "${pipx_cmd[@]}" uninstall trackex-hub >/dev/null 2>&1 || fail "$name: pipx uninstall failed"
  [ ! -e "$home/bin/trackex-hub" ] || fail "$name: pipx uninstall left the command"
  pass "$name: pipx install into a fresh home, trackex-hub --version = $got, uninstall"
  ran=$((ran + 1))
done
[ "$ran" -gt 0 ] || fail "no wheel in $dir runs on $(uname -s) $(uname -m)"
[ "$bad" -eq 0 ]
