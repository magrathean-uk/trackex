#!/usr/bin/env bash
# Builds the trackex-hub Debian package for one architecture and prints its SHA-256.
#
# Usage: build-deb.sh [amd64|arm64] [--binary <static trackex-hub>]
#
# Without --binary it runs build-linux.sh for the architecture first. The package tree is staged
# under $CLEAN_DEV_BUILDS/trackex/hub-deb/ and packed by dpkg-deb in a throwaway Debian container
# (pinned by digest; the tree is streamed in with tar and the .deb streamed out, no mounts).
# Output: $CLEAN_DEV_BUILDS/trackex/hub-deb/trackex-hub_<version>_<arch>.deb
# Layout: /usr/lib/trackex-hub/trackex-hub (the binary), /usr/bin/trackex-hub (runs commands as
# the service user), /usr/lib/systemd/system/trackex-hub.service, /usr/share/doc/trackex-hub/
# (copyright, NOTICE, third-party-notices.md).
# Override the packing image with TRACKEX_DEB_IMAGE.
set -euo pipefail

arch="${1:-amd64}"
case "$arch" in
  amd64) file_arch="x86-64" ;;
  arm64) file_arch="ARM aarch64" ;;
  *) echo "build-deb: unknown architecture '$arch' (use amd64 or arm64)" >&2; exit 2 ;;
esac
shift $(( $# > 0 ? 1 : 0 ))
binary=""
while [ $# -gt 0 ]; do
  case "$1" in
    --binary) [ $# -ge 2 ] || { echo "build-deb: --binary needs a path" >&2; exit 2; }; binary="$2"; shift 2 ;;
    *) echo "build-deb: unknown argument '$1'" >&2; exit 2 ;;
  esac
done

: "${CLEAN_DEV_BUILDS:?CLEAN_DEV_BUILDS is not set}"
hub_dir="$(cd "$(dirname "$0")/.." && pwd)"
repo_dir="$(cd "$hub_dir/.." && pwd)"
pkg_dir="$hub_dir/packaging/linux"
out_dir="$CLEAN_DEV_BUILDS/trackex/hub-deb"
image="${TRACKEX_DEB_IMAGE:-debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0}"

version="$(sed -n 's/^version = "\(.*\)"$/\1/p' "$hub_dir/Cargo.toml" | head -n 1)"
case "$version" in
  [0-9]*.[0-9]*.[0-9]*) ;;
  *) echo "build-deb: cannot read the version from Cargo.toml" >&2; exit 1 ;;
esac

docker info >/dev/null 2>&1 || { echo "build-deb: docker is not running (start colima)" >&2; exit 1; }

if [ -z "$binary" ]; then
  "$hub_dir/scripts/build-linux.sh" "$arch"
  binary="$CLEAN_DEV_BUILDS/trackex/hub-linux/$arch/trackex-hub"
fi
[ -f "$binary" ] || { echo "build-deb: no binary at $binary" >&2; exit 1; }
kind="$(file -b "$binary")"
case "$kind" in
  *"$file_arch"*) ;;
  *) echo "build-deb: $binary is not a $arch binary: $kind" >&2; exit 1 ;;
esac
case "$kind" in
  *"statically linked"*|*"static-pie linked"*) ;;
  *) echo "build-deb: $binary is not statically linked: $kind" >&2; exit 1 ;;
esac

stage="$out_dir/stage-$arch"
rm -rf "$stage"
mkdir -p "$stage/DEBIAN"
mkdir -p "$stage/usr/lib/trackex-hub" "$stage/usr/bin" "$stage/usr/lib/systemd/system" \
  "$stage/usr/share/doc/trackex-hub"
install -m 0755 "$binary" "$stage/usr/lib/trackex-hub/trackex-hub"
install -m 0755 "$pkg_dir/trackex-hub.sh" "$stage/usr/bin/trackex-hub"
install -m 0644 "$pkg_dir/trackex-hub.service" "$stage/usr/lib/systemd/system/trackex-hub.service"
{
  cat "$pkg_dir/debian/copyright.in"
  printf ' The full text of the GNU Affero General Public License version 3 follows.\n .\n'
  sed -e 's/^[[:space:]]*$/./' -e 's/^/ /' "$repo_dir/LICENSE"
} > "$stage/usr/share/doc/trackex-hub/copyright"
chmod 0644 "$stage/usr/share/doc/trackex-hub/copyright"
# The source offer and the third-party licences of every crate in the binary.
install -m 0644 "$repo_dir/NOTICE" "$stage/usr/share/doc/trackex-hub/NOTICE"
install -m 0644 "$repo_dir/docs/legal/hub-third-party-notices.md" \
  "$stage/usr/share/doc/trackex-hub/third-party-notices.md"
for script in postinst prerm postrm; do
  install -m 0755 "$pkg_dir/debian/$script" "$stage/DEBIAN/$script"
done
# dpkg-deb wants 0755 directories whatever the caller's umask.
find "$stage" -type d -exec chmod 0755 {} +
size="$(du -sk "$stage/usr" | cut -f1)"
sed -e "s/@VERSION@/$version/" -e "s/@ARCH@/$arch/" -e "s/@SIZE@/$size/" \
  "$pkg_dir/debian/control.in" > "$stage/DEBIAN/control"
chmod 0644 "$stage/DEBIAN/control"
if grep -q '@[A-Z]*@' "$stage/DEBIAN/control"; then
  echo "build-deb: unfilled placeholder in control" >&2; exit 1
fi

deb="$out_dir/trackex-hub_${version}_${arch}.deb"
name="trackex-hub-deb-$arch-$$"
cleanup() { docker rm -f -v "$name" >/dev/null 2>&1 || true; }
trap cleanup EXIT
# COPYFILE_DISABLE and --no-xattrs keep macOS metadata out of the stream.
COPYFILE_DISABLE=1 tar --no-xattrs -C "$stage" -cf - . \
  | docker run -i --name "$name" --network none "$image" \
      sh -euc 'mkdir /pkg && tar -C /pkg -xf - --no-same-owner \
        && dpkg-deb --root-owner-group -Zxz --build /pkg /out.deb >&2 \
        && dpkg-deb --info /out.deb >&2 && dpkg-deb --contents /out.deb >&2 \
        && cat /out.deb' > "$deb.new"
mv -f "$deb.new" "$deb"
rm -rf "$stage"

echo "build-deb: $deb"
shasum -a 256 "$deb"
