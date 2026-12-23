#!/usr/bin/env bash
# Builds a static Linux (musl) trackex-hub in a container on the Mac and prints its SHA-256.
#
# Usage: build-linux.sh [amd64|arm64]   (Debian architecture names; default amd64)
#
# Output: $CLEAN_DEV_BUILDS/trackex/hub-linux/<arch>/trackex-hub (nothing else is written on the
# host). The source is streamed into the container with tar, so no host directory is mounted. The
# cargo registry and target directory live only in the container, which is removed with its
# anonymous volumes on exit, so no build output persists outside $CLEAN_DEV_BUILDS/trackex.
# The images are rust-musl-cross cross compilers pinned by digest; each runs natively on an arm64
# or an amd64 docker host. The image's rustup installs the Rust version in hub/rust-toolchain.toml.
# Needs a running docker daemon (colima). Override the image with TRACKEX_LINUX_IMAGE.
set -euo pipefail

arch="${1:-amd64}"
case "$arch" in
  amd64)
    target=x86_64-unknown-linux-musl
    default_image="ghcr.io/rust-cross/rust-musl-cross:x86_64-musl@sha256:3f1010eb48311dfde5d51f011163451940af34bd317355c4a8652ce6b4b61051"
    file_arch="x86-64"
    ;;
  arm64)
    target=aarch64-unknown-linux-musl
    default_image="ghcr.io/rust-cross/rust-musl-cross:aarch64-musl@sha256:02e790506c5f15a533bc05b3af8719b16a8a2314480f6f0fdc0166432035d9b4"
    file_arch="ARM aarch64"
    ;;
  *)
    echo "build-linux: unknown architecture '$arch' (use amd64 or arm64)" >&2
    exit 2
    ;;
esac

: "${CLEAN_DEV_BUILDS:?CLEAN_DEV_BUILDS is not set}"
hub_dir="$(cd "$(dirname "$0")/.." && pwd)"
out_dir="$CLEAN_DEV_BUILDS/trackex/hub-linux/$arch"
image="${TRACKEX_LINUX_IMAGE:-$default_image}"
# The release toolchain, whatever the machine's default is.
toolchain="$(sed -n 's/^channel = "\([0-9.]*\)"$/\1/p' "$hub_dir/rust-toolchain.toml")"
[ -n "$toolchain" ] || { echo "build-linux: cannot read the version from hub/rust-toolchain.toml" >&2; exit 1; }

docker info >/dev/null 2>&1 || { echo "build-linux: docker is not running (start colima)" >&2; exit 1; }
mkdir -p "$out_dir"

name="trackex-hub-linux-$arch-$$"
staged="$out_dir/trackex-hub.new"
cleanup() { rm -f "$staged"; docker rm -f -v "$name" >/dev/null 2>&1 || true; }
trap cleanup EXIT

# Copy the crate (sources, manifest, lock file, migrations and the declared example, which cargo
# needs to load the manifest) into the container and build it there.
COPYFILE_DISABLE=1 tar --no-xattrs -C "$hub_dir" -cf - Cargo.toml Cargo.lock src migrations examples \
  | docker run -i --name "$name" \
      -e CARGO_TARGET_DIR=/target -e RUSTUP_TOOLCHAIN="$toolchain" \
      "$image" \
      sh -euc "mkdir -p /src && tar -C /src -xf - && cd /src \
        && rustup toolchain install $toolchain --profile minimal --target $target --no-self-update \
        && cargo build --locked --release -j 3 --target $target --bin trackex-hub \
        && cp /target/$target/release/trackex-hub /trackex-hub"

# The new binary is checked where it lands, and only a binary that passes replaces the published one: a wrong
# architecture or a dynamic build leaves the earlier output as it was.
bin="$out_dir/trackex-hub"
docker cp "$name:/trackex-hub" "$staged"

kind="$(file -b "$staged")"
case "$kind" in
  *"$file_arch"*) ;;
  *) echo "build-linux: not a $arch binary: $kind" >&2; exit 1 ;;
esac
case "$kind" in
  *"statically linked"*|*"static-pie linked"*) ;;
  *) echo "build-linux: not statically linked: $kind" >&2; exit 1 ;;
esac
mv -f "$staged" "$bin"

echo "build-linux: $bin"
echo "build-linux: $kind"
shasum -a 256 "$bin"
