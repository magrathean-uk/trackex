#!/usr/bin/env bash
# Builds the hub's PyPI package: platform wheels carrying the trackex-hub binary, and the sdist.
#
#   hub/scripts/build-wheels.sh [--out <dir>] [--no-sdist] [macos] [linux-x86_64] [linux-aarch64]
#
# With no platform named, all three are built:
#   macos          one universal2 wheel (arm64 and x86_64), macOS 13 or newer
#   linux-x86_64   a static musl binary, tagged manylinux2014 and musllinux_1_1, so the one wheel
#   linux-aarch64  installs on any glibc or musl distribution (and WSL2)
# The Linux binaries are cross-compiled on the Mac with zig (maturin --zig), so no container or
# Linux host is needed. maturin (pinned) and its zig extra (fixed by a cut-off date) come from PyPI
# through uvx; the Rust version is the one in hub/rust-toolchain.toml and its targets come from
# rustup. The crate, hub/pyproject.toml, the PyPI readme and the licence files are staged into a
# build directory first, so nothing is written into the repository.
# Output: $CLEAN_DEV_BUILDS/trackex/hub-wheels/<version> unless --out is given (the old wheels of
# the platforms being built are removed first). Heavy: it compiles the hub for every platform.
# Nothing is uploaded: the publishing workflow uploads the artefacts it built (hub/README.md).
set -euo pipefail

say() { echo "build-wheels: $*"; }
die() { echo "build-wheels: $*" >&2; exit 1; }

maturin_spec="maturin[zig]==1.17.1"
# maturin names no exact zig, and zig links the Linux binaries. Nothing uploaded to PyPI after this moment is
# considered, so every build of a version gets the same zig. Move it on purpose, together with the maturin pin.
tools_before="2026-12-26T00:00:00Z"
out=""
sdist=1
platforms=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --out) [ "$#" -ge 2 ] && [ -n "$2" ] || die "--out needs a directory"; out="$2"; shift 2 ;;
    --no-sdist) sdist=0; shift ;;
    macos|linux-x86_64|linux-aarch64) platforms+=("$1"); shift ;;
    -h|--help) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[ "${#platforms[@]}" -gt 0 ] || platforms=(macos linux-x86_64 linux-aarch64)

[ "$(uname -s)" = Darwin ] || die "macOS is required (the universal2 wheel is linked here)"
: "${CLEAN_DEV_BUILDS:?CLEAN_DEV_BUILDS is not set}"
for tool in uvx rustup shasum unzip; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is required"
done
hub_dir="$(cd "$(dirname "$0")/.." && pwd)"
repo_dir="$(cd "$hub_dir/.." && pwd)"
version="$(sed -n 's/^version = "\([^"]*\)"$/\1/p' "$hub_dir/Cargo.toml" | head -n 1)"
case "$version" in
  [0-9]*.[0-9]*.[0-9]*) ;;
  *) die "cannot read the version from hub/Cargo.toml" ;;
esac
for f in LICENSE NOTICE docs/legal/hub-third-party-notices.md hub/packaging/pypi/README.md; do
  [ -s "$repo_dir/$f" ] || die "missing $f"
done

out="${out:-$CLEAN_DEV_BUILDS/trackex/hub-wheels/$version}"
case "$out" in /*) ;; *) out="$PWD/$out" ;; esac
mkdir -p "$out"
out="$(cd "$out" && pwd -P)"
case "$out/" in "$(cd "$repo_dir" && pwd -P)"/*) die "--out must be outside the repository" ;; esac

# Stage the package: the crate as build-linux.sh copies it, plus pyproject and the files it names.
stage="$CLEAN_DEV_BUILDS/trackex/hub-wheels/.stage"
rm -rf "$stage"
mkdir -p "$stage"
trap 'rm -rf "$stage"' EXIT
COPYFILE_DISABLE=1 tar --no-xattrs -C "$hub_dir" -cf - Cargo.toml Cargo.lock pyproject.toml src migrations examples \
  | tar -C "$stage" -xf -
cp "$repo_dir/LICENSE" "$repo_dir/NOTICE" "$stage/"
cp "$repo_dir/docs/legal/hub-third-party-notices.md" "$stage/THIRD-PARTY-NOTICES.md"
cp "$hub_dir/packaging/pypi/README.md" "$stage/PYPI-README.md"

export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$CLEAN_DEV_BUILDS/trackex/cargo}"
export MACOSX_DEPLOYMENT_TARGET=13.0

# No build-machine path in the binaries: panic locations and C __FILE__ strings of the crate, the
# Cargo registry and the toolchain are remapped to neutral prefixes (the home directory last, as
# a catch-all), and the release profile strips symbols. wheels.sh fails a wheel that still
# carries a home-directory path. RUSTFLAGS is space-separated, so the paths must have no spaces.
cargo_home="${CARGO_HOME:-$HOME/.cargo}"
rustup_home="${RUSTUP_HOME:-$HOME/.rustup}"
remaps=("$HOME=~" "$cargo_home=/cargo" "$rustup_home=/rustup" "$CARGO_TARGET_DIR=/target" "$stage=/build/trackex-hub")
rustflags="${RUSTFLAGS:-}"
cflags="${CFLAGS:-}"
for remap in "${remaps[@]}"; do
  case "$remap" in *[[:space:]]*) die "cannot remap a path with spaces: ${remap%=*}" ;; esac
  rustflags="${rustflags:+$rustflags }--remap-path-prefix=$remap"
  cflags="${cflags:+$cflags }-ffile-prefix-map=$remap"
done
export RUSTFLAGS="$rustflags" CFLAGS="$cflags"
grep -qx 'strip = "symbols"' "$stage/Cargo.toml" || die "the release profile does not strip symbols"
# The release toolchain, whatever the machine's default is.
toolchain="$(sed -n 's/^channel = "\([0-9.]*\)"$/\1/p' "$hub_dir/rust-toolchain.toml")"
[ -n "$toolchain" ] || die "cannot read the version from hub/rust-toolchain.toml"
export RUSTUP_TOOLCHAIN="$toolchain"
jobs="${TRACKEX_CARGO_JOBS:-3}"
# A build leaves one file per platform. Two wheels for one platform (tagged for different macOS
# versions, say) are refused, because nothing here can tell which of them is meant.
only_file() { # <what> <file...>: the files a glob matched, or the glob itself when none did
  local what="$1"
  shift
  [ -e "$1" ] || die "no $what in $out"
  [ "$#" -eq 1 ] || die "$# files match $what in $out, expected one: ${*##*/}"
  [ -f "$1" ] && [ -s "$1" ] || die "$1 is empty or not a file"
}
maturin() { (cd "$stage" && uvx --exclude-newer "$tools_before" --from "$maturin_spec" maturin "$@"); }

for platform in "${platforms[@]}"; do
  case "$platform" in
    macos)
      targets=(aarch64-apple-darwin x86_64-apple-darwin)
      args=(--target universal2-apple-darwin)
      pattern="trackex_hub-$version-py3-none-macosx_*universal2*.whl"
      ;;
    linux-x86_64|linux-aarch64)
      arch="${platform#linux-}"
      targets=("$arch-unknown-linux-musl")
      args=(--zig --target "$arch-unknown-linux-musl" --compatibility manylinux2014 musllinux_1_1)
      pattern="trackex_hub-$version-py3-none-*manylinux*_$arch*.whl"
      ;;
  esac
  rustup target add "${targets[@]}" >/dev/null 2>&1 || die "rustup cannot add ${targets[*]} to Rust $toolchain (is it installed? rustup toolchain install $toolchain)"
  # shellcheck disable=SC2086 # the pattern is a glob on purpose
  rm -f "$out"/$pattern
  say "$platform"
  maturin build --release --locked -j "$jobs" --out "$out" "${args[@]}" || die "maturin build failed for $platform"
  # shellcheck disable=SC2086
  set -- "$out"/$pattern
  only_file "$pattern" "$@"
  listing="$(unzip -l "$1")"
  grep -q "trackex_hub-$version.data/scripts/trackex-hub$" <<<"$listing" || die "$1 does not carry the binary"
done

if [ "$sdist" -eq 1 ]; then
  rm -f "$out/trackex_hub-$version.tar.gz"
  say "sdist"
  maturin sdist --out "$out" || die "maturin sdist failed"
  only_file "trackex_hub-$version.tar.gz" "$out/trackex_hub-$version.tar.gz"
fi

say "wheels in $out"
(cd "$out" && shasum -a 256 trackex_hub-"$version"*)
