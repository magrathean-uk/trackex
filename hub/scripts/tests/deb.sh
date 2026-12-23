#!/usr/bin/env bash
# Tests the Debian packaging (hub/packaging/linux/, hub/scripts/build-deb.sh, build-linux.sh).
#
# Usage: deb.sh                  static checks; no docker needed
#        deb.sh --live <deb>     also installs <deb> (amd64 or arm64; emulated when it differs from the host) in a
#                                throwaway Debian container booted with systemd: a first install
#                                with no network (no config, service skipped), manual init and
#                                start, purge, a normal install (detected LAN address), invite,
#                                ownership, reinstall, remove (data kept) and purge (all gone).
#                                Nothing is published; the container and its image are removed.
#        deb.sh --live-host <deb>
#                                the same on this machine (as root, systemd running, no trackex-hub
#                                installed), for an architecture docker cannot boot systemd for
#                                (amd64 under emulation): a loopback-only config is seeded before the
#                                install, so nothing listens beyond 127.0.0.1 and init is not run
#                                (the container run covers init); then install, invite, reinstall,
#                                remove and purge.
set -euo pipefail

hub_dir="$(cd "$(dirname "$0")/../.." && pwd)"
pkg="$hub_dir/packaging/linux"
unit="$pkg/trackex-hub.service"
bad=0
fail() { echo "not ok - $*" >&2; bad=1; }
pass() { echo "ok - $*"; }

# 1. Every shell script parses (and passes shellcheck when it is installed).
for f in "$pkg/trackex-hub.sh" "$pkg/debian/postinst" "$pkg/debian/prerm" "$pkg/debian/postrm"; do
  sh -n "$f" || fail "sh -n $f"
  [ -x "$f" ] || fail "$f is not executable"
done
for f in "$hub_dir/scripts/build-deb.sh" "$hub_dir/scripts/build-linux.sh" "$0"; do
  bash -n "$f" || fail "bash -n $f"
  [ -x "$f" ] || fail "$f is not executable"
done
if command -v shellcheck >/dev/null; then
  shellcheck -s sh "$pkg/trackex-hub.sh" "$pkg/debian/postinst" "$pkg/debian/prerm" "$pkg/debian/postrm" \
    || fail "shellcheck (maintainer scripts)"
  shellcheck "$hub_dir/scripts/build-deb.sh" "$hub_dir/scripts/build-linux.sh" || fail "shellcheck (build scripts)"
  shellcheck -e SC2015,SC2016 "$0" || fail "shellcheck deb.sh"
fi
pass "scripts parse"

# 2. The unit: VPS-grade hardening, its own user, the packaged paths, skipped without a config.
required=(
  "UMask=0077" "CapabilityBoundingSet=" "NoNewPrivileges=true" "PrivateDevices=true"
  "PrivateTmp=true" "ProtectControlGroups=true" "ProtectHome=true" "ProtectKernelModules=true"
  "ProtectKernelTunables=true" "ProtectSystem=strict" "RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6"
  "RestrictSUIDSGID=true" "SystemCallArchitectures=native" "StateDirectoryMode=0700"
  "Restart=always" "User=trackex-hub" "Group=trackex-hub" "StateDirectory=trackex-hub"
  "ReadWritePaths=/var/lib/trackex-hub" "ConditionPathExists=/etc/trackex-hub/config.toml"
  "ExecStart=/usr/lib/trackex-hub/trackex-hub --config /etc/trackex-hub/config.toml serve"
  "WantedBy=multi-user.target"
)
for line in "${required[@]}"; do
  grep -qxF "$line" "$unit" || fail "unit missing: $line"
done
! grep -q '^ExecStartPre=' "$unit" || fail "unit has ExecStartPre; serve migrates after it holds its listener"
grep -q 'DEFAULT_CONFIG: &str = "/etc/trackex-hub/config.toml"' "$hub_dir/src/cli.rs" || fail "cli.rs default config differs"
grep -q 'DEFAULT_DATABASE: &str = "/var/lib/trackex-hub/' "$hub_dir/src/config.rs" || fail "config.rs default database differs"
pass "unit hardened (${#required[@]} lines)"

# 3. Control template and maintainer scripts.
for field in "Package: trackex-hub" "Version: @VERSION@" "Architecture: @ARCH@" "Installed-Size: @SIZE@" \
  "Section: net" "Priority: optional"; do
  grep -qxF "$field" "$pkg/debian/control.in" || fail "control.in missing: $field"
done
grep -q '^Depends: .*adduser' "$pkg/debian/control.in" || fail "control.in does not depend on adduser"
grep -q '^Depends: .*init-system-helpers' "$pkg/debian/control.in" || fail "control.in does not depend on init-system-helpers"
grep -q '^Maintainer: .*<.*@.*>$' "$pkg/debian/control.in" || fail "control.in Maintainer has no address"
postinst="$pkg/debian/postinst" postrm="$pkg/debian/postrm"
grep -q 'adduser --system' "$postinst" || fail "postinst does not create a system user"
grep -q '"$bin" --config "$conf" init' "$postinst" || fail "postinst does not run init"
grep -q 'if \[ ! -e "$conf" \]' "$postinst" || fail "postinst may init over an existing config"
grep -q 'deb-systemd-helper enable' "$postinst" || fail "postinst does not enable the unit"
grep -q 'deb-systemd-invoke "$action"' "$postinst" || fail "postinst does not start or restart the unit"
grep -q 'deb-systemd-invoke stop' "$pkg/debian/prerm" || fail "prerm does not stop the unit"
# purge deletes config, data and user; remove deletes nothing.
purge_block="$(awk '/^if \[ "\$1" = purge \]/,/^fi$/' "$postrm")"
for want in "rm -rf /etc/trackex-hub /var/lib/trackex-hub" "deluser --system" "deb-systemd-helper purge"; do
  # No pipe: grep -q closing it early makes printf fail under pipefail.
  [[ "$purge_block" == *"$want"* ]] || fail "postrm purge lacks: $want"
done
[ "$(grep -c 'rm -rf' "$postrm")" -eq 1 ] || fail "postrm deletes outside purge"
pass "control and maintainer scripts"

# 4. The /usr/bin wrapper: root runs everything but init as the service user.
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
printf '#!/bin/sh\necho "real $*"\n' > "$tmp/real"
printf '#!/bin/sh\necho 0\n' > "$tmp/bin/id"
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/getent"
printf '#!/bin/sh\necho "runuser $1 $2 $3"; shift 3; exec "$@"\n' > "$tmp/bin/runuser"
chmod +x "$tmp/real" "$tmp/bin/"*
sed "s|^real=.*|real=$tmp/real|" "$pkg/trackex-hub.sh" > "$tmp/wrapper"
out="$(PATH="$tmp/bin:$PATH" sh "$tmp/wrapper" invite --qr)"
[ "$out" = "$(printf 'runuser -u trackex-hub --\nreal invite --qr')" ] || fail "root invite not run as trackex-hub: $out"
out="$(PATH="$tmp/bin:$PATH" sh "$tmp/wrapper" --config /etc/trackex-hub/config.toml init --advertise-host hub.lan)"
[ "$out" = "real --config /etc/trackex-hub/config.toml init --advertise-host hub.lan" ] || fail "root init not run as root: $out"
# From cron, whose PATH is /usr/bin:/bin, runuser is still found in /usr/sbin (F-113).
mkdir "$tmp/cron" "$tmp/sbin"
cp "$tmp/bin/id" "$tmp/bin/getent" "$tmp/cron/"
cp "$tmp/bin/runuser" "$tmp/sbin/"
sed "s|/usr/sbin|$tmp/sbin|" "$tmp/wrapper" > "$tmp/wrapper-cron"
out="$(PATH="$tmp/cron" /bin/sh "$tmp/wrapper-cron" status)" || true
[ "$out" = "$(printf 'runuser -u trackex-hub --\nreal status')" ] || fail "root status under cron's PATH: $out"
# A root init under a strict umask still writes a config the service user can read (P3), and a
# command run as the service user keeps the caller's directory for relative paths (P4).
printf '#!/bin/sh\necho "real $* $(umask) $(pwd)"\n' > "$tmp/real"
mkdir "$tmp/cwd"
out="$(cd "$tmp/cwd" && umask 077 && PATH="$tmp/bin:$PATH" sh "$tmp/wrapper" init --advertise-host hub.lan)"
[ "$out" = "real init --advertise-host hub.lan 0022 $tmp/cwd" ] || fail "root init keeps a strict umask: $out"
out="$(cd "$tmp/cwd" && PATH="$tmp/bin:$PATH" sh "$tmp/wrapper" backup --out backups)"
[ "$out" = "$(printf 'runuser -u trackex-hub --\nreal backup --out backups %s %s' "$(umask)" "$tmp/cwd")" ] \
  || fail "root backup does not resolve relative paths against the caller's directory: $out"
printf '#!/bin/sh\necho 1000\n' > "$tmp/bin/id"
out="$(PATH="$tmp/bin:$PATH" sh "$tmp/wrapper" status)"
[ "$out" = "real status $(umask) $PWD" ] || fail "non-root status changed user: $out"
pass "wrapper runs commands as the service user"

# 5. Argument checks happen before any docker or build step.
for script in build-linux.sh build-deb.sh; do
  set +e
  err="$(CLEAN_DEV_BUILDS="$tmp/builds" "$hub_dir/scripts/$script" sparc 2>&1)"
  code=$?
  set -e
  [ "$code" -eq 2 ] && [[ "$err" == *"unknown architecture 'sparc'"* ]] || fail "$script sparc: exit $code: $err"
done
set +e
err="$(CLEAN_DEV_BUILDS="$tmp/builds" "$hub_dir/scripts/build-deb.sh" arm64 --binary 2>&1)"; code=$?
set -e
[ "$code" -eq 2 ] || fail "build-deb.sh --binary without a path: exit $code: $err"
grep -q 'aarch64-unknown-linux-musl' "$hub_dir/scripts/build-linux.sh" || fail "build-linux.sh has no arm64 target"
for img in "$(grep -o 'rust-musl-cross:[a-z0-9_-]*@sha256:[0-9a-f]*' "$hub_dir/scripts/build-linux.sh")" \
  "$(grep -o 'debian:[a-z0-9.-]*@sha256:[0-9a-f]*' "$hub_dir/scripts/build-deb.sh")"; do
  while read -r ref; do
    [[ "$ref" =~ @sha256:[0-9a-f]{64}$ ]] || fail "image not pinned by digest: $ref"
  done <<< "$img"
done
[ "$(grep -co 'rust-musl-cross:[a-z0-9_-]*@sha256:[0-9a-f]\{64\}' "$hub_dir/scripts/build-linux.sh")" -eq 2 ] \
  || fail "build-linux.sh does not pin both cross images"
grep -qE 'debian:[a-z0-9.-]+@sha256:[0-9a-f]{64}' "$hub_dir/scripts/build-deb.sh" || fail "build-deb.sh image not pinned"
pass "build scripts check their arguments and pin their images"

[ "$bad" -eq 0 ] || exit 1
mode="${1:-}"
case "$mode" in --live|--live-host) ;; *) exit 0 ;; esac

# ---- live: install, run and purge on a systemd Debian or Ubuntu system ---------------------------
deb="${2:?$mode needs the .deb path}"
[ -f "$deb" ] || { echo "not ok - no package at $deb" >&2; exit 1; }

wait_active() {
  for _ in $(seq 1 30); do
    cx systemctl is-active --quiet trackex-hub && return 0
    sleep 1
  done
  cx systemctl status trackex-hub --no-pager >&2 || true
  return 1
}
wait_running() {
  for _ in $(seq 1 30); do
    grep -q '"running":true' < <(cx trackex-hub status 2>/dev/null) && return 0
    sleep 1
  done
  return 1
}

if [ "$mode" = --live-host ]; then
  [ "$(id -u)" -eq 0 ] || { echo "not ok - --live-host runs as root" >&2; exit 1; }
  [ "$(systemctl is-system-running 2>/dev/null || true)" != offline ] || { echo "not ok - systemd is not running" >&2; exit 1; }
  if dpkg -s trackex-hub >/dev/null 2>&1 || [ -e /etc/trackex-hub ] || [ -e /var/lib/trackex-hub ]; then
    echo "not ok - trackex-hub is already here; --live-host never touches an existing install" >&2; exit 1
  fi
  cx() { "$@"; }
  pkgfile="$tmp/trackex-hub.deb"
  cp "$deb" "$pkgfile"
  chmod 0644 "$pkgfile"
  chmod 0755 "$tmp"
  host_port=18443
  install -d -m 0755 /etc/trackex-hub
  printf 'bind = "127.0.0.1:%s"\ndatabase = "/var/lib/trackex-hub/trackex.sqlite"\n' "$host_port" \
    > /etc/trackex-hub/config.toml
  chmod 0644 /etc/trackex-hub/config.toml
  cleanup_host() {
    dpkg -P trackex-hub >/dev/null 2>&1 || true
    rm -rf /etc/trackex-hub /var/lib/trackex-hub "$tmp"
  }
  trap cleanup_host EXIT
  want_url="https://127\.0\.0\.1:$host_port"
  want_lan='"lan":false'
  want_bind="bind = \"127\\.0\\.0\\.1:$host_port\""
else
  docker info >/dev/null 2>&1 || { echo "not ok - docker is not running (start colima)" >&2; exit 1; }
  # The container's architecture follows the package. systemd does not boot under emulation on
  # colima, so a foreign architecture is tested with --live-host on a native machine instead.
  case "$deb" in
    *_amd64.deb) platform=linux/amd64 ;;
    *_arm64.deb) platform=linux/arm64 ;;
    *) echo "not ok - cannot tell the architecture of $deb" >&2; exit 1 ;;
  esac
  base="$(grep -oE 'debian:[a-z0-9.-]+@sha256:[0-9a-f]{64}' "$hub_dir/scripts/build-deb.sh")"
  image="trackex-hub-deb-test:$$"
  name="trackex-hub-deb-test-$$"
  cleanup_live() {
    docker rm -f -v "$name" >/dev/null 2>&1 || true
    docker rmi -f "$image" >/dev/null 2>&1 || true
    rm -rf "$tmp"
  }
  trap cleanup_live EXIT

  # The Debian image's policy-rc.d forbids service starts; a real host has none, so it is removed.
  printf 'FROM %s\nRUN apt-get update && apt-get install -y --no-install-recommends systemd systemd-sysv adduser \\\n && rm -rf /var/lib/apt/lists/* /usr/sbin/policy-rc.d\nCMD ["/sbin/init"]\n' "$base" \
    | docker build -q --platform "$platform" -t "$image" - >/dev/null
  docker run -d --platform "$platform" --name "$name" --privileged --cgroupns=private --tmpfs /run --tmpfs /run/lock "$image" >/dev/null
  cx() { docker exec "$name" "$@"; }
  for _ in $(seq 1 60); do
    state="$(cx systemctl is-system-running 2>/dev/null || true)"
    case "$state" in running|degraded) break ;; esac
    sleep 1
  done
  case "$state" in running|degraded) ;; *) echo "not ok - systemd did not come up: $state" >&2; exit 1 ;; esac
  pkgfile=/root/trackex-hub.deb
  docker cp "$deb" "$name:$pkgfile"
  want_url='https://(10|172|192)\.[0-9.]+:8443'
  want_lan='"lan":true'
  # init binds the detected LAN address itself, not every interface.
  want_bind='bind = "(10|172|192)\.[0-9.]+:8443"'

  # A: no network, so init cannot find a LAN address: the install still succeeds, nothing starts.
  network="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}' "$name")"
  docker network disconnect "$network" "$name"
  out="$(cx dpkg -i "$pkgfile" 2>&1)" || { echo "$out" >&2; fail "offline install failed"; }
  [[ "$out" == *"no config written"* ]] || fail "offline install did not explain the missing config"
  cx test ! -e /etc/trackex-hub/config.toml || fail "offline install wrote a config"
  cx systemctl is-enabled --quiet trackex-hub || fail "unit not enabled after install"
  ! cx systemctl is-active --quiet trackex-hub || fail "unit active without a config"
  # The fix the message gives: init with an explicit host, then start.
  cx trackex-hub init --advertise-host hub.lan >/dev/null || fail "manual init failed"
  cx systemctl start trackex-hub
  wait_active || fail "unit not active after manual init"
  wait_running || fail "hub not listening after manual init"
  grep -q '"hub_url":"https://hub.lan:8443"' < <(cx trackex-hub status) || fail "status hub_url is not the advertised host"
  cx dpkg -P trackex-hub >/dev/null 2>&1 || fail "purge after manual init failed"
  docker network connect "$network" "$name"
  pass "offline install: service skipped, manual init and start work"
fi

# B: install: config from the detected LAN address (or the seeded loopback one), started.
cx dpkg -i "$pkgfile" >/dev/null 2>&1 || fail "install failed"
wait_active || fail "unit not active after install"
wait_running || fail "hub not listening after install"
status="$(cx trackex-hub status)"
[[ "$status" == *"$want_lan"* ]] || fail "status lan flag: $status"
[[ "$status" =~ \"hub_url\":\"$want_url\" ]] || fail "unexpected hub_url: $status"
cx grep -qxE "$want_bind" /etc/trackex-hub/config.toml || fail "config does not bind $want_bind"
grep -q '"hub_url"' < <(cx trackex-hub invite) || fail "invite printed no invitation"
grep -q '^trackex-hub [0-9]' < <(cx trackex-hub --version) || fail "--version failed"
owners="$(cx sh -c 'find /var/lib/trackex-hub ! -user trackex-hub' )"
[ -z "$owners" ] || fail "files in /var/lib/trackex-hub not owned by trackex-hub: $owners"
[ "$(cx stat -c '%a %U' /var/lib/trackex-hub)" = "700 trackex-hub" ] || fail "state dir not 0700 trackex-hub"
cx test -f /var/lib/trackex-hub/trackex-hub-cert.pem || fail "no certificate after serve"
pid="$(cx systemctl show -p MainPID --value trackex-hub)"
[ "$(cx stat -c %U "/proc/$pid")" = "trackex-hub" ] || fail "serve not running as trackex-hub"
pass "install: started as trackex-hub, invite works"

# C: reinstall (the upgrade path): config kept, service restarted.
before="$(cx sha256sum /etc/trackex-hub/config.toml)"
pid_before="$(cx systemctl show -p MainPID --value trackex-hub)"
cx dpkg -i "$pkgfile" >/dev/null 2>&1 || fail "reinstall failed"
wait_active || fail "unit not active after reinstall"
[ "$(cx sha256sum /etc/trackex-hub/config.toml)" = "$before" ] || fail "reinstall changed the config"
[ "$(cx systemctl show -p MainPID --value trackex-hub)" != "$pid_before" ] || fail "reinstall did not restart the hub"
pass "reinstall keeps the config and restarts"

# D: remove keeps config and data; purge removes everything.
cx dpkg -r trackex-hub >/dev/null 2>&1 || fail "remove failed"
! cx systemctl is-active --quiet trackex-hub || fail "unit still active after remove"
cx test -f /etc/trackex-hub/config.toml || fail "remove deleted the config"
cx test -f /var/lib/trackex-hub/trackex.sqlite || fail "remove deleted the database"
cx dpkg -P trackex-hub >/dev/null 2>&1 || fail "purge failed"
for path in /etc/trackex-hub /var/lib/trackex-hub /usr/lib/trackex-hub /usr/bin/trackex-hub \
  /usr/lib/systemd/system/trackex-hub.service /etc/systemd/system/multi-user.target.wants/trackex-hub.service; do
  cx test ! -e "$path" || fail "purge left $path"
done
! cx getent passwd trackex-hub >/dev/null || fail "purge left the trackex-hub user"
! cx getent group trackex-hub >/dev/null || fail "purge left the trackex-hub group"
! cx sh -c 'dpkg -l trackex-hub 2>/dev/null | grep -q "^[ir]"' || fail "dpkg still lists trackex-hub"
pass "remove keeps data; purge leaves nothing"

[ "$bad" -eq 0 ] || exit 1
echo "ok - live Debian install, start, invite, reinstall and purge"
