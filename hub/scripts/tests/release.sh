#!/usr/bin/env bash
# Tests hub/scripts/release-hub.sh, the notices bundled into each package and the hub guides.
#
# Usage: release.sh          static: argument checks, then release-hub.sh against stub build
#                            scripts, docker, git, security and xcrun (no build, no daemon, fast):
#                            missing Mac credentials (everything else built, the one step named,
#                            exit 3), a notary service that does not answer, the full release, a failing Mac release, a dirty tree, the
#                            output directory guard, the Docker kit's contents and SHA256SUMS
#        release.sh --live   also runs the real release-hub.sh --allow-dirty into a scratch
#                            directory (heavy; needs docker running) and
#                            checks its SHA256SUMS, packages and kit; exit 3 (no Developer ID) is
#                            accepted there
set -euo pipefail

hub_dir="$(cd "$(dirname "$0")/../.." && pwd)"
repo_dir="$(cd "$hub_dir/.." && pwd)"
release="$hub_dir/scripts/release-hub.sh"
bad=0
fail() { echo "not ok - $*" >&2; bad=1; }
pass() { echo "ok - $*"; }
tmp="$(mktemp -d "${TMPDIR:-/tmp}/trackex-release-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
# Compare the paths passed to the build stubs in the same physical form as release-hub.sh.
tmp="$(cd "$tmp" && pwd -P)"
version="$(sed -n 's/^version = "\([^"]*\)"$/\1/p' "$hub_dir/Cargo.toml" | head -n 1)"

# 1. Scripts parse and pass shellcheck.
for f in "$release" "$0"; do
  bash -n "$f" || fail "bash -n $f"
  [ -x "$f" ] || fail "$f is not executable"
done
if command -v shellcheck >/dev/null; then
  shellcheck "$release" || fail "shellcheck release-hub.sh"
  shellcheck -e SC2015 "$0" || fail "shellcheck release.sh"
fi
pass "scripts parse"

# 2. Notices travel with every package; the guides exist and link to each other.
grep -q 'Resources/NOTICE"' "$hub_dir/scripts/build-macos.sh" \
  && grep -q 'hub-third-party-notices.md' "$hub_dir/scripts/build-macos.sh" || fail "the Mac app does not bundle the notices"
grep -q 'doc/trackex-hub/NOTICE"' "$hub_dir/scripts/build-deb.sh" \
  && grep -q 'doc/trackex-hub/third-party-notices.md"' "$hub_dir/scripts/build-deb.sh" || fail "the .deb does not bundle the notices"
for doc in README install-mac install-debian install-docker pairing away-from-home maintenance; do
  [ -s "$repo_dir/docs/hub/$doc.md" ] || fail "docs/hub/$doc.md is missing"
done
links() { # <markdown file>: the target of every link, one per line
  grep -o '](\([^)]*\))' "$1" | sed 's/^](\(.*\))$/\1/' || true
}
links_resolve() { # <markdown file...>: every relative link leads to a file beside its guide
  local f link target missing=0
  for f in "$@"; do
    while IFS= read -r link; do
      target="${link%%#*}"
      [ -z "$target" ] || [ -e "$(dirname "$f")/$target" ] \
        || { echo "$(basename "$f") links to a missing $target" >&2; missing=1; }
    done < <(links "$f" | grep -v '^[a-z]*:' || true)
  done
  return "$missing"
}
links_resolve "$repo_dir"/docs/hub/*.md "$hub_dir/README.md" || fail "a guide has a dead link"
grep -qi 'never put a proxy' "$repo_dir/docs/hub/away-from-home.md" || fail "away-from-home.md does not forbid a proxy"
grep -q 'TRACKEX_PUBLISH_ADDRESS' "$repo_dir/docs/hub/install-docker.md" || fail "install-docker.md does not explain the publish address"
pass "notices bundled in the Mac app and the .deb; guides present and linked"

# 3. Argument checks.
expect() { # <want exit> <want text> <command...>
  local want="$1" text="$2" code out; shift 2
  set +e; out="$("$@" 2>&1)"; code=$?; set -e
  [ "$code" = "$want" ] && [[ "$out" == *"$text"* ]] || fail "$* exited $code (want $want, \"$text\"): $out"
}
expect 1 "unknown argument" "$release" --bogus
expect 1 "--out needs a directory" "$release" --out
expect 1 "CLEAN_DEV_BUILDS" env -u CLEAN_DEV_BUILDS "$release"
pass "argument checks"

# 4. Stub tools: build scripts via TRACKEX_RELEASE_SCRIPTS, the rest on PATH.
stubs="$tmp/stubs" scripts="$tmp/scripts"
mkdir -p "$stubs" "$scripts"
cat > "$scripts/release-macos.sh" <<'EOF'
#!/bin/sh
echo "release-macos $*" >> "$STUB_CALLS"
[ -z "${STUB_MAC_FAIL:-}" ] || { echo "stub notarisation rejected" >&2; exit 1; }
while [ $# -gt 0 ]; do case "$1" in --out) out="$2"; shift 2 ;; *) shift ;; esac; done
mkdir -p "$out" && echo dmg > "$out/Trackex-Hub-$STUB_VERSION.dmg"
EOF
cat > "$scripts/build-deb.sh" <<'EOF'
#!/bin/sh
echo "build-deb $*" >> "$STUB_CALLS"
mkdir -p "$CLEAN_DEV_BUILDS/trackex/hub-deb"
echo "deb $1" > "$CLEAN_DEV_BUILDS/trackex/hub-deb/trackex-hub_${STUB_VERSION}_$1.deb"
EOF
cat > "$scripts/build-wheels.sh" <<'EOF'
#!/bin/sh
echo "build-wheels $*" >> "$STUB_CALLS"
out="$2" v="$STUB_VERSION"
mkdir -p "$out"
for f in "trackex_hub-$v-py3-none-macosx_13_0_arm64.macosx_13_0_universal2.macosx_13_0_x86_64.whl" \
  "trackex_hub-$v-py3-none-manylinux_2_17_x86_64.manylinux2014_x86_64.musllinux_1_1_x86_64.whl" \
  "trackex_hub-$v-py3-none-manylinux_2_17_aarch64.manylinux2014_aarch64.musllinux_1_1_aarch64.whl" \
  "trackex_hub-$v.tar.gz"; do echo "$f" > "$out/$f"; done
cd "$out" || exit 1
case "${STUB_WHEELS:-}" in
  "missing "*) rm -- *"${STUB_WHEELS#* }"* ;;
  "empty "*) for f in *"${STUB_WHEELS#* }"*; do : > "$f"; done ;;
  double) echo second > "trackex_hub-$v-py3-none-macosx_14_0_arm64.macosx_14_0_universal2.macosx_14_0_x86_64.whl" ;;
esac
EOF
cat > "$stubs/docker" <<'EOF'
#!/bin/sh
case "$1" in
  info) [ -z "${STUB_NO_DOCKER:-}" ] ;;
  build) echo "docker $*" >> "$STUB_CALLS"; eval "kit=\${$#}"; [ -f "$kit/Dockerfile" ] ;;
  image) echo "${STUB_ARCH:-arm64}" ;;
  save) echo "docker $*" >> "$STUB_CALLS"; echo image ;;
  *) echo "docker stub: $*" >&2; exit 1 ;;
esac
EOF
cat > "$stubs/git" <<'EOF'
#!/bin/sh
case "$*" in
  *"rev-parse HEAD") echo 0123456789abcdef0123456789abcdef01234567 ;;
  *"status --porcelain") [ -z "${STUB_DIRTY:-}" ] || echo " M hub/README.md" ;;
  *) echo "git stub: $*" >&2; exit 1 ;;
esac
EOF
cat > "$stubs/security" <<'EOF'
#!/bin/sh
if [ -n "${STUB_DEVID:-}" ]; then
  echo '  1) ABCDEF "Developer ID Application: Test Person (ABCDE12345)"'
  echo '     1 valid identities found'
else
  echo '     0 valid identities found'
fi
EOF
cat > "$stubs/xcrun" <<'EOF'
#!/bin/sh
case "$*" in
  "notarytool history"*)
    if [ -n "${STUB_NOTARY_ERROR:-}" ]; then echo "$STUB_NOTARY_ERROR" >&2; exit 1; fi
    if [ -n "${STUB_PROFILE:-}" ]; then echo '{"history":[]}'; exit 0; fi
    echo "Error: No Keychain password item found for profile: $4" >&2; exit 69 ;;
  *) echo "xcrun stub: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$stubs"/* "$scripts"/*
builds="$tmp/builds"
run() { # <out dir> [args...]: runs release-hub.sh with the stubs; stdout+stderr in $tmp/log
  local dir="$1"; shift
  : > "$tmp/calls"
  set +e
  env -u TRACKEX_DEVELOPER_ID -u TRACKEX_NOTARY_PROFILE PATH="$stubs:$PATH" CLEAN_DEV_BUILDS="$builds" \
    TRACKEX_RELEASE_SCRIPTS="$scripts" STUB_CALLS="$tmp/calls" STUB_VERSION="$version" \
    "$release" --out "$dir" "$@" > "$tmp/log" 2>&1
  code=$?
  set -e
}
foreign="$tmp/foreign-with-marker"
mkdir "$foreign"
printf "Other release\n" > "$foreign/RELEASE.txt"
printf "keep\n" > "$foreign/keep.txt"
run "$foreign"
if [ "$code" = 1 ] && grep -qxF "Other release" "$foreign/RELEASE.txt" \
  && [ -f "$foreign/keep.txt" ] && [ ! -s "$tmp/calls" ]; then
  pass "unrelated release marker and files preserved"
else
  fail "unrelated release marker or files were replaced"
fi
if [ "${1:-}" = "--output-guard-only" ]; then
  [ "$bad" -eq 0 ]
  exit
fi

# The Mac release and the PyPI version check have their own stub-only tests.
"$hub_dir/scripts/tests/release-macos.sh" || fail "tests/release-macos.sh"
python3 -I -B "$hub_dir/scripts/tests/pypi-version.py" || fail "tests/pypi-version.py"

sums_cover_all() { # <dir>: SHA256SUMS verifies and lists every file but itself
  local dir="$1" listed actual
  (cd "$dir" && shasum -a 256 -c --quiet SHA256SUMS) || return 1
  listed="$(awk '{print $2}' "$dir/SHA256SUMS" | LC_ALL=C sort)"
  actual="$(cd "$dir" && find . -mindepth 1 -maxdepth 1 ! -name SHA256SUMS | sed 's|^\./||' | LC_ALL=C sort)"
  [ "$listed" = "$actual" ]
}
common=(LICENSE NOTICE THIRD-PARTY-NOTICES.md third-party-sbom.json RELEASE.txt
  "trackex-hub_${version}_amd64.deb" "trackex-hub_${version}_arm64.deb"
  "trackex-hub-docker-$version.tar.gz" "trackex-hub-image_${version}_arm64.tar.gz"
  "trackex_hub-$version-py3-none-macosx_13_0_arm64.macosx_13_0_universal2.macosx_13_0_x86_64.whl"
  "trackex_hub-$version-py3-none-manylinux_2_17_x86_64.manylinux2014_x86_64.musllinux_1_1_x86_64.whl"
  "trackex_hub-$version-py3-none-manylinux_2_17_aarch64.manylinux2014_aarch64.musllinux_1_1_aarch64.whl"
  "trackex_hub-$version.tar.gz")

# 4a. No Developer ID: everything else is built and checksummed, the one step is named, exit 3.
rel="$tmp/rel"
run "$rel"
[ "$code" = 3 ] || fail "no Developer ID: exit $code (want 3): $(cat "$tmp/log")"
grep -q "INCOMPLETE: the notarised Mac DMG was not built (no Developer ID Application certificate" "$tmp/log" \
  || fail "no Developer ID: no incomplete message"
grep -q "create a Developer ID Application certificate.*xcrun notarytool store-credentials trackex-notary" "$tmp/log" \
  || fail "no Developer ID: the step for G is not named"
[ "$(grep -n 'DMG will be skipped' "$tmp/log" | cut -d: -f1)" -lt "$(grep -n 'Debian package (amd64)' "$tmp/log" | cut -d: -f1)" ] \
  || fail "no Developer ID: not reported before the builds"
! grep -q '^release-macos' "$tmp/calls" || fail "no Developer ID: release-macos.sh ran"
for f in "${common[@]}"; do [ -s "$rel/$f" ] || fail "no Developer ID: $f missing"; done
[ ! -e "$rel/Trackex-Hub-$version.dmg" ] || fail "no Developer ID: a DMG was produced"
sums_cover_all "$rel" || fail "no Developer ID: SHA256SUMS does not cover the release"
grep -q '^status: incomplete' "$rel/RELEASE.txt" || fail "no Developer ID: RELEASE.txt not marked incomplete"
grep -q '^commit: 0123456789abcdef0123456789abcdef01234567$' "$rel/RELEASE.txt" || fail "RELEASE.txt does not name the commit"
cmp -s "$rel/THIRD-PARTY-NOTICES.md" "$repo_dir/docs/legal/hub-third-party-notices.md" || fail "third-party notices differ"
grep -q '^build-deb amd64$' "$tmp/calls" && grep -q '^build-deb arm64$' "$tmp/calls" || fail "both Debian packages not built"
grep -q "^build-wheels --out $rel/.work.[A-Za-z0-9]*/pypi$" "$tmp/calls" || fail "the PyPI wheels were not built"
# The wheels and sdist built here are never what gets published (hub/README.md): the only upload command
# names the original workflow artefacts.
[ "$(grep -o 'uv publish[^;]*' "$tmp/log")" = "uv publish <missing files from the original artefact>" ] \
  || fail "the instructions publish something other than the original artefacts: $(grep 'publish' "$tmp/log")"
grep -q "never upload the wheels or sdist built here" "$tmp/log" \
  && grep -q "failed before any upload: rerun the failed job" "$tmp/log" \
  && grep -q "download the original workflow artefact trackex-hub-$version and upload only the missing files" "$tmp/log" \
  && grep -q "replace the wheels and sdist here with the files from PyPI" "$tmp/log" \
  || fail "the PyPI publication instructions are incomplete"
grep -q "read -rs UV_PUBLISH_TOKEN;" "$tmp/log" && ! grep -q "UV_PUBLISH_TOKEN=" "$tmp/log" \
  || fail "the PyPI upload command puts the token on the command line"
grep -q '^pypi: trackex_hub-.* not for upload; use the original workflow artefacts' "$rel/RELEASE.txt" \
  || fail "RELEASE.txt does not send PyPI publication to the original artefacts"
pass "no Developer ID: Debian, PyPI wheels, Docker and notices built and checksummed; the step for G named; exit 3"

# The Docker kit holds the build context, compose, the guides and the notices, and was built.
mkdir "$tmp/unpacked-kit"
if tar -xzf "$rel/trackex-hub-docker-$version.tar.gz" -C "$tmp/unpacked-kit" 2>/dev/null \
  && cmp -s "$hub_dir/Cargo.lock" "$tmp/unpacked-kit/trackex-hub-docker-$version/Cargo.lock"; then
  pass "Docker kit archive preserves the lockfile"
else
  fail "Docker kit archive is missing or incomplete"
fi
tar -tzf "$rel/trackex-hub-docker-$version.tar.gz" | sed "s|^trackex-hub-docker-$version/||" > "$tmp/kit"
for f in Dockerfile compose.yaml .dockerignore Cargo.toml Cargo.lock rust-toolchain.toml src/main.rs migrations/ examples/ \
  packaging/linux/docker-entrypoint.sh LICENSE NOTICE THIRD-PARTY-NOTICES.md README.md \
  docs/install-docker.md docs/pairing.md; do
  grep -qx -- "$f" "$tmp/kit" || fail "Docker kit lacks $f"
done
top="$(cut -d/ -f1 "$tmp/kit" | grep -v '^$' | LC_ALL=C sort -u | tr '\n' ' ')"
[ "$top" = ".dockerignore Cargo.lock Cargo.toml Dockerfile LICENSE NOTICE README.md THIRD-PARTY-NOTICES.md compose.yaml docs examples migrations packaging rust-toolchain.toml src " ] \
  || fail "Docker kit holds something else at its top: $top"
[ "$(grep '^docs/.' "$tmp/kit" | LC_ALL=C sort)" = "$(cd "$repo_dir" && printf '%s\n' docs/hub/*.md | sed 's|^docs/hub/|docs/|' | LC_ALL=C sort)" ] \
  || fail "Docker kit does not hold exactly the hub guides"
! grep -qE '(^|/)(target|\.git)/|\.sqlite|config\.toml$' "$tmp/kit" || fail "Docker kit carries build output or data"
grep -q "^docker build -q -t trackex-hub:local -t trackex-hub:$version .*/trackex-hub-docker-$version$" "$tmp/calls" \
  || fail "the image was not built from the kit"
grep -q "^docker save trackex-hub:$version trackex-hub:local$" "$tmp/calls" || fail "the image was not saved"
pass "Docker kit: build context, compose, guides and notices; the image is built from it"

# A reader of the unpacked kit can follow every link: a relative one leads to a file in the kit, and
# one to a file of the repository names the kit's commit and a file that is there. A link to a branch
# or another commit would lead to another version of the text.
unpacked="$tmp/unpacked-kit/trackex-hub-docker-$version"
repository="https://github.com/magrathean-uk/trackex"
published="$repository/blob/0123456789abcdef0123456789abcdef01234567"
published_resolve() { # <markdown file...>: every link into the repository's files is such a link
  local f link target missing=0
  for f in "$@"; do
    while IFS= read -r link; do
      target="${link#"$published"/}"
      target="${target%%#*}"
      [ "$target" != "$link" ] && [ -e "$repo_dir/$target" ] \
        || { echo "$(basename "$f") links to $link, not to a file of the kit's commit" >&2; missing=1; }
    done < <(links "$f" | grep -E "^$repository/(blob|tree|raw)/" || true)
  done
  return "$missing"
}
links_resolve "$unpacked/README.md" "$unpacked"/docs/*.md || fail "Docker kit: a guide has a dead link"
published_resolve "$unpacked"/docs/*.md || fail "Docker kit: a guide links to a wrong file on GitHub"
# The check itself: a branch, another commit and a file that is not there are all refused.
for wrong in "$repository/blob/main/docs/hub/README.md" "$repository/blob/89abcdef/docs/hub/README.md" "$published/docs/nope.md"; do
  echo "[wrong]($wrong)" > "$tmp/wrong.md"
  ! published_resolve "$tmp/wrong.md" 2>/dev/null || fail "the link check accepts $wrong"
done
kit_links() { grep -qF "]($published/$2" "$unpacked/docs/$1" || fail "Docker kit: $1 does not link to $2"; }
kit_links install-docker.md docs/releases/verification.md#verifying-a-release
kit_links maintenance.md docs/api/restore-recovery.md
kit_links configuration.md docs/guides/troubleshooting.md#the-hub-will-not-start
kit_links README.md CHANGELOG.md
# Nothing but those links differs from the guides in the repository.
for f in "$repo_dir"/docs/hub/*.md; do
  sed -e "s|]($published/docs/|](../|g" -e "s|]($published/|](../../|g" "$unpacked/docs/$(basename "$f")" \
    | cmp -s - "$f" || fail "Docker kit: $(basename "$f") differs from the repository's in more than its links"
done
pass "Docker kit: every link in its guides leads to a file in the kit or to the published commit"

# 4b. Developer ID but no notary profile: the same, naming the profile.
STUB_DEVID=1 run "$rel"
[ "$code" = 3 ] && grep -q 'no notary keychain profile "trackex-notary"' "$tmp/log" \
  || fail "no notary profile: exit $code: $(cat "$tmp/log")"
pass "no notary profile: exit 3 naming the profile"
STUB_DEVID=1 STUB_NOTARY_ERROR="Error: The Internet connection appears to be offline." run "$rel"
[ "$code" = 1 ] && grep -q "connection appears to be offline" "$tmp/log" && [ ! -s "$tmp/calls" ] \
  || fail "notary service unreachable: exit $code: $(cat "$tmp/log")"
! grep -q "no notary keychain profile" "$tmp/log" || fail "notary service unreachable: reported as a missing profile"
pass "notary service unreachable: exit 1 with its message, before any build"

# 4c. Everything present: the DMG joins the release.
STUB_DEVID=1 STUB_PROFILE=1 run "$rel"
[ "$code" = 0 ] || fail "full release: exit $code: $(cat "$tmp/log")"
grep -q "^release-macos --out $rel/.work.[A-Za-z0-9]*/macos --notary-profile trackex-notary$" "$tmp/calls" \
  || fail "full release: release-macos.sh not called as expected: $(cat "$tmp/calls")"
[ -s "$rel/Trackex-Hub-$version.dmg" ] || fail "full release: no DMG"
sums_cover_all "$rel" || fail "full release: SHA256SUMS does not cover the release"
grep -q "  Trackex-Hub-$version.dmg$" "$rel/SHA256SUMS" || fail "full release: DMG not in SHA256SUMS"
grep -q '^status: complete' "$rel/RELEASE.txt" || fail "full release: RELEASE.txt not complete"
[ -z "$(find "$rel" -name '.*' -mindepth 1)" ] || fail "full release: work files left behind"
STUB_PROFILE=1 run "$rel" --identity "Developer ID Application: Other (ZYXWV98765)" --notary-profile p2
[ "$code" = 0 ] && grep -q -- '--notary-profile p2 --identity Developer ID Application: Other (ZYXWV98765)$' "$tmp/calls" \
  || fail "--identity and --notary-profile not passed on: $(cat "$tmp/calls")"
pass "full release: notarised DMG included, checksummed, exit 0; identity and profile passed on"

# 4d. A failing Mac release fails the release.
STUB_DEVID=1 STUB_PROFILE=1 STUB_MAC_FAIL=1 run "$rel"
[ "$code" = 1 ] && grep -q "release-macos.sh failed" "$tmp/log" || fail "Mac failure: exit $code"
[ ! -e "$rel/SHA256SUMS" ] && grep -q '^status: unfinished' "$rel/RELEASE.txt" \
  || fail "Mac failure: SHA256SUMS written or RELEASE.txt not marked unfinished"
pass "a failing Mac release fails without SHA256SUMS"

# 4e. One file per platform and one sdist, none empty: anything else stops the release.
wheels_refused() { # <STUB_WHEELS> <text>
  STUB_WHEELS="$1" run "$rel"
  [ "$code" = 1 ] && grep -qF -- "$2" "$tmp/log" || fail "wheels ($1): exit $code: $(cat "$tmp/log")"
  [ ! -e "$rel/SHA256SUMS" ] && grep -q '^status: unfinished' "$rel/RELEASE.txt" \
    || fail "wheels ($1): SHA256SUMS written or RELEASE.txt not marked unfinished"
}
for platform in universal2 manylinux2014_x86_64 manylinux2014_aarch64 .tar.gz; do
  wheels_refused "missing $platform" "build-wheels.sh left no trackex_hub-$version"
  wheels_refused "empty $platform" "build-wheels.sh left an empty trackex_hub-$version"
done
wheels_refused double "build-wheels.sh left 2 files for trackex_hub-$version-py3-none-macosx_*universal2*.whl, expected one"
grep -q 'macosx_13_0_x86_64.whl trackex_hub-.*macosx_14_0_x86_64.whl$' "$tmp/log" || fail "wheels (double): the two files are not named"
pass "a missing, empty or second wheel for a platform and a missing or empty sdist stop the release"

# 4f. Dirty tree, docker down and a foreign --out are refused before any build.
STUB_DIRTY=1 run "$tmp/rel-dirty"
[ "$code" = 1 ] && grep -q "uncommitted changes" "$tmp/log" && [ ! -s "$tmp/calls" ] || fail "dirty tree: exit $code"
STUB_DIRTY=1 run "$tmp/rel-dirty" --allow-dirty
[ "$code" = 3 ] && grep -q '^commit: [0-9a-f]*-dirty$' "$tmp/rel-dirty/RELEASE.txt" || fail "--allow-dirty: exit $code"
STUB_NO_DOCKER=1 run "$tmp/rel-nodocker"
[ "$code" = 1 ] && grep -q "docker is not running" "$tmp/log" && [ ! -s "$tmp/calls" ] || fail "docker down: exit $code"
mkdir -p "$tmp/foreign" && echo keep > "$tmp/foreign/keep.txt"
run "$tmp/foreign"
[ "$code" = 1 ] && [ -f "$tmp/foreign/keep.txt" ] && [ ! -s "$tmp/calls" ] || fail "foreign --out: exit $code"
run "$repo_dir/hub/target-release-test"
[ "$code" = 1 ] && grep -q "outside the repository" "$tmp/log" && [ ! -e "$repo_dir/hub/target-release-test" ] \
  || fail "--out inside the repository: exit $code"
echo stale > "$rel/stale.txt"
run "$rel"
[ "$code" = 3 ] && [ ! -e "$rel/stale.txt" ] && [ ! -e "$rel/Trackex-Hub-$version.dmg" ] \
  || fail "rerun over an earlier release did not replace it"
pass "dirty tree, docker down and a foreign or in-repo --out refused before building; reruns replace"

[ "$bad" -eq 0 ] || exit 1
[ "${1:-}" = "--live" ] || exit 0

# ---- live: the real release into a scratch directory --------------------------------------------
: "${CLEAN_DEV_BUILDS:?CLEAN_DEV_BUILDS is not set}"
live="$CLEAN_DEV_BUILDS/trackex/hub-release-test"
mkdir -p "$live"
[ -z "$(ls -A "$live")" ] || [ -f "$live/RELEASE.txt" ] || { echo "not ok - $live is not a release" >&2; exit 1; }
set +e
"$release" --allow-dirty --out "$live"
code=$?
set -e
[ "$code" = 0 ] || [ "$code" = 3 ] || { echo "not ok - release-hub.sh exited $code" >&2; exit 1; }
sums_cover_all "$live" || fail "live: SHA256SUMS does not cover the release"
for arch in amd64 arm64; do
  tar -xOf "$live/trackex-hub_${version}_$arch.deb" control.tar.xz >/dev/null 2>&1 \
    || ar p "$live/trackex-hub_${version}_$arch.deb" control.tar.xz >/dev/null 2>&1 \
    || fail "live: $arch .deb is not a Debian archive"
done
gzip -t "$live/trackex-hub-docker-$version.tar.gz" || fail "live: Docker kit is not a gzip file"
[ "$bad" -eq 0 ] || exit 1
echo "ok - live release (exit $code) in $live"
