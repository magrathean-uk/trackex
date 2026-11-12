#!/usr/bin/env bash
# Builds a static x86_64 Linux (musl) trackex-hub in a container on the Mac and prints its SHA-256.
#
# Output: $CLEAN_DEV_BUILDS/trackex/hub-linux/trackex-hub (nothing else is written on the host).
# The source is streamed into the container with tar, so no host directory is mounted. The cargo
# registry and target directory live only in the container, which is removed with its anonymous
# volumes on exit, so no build output persists outside $CLEAN_DEV_BUILDS/trackex.
# The image is pinned by digest. Needs a running docker daemon (colima). Override the image with
# TRACKEX_LINUX_IMAGE.
set -euo pipefail

: "${CLEAN_DEV_BUILDS:?CLEAN_DEV_BUILDS is not set}"
hub_dir="$(cd "$(dirname "$0")/.." && pwd)"
out_dir="$CLEAN_DEV_BUILDS/trackex/hub-linux"
image="${TRACKEX_LINUX_IMAGE:-ghcr.io/rust-cross/rust-musl-cross:x86_64-musl@sha256:3f1010eb48311dfde5d51f011163451940af34bd317355c4a8652ce6b4b61051}"
target=x86_64-unknown-linux-musl

docker info >/dev/null 2>&1 || { echo "build-linux: docker is not running (start colima)" >&2; exit 1; }
mkdir -p "$out_dir"

name="trackex-hub-linux-$$"
cleanup() { docker rm -f -v "$name" >/dev/null 2>&1 || true; }
trap cleanup EXIT

# Copy the crate (sources, manifest, lock file, migrations) into the container and build it there.
tar -C "$hub_dir" -cf - Cargo.toml Cargo.lock src migrations \
  | docker run -i --name "$name" \
      -e CARGO_TARGET_DIR=/target \
      "$image" \
      sh -euc "mkdir -p /src && tar -C /src -xf - && cd /src \
        && cargo build --locked --release --target $target --bin trackex-hub \
        && cp /target/$target/release/trackex-hub /trackex-hub"

docker cp "$name:/trackex-hub" "$out_dir/trackex-hub.new"
mv -f "$out_dir/trackex-hub.new" "$out_dir/trackex-hub"
bin="$out_dir/trackex-hub"

kind="$(file -b "$bin")"
case "$kind" in
  *x86-64*) ;;
  *) echo "build-linux: not an x86_64 binary: $kind" >&2; exit 1 ;;
esac
case "$kind" in
  *"statically linked"*|*"static-pie linked"*) ;;
  *) echo "build-linux: not statically linked: $kind" >&2; exit 1 ;;
esac

echo "build-linux: $bin"
echo "build-linux: $kind"
shasum -a 256 "$bin"
