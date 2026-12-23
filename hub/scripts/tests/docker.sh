#!/usr/bin/env bash
# Tests the Docker packaging (hub/Dockerfile, hub/compose.yaml, hub/.dockerignore and
# hub/packaging/linux/docker-entrypoint.sh).
#
# Usage: docker.sh          static checks and the entrypoint against a stub binary; the compose
#                           checks need the docker CLI with its compose plugin, not a daemon. Without
#                           them they do not run and the script exits 77 when all else passed, so a
#                           caller can tell that from a pass
#        docker.sh --live   also builds the image, starts it with compose published on 127.0.0.1
#                           only, checks health, status, invite, the published address and a
#                           connection from the host to the published port, checks
#                           that a public publish address is refused, then removes the project,
#                           its volume and its image
set -euo pipefail

hub_dir="$(cd "$(dirname "$0")/../.." && pwd)"
entry="$hub_dir/packaging/linux/docker-entrypoint.sh"
bad=0
fail() { echo "not ok - $*" >&2; bad=1; }
pass() { echo "ok - $*"; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# 1. Dockerfile: pinned bases, unprivileged user, entrypoint copied in; .dockerignore allow-list.
dockerfile="$hub_dir/Dockerfile"
while read -r ref; do
  [[ "$ref" =~ @sha256:[0-9a-f]{64}$ ]] || fail "base image not pinned by digest: $ref"
done < <(awk '/^FROM /{print $2}' "$dockerfile")
[ "$(grep -c '^FROM ' "$dockerfile")" -eq 2 ] || fail "Dockerfile is not a two-stage build"
grep -qx 'USER trackex' "$dockerfile" || fail "Dockerfile does not switch to the trackex user"
grep -q '^ENTRYPOINT \["/usr/local/bin/docker-entrypoint.sh"\]' "$dockerfile" || fail "Dockerfile entrypoint"
grep -qx 'COPY rust-toolchain.toml ./' "$dockerfile" && grep -qx '!rust-toolchain.toml' "$hub_dir/.dockerignore" \
  || fail "Dockerfile does not build with the release toolchain"
grep -q 'cargo build --locked --release' "$dockerfile" || fail "Dockerfile does not build --locked --release"
! grep -qE '^(ADD|RUN .*(curl|wget) )' "$dockerfile" || fail "Dockerfile fetches remote content"
[ "$(head -n 2 "$hub_dir/.dockerignore" | tail -n 1)" = "*" ] || fail ".dockerignore does not start by excluding everything"
grep -qx '!packaging/linux/docker-entrypoint.sh' "$hub_dir/.dockerignore" || fail ".dockerignore drops the entrypoint"
[ -x "$entry" ] || fail "entrypoint is not executable"
sh -n "$entry" || fail "entrypoint does not parse"
if command -v shellcheck >/dev/null; then
  shellcheck -s sh "$entry" || fail "shellcheck entrypoint"
  shellcheck -e SC2015 "$0" || fail "shellcheck docker.sh"
fi
pass "Dockerfile and .dockerignore"

# 2. Entrypoint against a stub hub: private publish address only, init once, pass-through.
stub="$tmp/hub"
cat > "$stub" <<'EOF'
#!/bin/sh
echo "$*" >> "$STUB_LOG"
# init as the hub writes it (`--config <file> init --port <port> --advertise-host <host>`): it
# binds a loopback advertised host itself (in a container, the container's own loopback) and
# all interfaces of the family for an address the container does not hold.
case "$*" in *" init "*)
  host="$7"
  case "$host" in
    127.*) bind="$host:$5" ;;
    ::1 | 0:0:0:0:0:0:0:1) bind="[$host]:$5" ;;
    *:*) bind="[::]:$5" ;;
    *) bind="0.0.0.0:$5" ;;
  esac
  printf 'bind = "%s"\nlan = true\nadvertise_host = "%s"\n' "$bind" "$host" > "$2" ;;
esac
EOF
chmod +x "$stub"
run_entry() { # <publish> [args...]; prints the exit code; the stub log is $tmp/log, stderr $tmp/err
  local publish="$1"; shift
  rm -f "$tmp/log"
  set +e
  env -i PATH="$PATH" STUB_LOG="$tmp/log" TRACKEX_HUB_BIN="$stub" TRACKEX_HUB_CONFIG="$tmp/config.toml" \
    ${publish:+TRACKEX_PUBLISH_ADDRESS="$publish"} ${ADVERTISE:+TRACKEX_ADVERTISE_HOST="$ADVERTISE"} \
    ${PORT:+TRACKEX_PORT="$PORT"} sh "$entry" "$@" 2>"$tmp/err"
  echo $?
  set -e
}
for refused in "" 0.0.0.0 :: 8.8.8.8 172.32.0.1 172.15.255.255 192.169.0.1 100.128.0.1 11.0.0.1 \
  256.1.1.1 10.0.0 10.0.0.1.2 10.a.0.1 2001:db8::1 '[2001:db8::1]' fe80::1 '[fe80::1]' ::ffff:10.0.0.1 \
  fd00::1::2 fd00:::1 fd00:12345::1 fd:0:0:0:0:0:0:0:1 1:2:3:4:5:6:7:8:9 '[fd00::1' 'fd00::1]' ff02::1 hub.lan; do
  rm -f "$tmp/config.toml"
  code="$(run_entry "$refused" serve)"
  [ "$code" = 64 ] && [ ! -e "$tmp/log" ] || fail "publish address '$refused' accepted (exit $code)"
done
for allowed in 192.168.1.20 10.1.2.3 172.16.0.1 172.31.255.255 100.64.0.1 127.0.0.1 127.1.2.3 \
  ::1 '[::1]' fd12:3456::1 '[fd12:3456::1]' FD00::20 fc00::1 fd7a:115c:a1e0::1 fd00:0:0:0:0:0:0:1; do
  rm -f "$tmp/config.toml"
  code="$(run_entry "$allowed" serve)"
  [ "$code" = 0 ] || { fail "publish address $allowed refused (exit $code)"; continue; }
  # init gets the address without brackets (the hub takes a bare IPv6 literal).
  host="${allowed#[}"; host="${host%]}"
  want="$(printf -- '--config %s.init init --port 8443 --advertise-host %s\n--config %s serve' \
    "$tmp/config.toml" "$host" "$tmp/config.toml")"
  [ "$(cat "$tmp/log")" = "$want" ] || fail "publish $allowed: unexpected calls: $(cat "$tmp/log")"
  # The published port reaches the container's network address, so it listens on all of them.
  case "$host" in *:*) any="[::]:8443" ;; *) any="0.0.0.0:8443" ;; esac
  grep -qxF "bind = \"$any\"" "$tmp/config.toml" \
    || fail "publish $allowed: hub not listening on all interfaces: $(grep '^bind' "$tmp/config.toml")"
  grep -qxF "advertise_host = \"$host\"" "$tmp/config.toml" || fail "publish $allowed: advertise_host changed"
done
rm -f "$tmp/config.toml"
code="$(ADVERTISE=hub.lan PORT=9443 run_entry 192.168.1.20)"
[ "$code" = 0 ] && [ "$(head -n 1 "$tmp/log")" = "--config $tmp/config.toml.init init --port 9443 --advertise-host hub.lan" ] \
  || fail "advertise host or port not passed to init: $(cat "$tmp/log")"
[ "$(tail -n 1 "$tmp/log")" = "--config $tmp/config.toml serve" ] || fail "no arguments did not mean serve"
code="$(run_entry 192.168.1.20 serve)"
[ "$(cat "$tmp/log")" = "--config $tmp/config.toml serve" ] || fail "init ran over an existing config"
# F-242: the settings are written once. A later TRACKEX_PORT that differs is refused, since the
# published port would reach nothing; another advertised host is only warned about.
code="$(ADVERTISE=hub.lan PORT=9443 run_entry 192.168.1.20 serve)"
[ "$code" = 0 ] && [ ! -s "$tmp/err" ] || fail "unchanged settings (exit $code): $(cat "$tmp/err")"
code="$(ADVERTISE=hub.lan PORT=8443 run_entry 192.168.1.20 serve)"
[ "$code" = 64 ] && [ ! -e "$tmp/log" ] && grep -q 8443 "$tmp/err" && grep -q 9443 "$tmp/err" \
  || fail "changed TRACKEX_PORT (exit $code): $(cat "$tmp/err")"
code="$(ADVERTISE=other.lan PORT=9443 run_entry 192.168.1.20 serve)"
[ "$code" = 0 ] && grep -q 'warning: .*hub\.lan.*other\.lan' "$tmp/err" \
  || fail "changed TRACKEX_ADVERTISE_HOST (exit $code): $(cat "$tmp/err")"
code="$(PORT=84x3 run_entry 192.168.1.20 serve)"
[ "$code" = 64 ] || fail "bad TRACKEX_PORT accepted"
# HUB-01: a volume whose config binds loopback (an older image, or an interrupted first start
# under one) is rewritten to all interfaces on its own port, without init; another bind is kept.
for pair in '127.0.0.1:8443 0.0.0.0:8443' '[::1]:9443 [::]:9443' '0.0.0.0:8443 0.0.0.0:8443'; do
  read -r from to <<< "$pair"
  printf 'bind = "%s"\nlan = true\nadvertise_host = "127.0.0.1"\n' "$from" > "$tmp/config.toml"
  chmod 600 "$tmp/config.toml"
  code="$(run_entry 127.0.0.1 serve)"
  [ "$code" = 0 ] && [ "$(cat "$tmp/log")" = "--config $tmp/config.toml serve" ] \
    || fail "existing config $from: unexpected calls: $(cat "$tmp/log")"
  grep -qxF "bind = \"$to\"" "$tmp/config.toml" || fail "existing bind $from not rewritten to $to"
  [ "$(stat -c %a "$tmp/config.toml" 2>/dev/null || stat -f %Lp "$tmp/config.toml")" = 600 ] \
    || fail "existing config $from lost its mode"
done
# Issue #271: a hand-edited config is read as TOML, not as the line init writes: spacing, a
# quoted key, a literal string and comments still find the top-level bind, a commented-out bind
# or one inside a table is never taken, and the rest of the file is kept.
hand_edited() { # <case>
  case "$1" in
    spaced) printf '# edited by hand\nlan = true\n  bind\t=\t"127.0.0.1:8443"   # loopback\n[extra]\nbind = "127.0.0.1:1"\n' ;;
    literal) printf "'bind' = '[::1]:9443'\nlan = true\n" ;;
    quoted) printf '"bind"="127.0.0.2:8443"#x\nlan = true\n' ;;
    commented) printf '# bind = "127.0.0.1:8443"\nbind = "0.0.0.0:8443"\nlan = true\n' ;;
  esac
}
for pair in 'spaced 0.0.0.0:8443' 'literal [::]:9443' 'quoted 0.0.0.0:8443' 'commented 0.0.0.0:8443'; do
  read -r case to <<< "$pair"
  hand_edited "$case" > "$tmp/config.toml"
  code="$(run_entry 127.0.0.1 serve)"
  [ "$code" = 0 ] && [ "$(cat "$tmp/log")" = "--config $tmp/config.toml serve" ] \
    || fail "hand-edited config ($case): unexpected calls: $(cat "$tmp/log")"
  [ "$(sed -n 's/^bind = "\([^"]*\)"\( *#.*\)\{0,1\}$/\1/p' "$tmp/config.toml" | head -n 1)" = "$to" ] \
    || fail "hand-edited config ($case): bind not rewritten to $to: $(cat "$tmp/config.toml")"
  hand_edited "$case" | grep -vE '^ *[\"'"'"']?bind' | diff - <(grep -vE '^ *[\"'"'"']?bind' "$tmp/config.toml") >/dev/null \
    || fail "hand-edited config ($case): other lines changed: $(cat "$tmp/config.toml")"
done
grep -qxF 'bind = "127.0.0.1:1"' <(hand_edited spaced) && { hand_edited spaced > "$tmp/config.toml"; run_entry 127.0.0.1 serve >/dev/null; } \
  && grep -qxF 'bind = "127.0.0.1:1"' "$tmp/config.toml" || fail "hand-edited config: a table's bind was rewritten"
# An interrupted first start leaves only the staged config; the next start runs init again.
rm -f "$tmp/config.toml"
printf 'bind = "127.0.0.1:8443"\n' > "$tmp/config.toml.init"
code="$(run_entry 127.0.0.1 serve)"
[ "$code" = 0 ] && grep -qxF 'bind = "0.0.0.0:8443"' "$tmp/config.toml" && [ ! -e "$tmp/config.toml.init" ] \
  || fail "interrupted first start: $(cat "$tmp/log")"
code="$(run_entry "" invite --qr)"
[ "$code" = 0 ] && [ "$(cat "$tmp/log")" = "--config $tmp/config.toml invite --qr" ] || fail "invite not passed through"
pass "entrypoint refuses public publish addresses (IPv4 and IPv6), inits once, passes commands through"

# 3. compose.yaml: the publish address is required and is the only host address used. What keeps the
# hub off the internet is checked in the text too, so a computer without docker still notices.
compose_file="$hub_dir/compose.yaml"
grep -qxF -f - "$compose_file" <<'EOF' || fail "compose.yaml does not publish on TRACKEX_PUBLISH_ADDRESS only"
      - ${TRACKEX_PUBLISH_ADDRESS:?set TRACKEX_PUBLISH_ADDRESS to this host's private LAN address}:${TRACKEX_PORT:-8443}:${TRACKEX_PORT:-8443}
EOF
ports="$(awk '/^    ports:/{p=1; next} /^    [a-z_]+:/{p=0} p && /^ *- /{n++} END{print n+0}' "$compose_file")"
[ "$ports" = 1 ] || fail "compose.yaml publishes $ports ports"
grep -qxF '    read_only: true' "$compose_file" || fail "compose.yaml: root file system writable"
grep -qxF '      - no-new-privileges:true' "$compose_file" || fail "compose.yaml: no-new-privileges missing"
[ "$(awk '/^    cap_drop:/{getline; print $2}' "$compose_file")" = ALL ] || fail "compose.yaml: capabilities not dropped"
! grep -qE '^ *(network_mode|privileged|cap_add):' "$compose_file" || fail "compose.yaml: host network, privileged or added capabilities"
pass "compose.yaml publishes one port on the given address and stays locked down"

result=0
if command -v docker >/dev/null && docker compose version >/dev/null 2>&1; then
  compose=(docker compose -f "$hub_dir/compose.yaml" --project-directory "$hub_dir")
  if env -u TRACKEX_PUBLISH_ADDRESS "${compose[@]}" config >/dev/null 2>"$tmp/err"; then
    fail "compose accepted a missing TRACKEX_PUBLISH_ADDRESS"
  else
    grep -q "TRACKEX_PUBLISH_ADDRESS" "$tmp/err" || fail "compose error does not name TRACKEX_PUBLISH_ADDRESS"
  fi
  TRACKEX_PUBLISH_ADDRESS=192.168.1.20 "${compose[@]}" config --format json > "$tmp/compose.json"
  python3 -I - "$tmp/compose.json" <<'EOF' || fail "compose config"
import json, sys
cfg = json.load(open(sys.argv[1]))
hub = cfg["services"]["hub"]
ports = hub["ports"]
problems = []
if len(ports) != 1:
    problems.append(f"{len(ports)} published ports")
for p in ports:
    if p.get("host_ip") != "192.168.1.20":
        problems.append(f"port published on {p.get('host_ip')!r}")
    if str(p.get("published")) != "8443" or int(p.get("target")) != 8443:
        problems.append(f"port mapping {p}")
if hub.get("read_only") is not True:
    problems.append("root file system writable")
if hub.get("cap_drop") != ["ALL"]:
    problems.append("capabilities not dropped")
if "no-new-privileges:true" not in hub.get("security_opt", []):
    problems.append("no-new-privileges missing")
if hub.get("network_mode") == "host" or hub.get("privileged"):
    problems.append("host network or privileged")
if hub["environment"].get("TRACKEX_PUBLISH_ADDRESS") != "192.168.1.20":
    problems.append("entrypoint does not get the publish address")
if not any(v.get("target") == "/var/lib/trackex-hub" for v in hub.get("volumes", [])):
    problems.append("no volume for /var/lib/trackex-hub")
for p in problems:
    print("not ok - compose: " + p, file=sys.stderr)
sys.exit(1 if problems else 0)
EOF
  TRACKEX_PUBLISH_ADDRESS='[fd00::20]' "${compose[@]}" config --format json > "$tmp/compose6.json"
  python3 -I -c 'import json, sys
p = json.load(open(sys.argv[1]))["services"]["hub"]["ports"]
sys.exit(0 if [x.get("host_ip") for x in p] == ["fd00::20"] else 1)' "$tmp/compose6.json" \
    || fail "compose does not publish on the IPv6 address [fd00::20] only"
  pass "compose publishes only on the private address it is given (IPv4 or IPv6)"
else
  echo "skip - compose config checks (no docker compose)"
  result=77
fi

[ "$bad" -eq 0 ] || exit 1
[ "${1:-}" = "--live" ] || exit "$result"

# ---- live: build, run on 127.0.0.1, check, tear down ---------------------------------------------
docker info >/dev/null 2>&1 || { echo "not ok - docker is not running (start colima)" >&2; exit 1; }
project="trackex-hub-test-$$"
port="$(( 20000 + $$ % 20000 ))"
export TRACKEX_PUBLISH_ADDRESS=127.0.0.1 TRACKEX_PORT="$port"
live=(docker compose -p "$project" -f "$hub_dir/compose.yaml" --project-directory "$hub_dir")
cleanup_live() {
  "${live[@]}" down -v --rmi local >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup_live EXIT

"${live[@]}" build -q hub
"${live[@]}" up -d hub >/dev/null
health=""
for _ in $(seq 1 60); do
  health="$(docker inspect -f '{{.State.Health.Status}}' "$("${live[@]}" ps -q hub)" 2>/dev/null || true)"
  [ "$health" = healthy ] && break
  sleep 2
done
[ "$health" = healthy ] || { "${live[@]}" logs hub >&2 || true; fail "container not healthy: $health"; }
status="$("${live[@]}" exec -T hub trackex-hub status)"
[[ "$status" == *'"lan":true'* && "$status" == *'"running":true'* ]] || fail "status: $status"
[[ "$status" == *"\"hub_url\":\"https://127.0.0.1:$port\""* ]] || fail "hub_url not the publish address: $status"
grep -q '"hub_url"' < <("${live[@]}" exec -T hub trackex-hub invite) || fail "invite printed no invitation"
[ "$("${live[@]}" exec -T hub id -u)" != 0 ] || fail "hub runs as root"
bindings="$(docker inspect -f '{{json .HostConfig.PortBindings}}' "$("${live[@]}" ps -q hub)")"
[[ "$bindings" == *"\"HostIp\":\"127.0.0.1\""* && "$bindings" != *'"HostIp":""'* && "$bindings" != *'0.0.0.0'* ]] \
  || fail "port not bound to 127.0.0.1 only: $bindings"
# From the host, through the published port: status and the healthcheck run inside the container,
# where the hub's own loopback answers even when the published port reaches nothing (HUB-01).
code="$(curl -sk --max-time 10 -o /dev/null -w '%{http_code}' "https://127.0.0.1:$port/healthz" || true)"
[ "$code" = 200 ] || fail "published port https://127.0.0.1:$port/healthz answered '$code' from the host"
pass "image runs healthy on 127.0.0.1:$port as a non-root user; status, invite and the published port work"

set +e
TRACKEX_PUBLISH_ADDRESS=0.0.0.0 "${live[@]}" run --rm --no-deps -T hub >/dev/null 2>"$tmp/err"
code=$?
set -e
[ "$code" = 64 ] && grep -q "not a private or loopback address" "$tmp/err" || fail "wildcard publish address started (exit $code)"
pass "a wildcard publish address is refused"

[ "$bad" -eq 0 ] || exit 1
echo "ok - live Docker build, run, invite and refusal"
