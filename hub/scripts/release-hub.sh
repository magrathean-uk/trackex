#!/usr/bin/env bash
# One-command hub release: the notarised Mac DMG, the Debian packages for amd64 and arm64, the
# PyPI wheels (macOS universal2, Linux x86_64 and aarch64) and sdist, the Docker kit and image,
# the licence notices, RELEASE.txt and SHA256SUMS, in one directory. Nothing is uploaded, and the
# wheels and sdist built here are never published: PyPI takes only the publishing workflow's
# original artefacts (hub/README.md).
#
#   hub/scripts/release-hub.sh [--out <dir>] [--identity "Developer ID Application: Name (TEAMID)"]
#                              [--notary-profile <keychain profile>] [--allow-dirty]
#
# Heavy (cargo, swiftc, three containers). Needs macOS, a running docker
# daemon (colima) and $CLEAN_DEV_BUILDS. Output: $CLEAN_DEV_BUILDS/trackex/hub-release/<version>
# unless --out is given; the directory is emptied first. A release names the commit it was built
# from (NOTICE), so a tree with uncommitted changes is refused unless --allow-dirty (test builds).
# The DMG needs a Developer ID Application certificate and the notary profile (default
# "trackex-notary"). Without them everything else is still built and checksummed, the missing
# step is printed, and the script exits 3. Any other failure exits 1, before the builds when it
# is the notary service that does not answer or refuses the profile.
set -euo pipefail

say() { echo "release-hub: $*"; }
die() { echo "release-hub: $*" >&2; exit 1; }

out=""
identity="${TRACKEX_DEVELOPER_ID:-}"
profile="${TRACKEX_NOTARY_PROFILE:-trackex-notary}"
allow_dirty=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --out) [ "$#" -ge 2 ] && [ -n "$2" ] || die "--out needs a directory"; out="$2"; shift 2 ;;
    --identity) [ "$#" -ge 2 ] && [ -n "$2" ] || die "--identity needs a value"; identity="$2"; shift 2 ;;
    --notary-profile) [ "$#" -ge 2 ] && [ -n "$2" ] || die "--notary-profile needs a value"; profile="$2"; shift 2 ;;
    --allow-dirty) allow_dirty=1; shift ;;
    -h|--help) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[ "$(uname -s)" = Darwin ] || die "macOS is required (the DMG is built and notarised here)"
: "${CLEAN_DEV_BUILDS:?CLEAN_DEV_BUILDS is not set}"
for tool in docker git gzip security shasum tar xcrun; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is required"
done
hub_dir="$(cd "$(dirname "$0")/.." && pwd)"
repo_dir="$(cd "$hub_dir/.." && pwd)"
# Test seam: hub/scripts/tests/release.sh points this at stub build scripts; a release never sets it.
scripts="${TRACKEX_RELEASE_SCRIPTS:-$hub_dir/scripts}"

version="$(sed -n 's/^version = "\([^"]*\)"$/\1/p' "$hub_dir/Cargo.toml" | head -n 1)"
case "$version" in
  [0-9]*.[0-9]*.[0-9]*) ;;
  *) die "cannot read the version from hub/Cargo.toml" ;;
esac
commit="$(git -C "$repo_dir" rev-parse HEAD)"
if [ -n "$(git -C "$repo_dir" status --porcelain)" ]; then
  [ "$allow_dirty" -eq 1 ] || die "the tree has uncommitted changes; commit them (a release names its commit) or pass --allow-dirty for a test build"
  commit="$commit-dirty"
fi
for f in LICENSE NOTICE docs/legal/hub-third-party-notices.md docs/legal/hub-third-party-sbom.json; do
  [ -s "$repo_dir/$f" ] || die "missing $f (run scripts/generate-third-party-legal.py --write)"
done
docker info >/dev/null 2>&1 || die "docker is not running (start colima)"

out="${out:-$CLEAN_DEV_BUILDS/trackex/hub-release/$version}"
case "$out" in /*) ;; *) out="$PWD/$out" ;; esac
in_repo() { case "$1/" in "$2"/*) return 0 ;; *) return 1 ;; esac; }
in_repo "$out" "$repo_dir" && die "--out must be outside the repository"
mkdir -p "$out"
out="$(cd "$out" && pwd -P)"
in_repo "$out" "$(cd "$repo_dir" && pwd -P)" && die "--out must be outside the repository"
# A failed or complete release has the same first line in its marker.
if [ -n "$(ls -A "$out")" ]; then
  marker="$out/RELEASE.txt"
  header=""
  if [ -f "$marker" ] && [ ! -L "$marker" ]; then
    IFS= read -r header < "$marker" || header=""
  fi
  [[ "$header" =~ ^Trackex\ hub\ [0-9]+\.[0-9]+\.[0-9]+([-+][A-Za-z0-9.+-]+)?$ ]] \
    || die "$out is not empty and holds no earlier Trackex release; choose another --out"
fi
find "$out" -mindepth 1 -delete
# Marks the directory as a release from the start, so a failed run can be repeated over it.
printf 'Trackex hub %s\nstatus: unfinished (the release did not complete)\n' "$version" > "$out/RELEASE.txt"
work="$(mktemp -d "$out/.work.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# 1. Mac credentials, checked first so the one missing step is known before the long builds.
# Only "none at all" is the missing step. A notary check that fails for another reason (no network, an
# Apple outage, an expired password) stops here with notarytool's own message, because the builds would
# end without a DMG. Anything else (several identities, a wrong --identity, a rejected notarisation) is
# left to release-macos.sh, which fails with its own message.
mac_missing=""
if [ -z "$identity" ] \
  && ! grep -q '"Developer ID Application: ' < <(security find-identity -v -p codesigning 2>/dev/null); then
  mac_missing="no Developer ID Application certificate in the keychain"
elif ! notary="$(xcrun notarytool history --keychain-profile "$profile" --output-format json 2>&1)"; then
  case "$notary" in
    *"No Keychain password item found"*) mac_missing="no notary keychain profile \"$profile\"" ;;
    *) die "the notary profile \"$profile\" cannot be checked, so nothing was built. notarytool says: $notary" ;;
  esac
fi
mac_step="create a Developer ID Application certificate (Xcode > Settings > Accounts > Manage \
Certificates > + > Developer ID Application), then run: xcrun notarytool store-credentials $profile \
--apple-id <Apple ID> --team-id <TEAMID> (it asks for an app-specific password); then run \
hub/scripts/release-hub.sh again"
if [ -n "$mac_missing" ]; then
  say "the notarised DMG will be skipped: $mac_missing. Building everything else."
fi

# 2. The notarised DMG (signs, notarises and staples the app and the DMG, Gatekeeper-checks both).
dmg_name="Trackex-Hub-$version.dmg"
if [ -z "$mac_missing" ]; then
  say "Mac DMG"
  mac_args=(--out "$work/macos" --notary-profile "$profile")
  [ -z "$identity" ] || mac_args+=(--identity "$identity")
  "$scripts/release-macos.sh" "${mac_args[@]}" || die "release-macos.sh failed"
  [ -f "$work/macos/$dmg_name" ] || die "release-macos.sh left no $dmg_name"
  cp "$work/macos/$dmg_name" "$out/$dmg_name"
fi

# 3. Debian packages, one per architecture (each builds its static musl binary first).
for arch in amd64 arm64; do
  say "Debian package ($arch)"
  "$scripts/build-deb.sh" "$arch" || die "build-deb.sh $arch failed"
  deb="$CLEAN_DEV_BUILDS/trackex/hub-deb/trackex-hub_${version}_${arch}.deb"
  [ -f "$deb" ] || die "build-deb.sh $arch left no $deb"
  cp "$deb" "$out/"
done

# 3b. The PyPI package: one wheel per platform carrying the binary, and the sdist (built, never
# uploaded here).
say "PyPI wheels and sdist"
"$scripts/build-wheels.sh" --out "$work/pypi" || die "build-wheels.sh failed"
for pattern in "trackex_hub-$version-py3-none-macosx_*universal2*.whl" \
  "trackex_hub-$version-py3-none-*manylinux*_x86_64*.whl" \
  "trackex_hub-$version-py3-none-*manylinux*_aarch64*.whl" "trackex_hub-$version.tar.gz"; do
  # shellcheck disable=SC2086 # the pattern is a glob on purpose
  set -- "$work/pypi"/$pattern
  [ -e "$1" ] || die "build-wheels.sh left no $pattern"
  # The first of several would be a guess, so the release stops.
  [ "$#" -eq 1 ] || die "build-wheels.sh left $# files for $pattern, expected one: ${*##*/}"
  [ -f "$1" ] && [ -s "$1" ] || die "build-wheels.sh left an empty ${1##*/}"
  cp "$1" "$out/"
done

# 4. The Docker kit: the image's build context, compose.yaml, the notices and the hub guides,
# so `docker compose up -d --build` works from the unpacked directory on amd64 and arm64 hosts.
say "Docker kit and image"
kit_name="trackex-hub-docker-$version"
kit="$work/$kit_name"
mkdir -p "$kit"
# A tar reader can stop at the end marker before the writer finishes its padded block.
kit_archive="$work/kit.tar"
(cd "$hub_dir" && COPYFILE_DISABLE=1 tar --no-xattrs -cf "$kit_archive" Dockerfile compose.yaml .dockerignore \
  Cargo.toml Cargo.lock rust-toolchain.toml src migrations examples packaging/linux/docker-entrypoint.sh)
tar -C "$kit" -xf "$kit_archive"
rm "$kit_archive"
cp "$repo_dir/LICENSE" "$repo_dir/NOTICE" "$kit/"
cp "$repo_dir/docs/legal/hub-third-party-notices.md" "$kit/THIRD-PARTY-NOTICES.md"
mkdir -p "$kit/docs"
# The kit carries the hub guides and no other document, so their links out of docs/hub/ lead to the
# published files of the commit the kit is built from.
published="https://github.com/magrathean-uk/trackex/blob/${commit%-dirty}"
for guide in "$repo_dir"/docs/hub/*.md; do
  sed -e "s|](\.\./\.\./|]($published/|g" -e "s|](\.\./|]($published/docs/|g" "$guide" \
    > "$kit/docs/$(basename "$guide")"
done
cat > "$kit/README.md" <<EOF
# Trackex hub $version for Docker

Install: docs/install-docker.md. Pairing, away from home, upgrade, backup and uninstall: docs/.
The guides link to the rest of the documentation on GitHub, at the commit the kit was built from.
Built from commit $commit. Licence: LICENSE (AGPL-3.0-only); source offer: NOTICE; the licences
of every crate in the hub: THIRD-PARTY-NOTICES.md.
EOF
chmod -R u=rwX,go=rX "$kit"
COPYFILE_DISABLE=1 tar --no-xattrs -C "$work" -cf - "$kit_name" | gzip -n -9 > "$out/$kit_name.tar.gz"

# The image is built from the kit itself, which proves the kit builds. It is for this machine's
# architecture; `docker load` it and compose uses it instead of building (same tag).
docker build -q -t trackex-hub:local -t "trackex-hub:$version" "$kit" >/dev/null \
  || die "docker build failed"
image_arch="$(docker image inspect -f '{{.Architecture}}' "trackex-hub:$version")"
case "$image_arch" in
  amd64|arm64) ;;
  *) die "unexpected image architecture: $image_arch" ;;
esac
image_file="trackex-hub-image_${version}_${image_arch}.tar.gz"
docker save "trackex-hub:$version" trackex-hub:local | gzip -n > "$out/$image_file"

# 5. Notices beside the binaries: the AGPL text, the source offer and every crate's licence.
cp "$repo_dir/LICENSE" "$out/LICENSE"
cp "$repo_dir/NOTICE" "$out/NOTICE"
cp "$repo_dir/docs/legal/hub-third-party-notices.md" "$out/THIRD-PARTY-NOTICES.md"
cp "$repo_dir/docs/legal/hub-third-party-sbom.json" "$out/third-party-sbom.json"

# 6. RELEASE.txt and SHA256SUMS over every file in the release.
{
  echo "Trackex hub $version"
  echo "commit: $commit"
  echo "built: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if [ -n "$mac_missing" ]; then
    echo "status: incomplete, no Mac DMG ($mac_missing)"
  else
    echo "status: complete"
  fi
  echo "docker image architecture: $image_arch"
  echo "pypi: trackex_hub-$version* built here are not for upload; use the original workflow artefacts (hub/README.md)"
  echo "install: docs/hub/README.md in the source repository"
} > "$out/RELEASE.txt"
rm -rf "$work"
trap - EXIT
files="$(cd "$out" && find . -maxdepth 1 -type f ! -name '.*' | sed 's|^\./||' | LC_ALL=C sort)"
(cd "$out" && printf '%s\n' "$files" | while IFS= read -r f; do shasum -a 256 "$f"; done) > "$out/.SHA256SUMS.new"
mv "$out/.SHA256SUMS.new" "$out/SHA256SUMS"
(cd "$out" && shasum -a 256 -c --quiet SHA256SUMS) || die "SHA256SUMS does not verify"

say "release in $out"
sed 's/^/  /' "$out/SHA256SUMS"
say "PyPI: never upload the wheels or sdist built here. The publishing workflow uploads its own artefacts (hub/README.md)."
say "PyPI, if publication failed before any upload: rerun the failed job."
# The token is read without echo, so it never becomes part of a command line the shell saves.
say "PyPI, after a partial upload: compare PyPI's hashes with the build summary, download the original workflow artefact trackex-hub-$version and upload only the missing files: read -rs UV_PUBLISH_TOKEN; export UV_PUBLISH_TOKEN; uv publish <missing files from the original artefact>; unset UV_PUBLISH_TOKEN"
say "for a published version, first replace the wheels and sdist here with the files from PyPI and write SHA256SUMS again (hub/README.md#release)"
say "then sign it before anything is released (by hand): gpg --local-user A8D0E923E503293D74971EFCD36321937AEBBDAA --armor --detach-sign --output $out/SHA256SUMS.asc $out/SHA256SUMS"
if [ -n "$mac_missing" ]; then
  echo "release-hub: INCOMPLETE: the notarised Mac DMG was not built ($mac_missing)." >&2
  echo "release-hub: the one step for G: $mac_step." >&2
  exit 3
fi
