#!/usr/bin/env bash
# Tests hub/scripts/smoke.sh against a local trackex-hub: healthz/readyz pass; a closed port, a
# missing port and a wrong body fail; with --live, a stub `ssh` reports the listeners and addresses:
# a listener on the hub's address only passes, a wildcard listener or an answering second address fails.
set -euo pipefail

hub_dir="$(cd "$(dirname "$0")/../.." && pwd)"
script="$hub_dir/scripts/smoke.sh"
work="$(mktemp -d "${TMPDIR:-/tmp}/trackex-smoke-test.XXXXXX")"
pid=""
trap '[ -z "$pid" ] || kill "$pid" 2>/dev/null; rm -rf -- "$work"' EXIT
pass=0
ok() { echo "ok - $1"; pass=$((pass + 1)); }
die() { echo "not ok - $1" >&2; exit 1; }
expect_fail() {
  local name="$1"; shift
  if out="$("$@" 2>&1)"; then die "$name passed: $out"; fi
  echo "$out" | grep -q 'smoke: FAIL' || die "$name: no FAIL line: $out"
  ok "$name fails ($(echo "$out" | tail -n 1))"
}

port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
printf 'bind = "127.0.0.1:%s"\ndatabase = "%s"\n' "$port" "$work/hub.sqlite" > "$work/hub.toml"
cargo build -q --manifest-path "$hub_dir/Cargo.toml" --bin trackex-hub
bin="$(cargo metadata -q --format-version 1 --manifest-path "$hub_dir/Cargo.toml" --no-deps \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')/debug/trackex-hub"
"$bin" --config "$work/hub.toml" serve 2>"$work/serve.log" &
pid=$!
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$port/healthz" && break; sleep 0.1; done
url="http://127.0.0.1:$port"

"$script" "$url" >/dev/null || die "healthy hub failed"
ok "healthy hub passes"
expect_fail "closed port" "$script" "http://127.0.0.1:1"
expect_fail "missing port" "$script" "http://127.0.0.1"
expect_fail "wrong body" "$script" "$url/nope"

mkdir -p "$work/bin"
write_stub() { # ss output line, hostname -I output
  cat > "$work/bin/ssh" <<STUB
#!/usr/bin/env bash
case "\$*" in
  *"ss -Hltn"*) printf '%s\n' "$1" ;;
  *"hostname -I"*) echo "$2" ;;
  *) exit 99 ;;
esac
STUB
  chmod +x "$work/bin/ssh"
}
write_stub "LISTEN 0 1024 127.0.0.1:$port 0.0.0.0:*" "127.0.0.1 192.0.2.7"
PATH="$work/bin:$PATH" "$script" "$url" --live >/dev/null || die "--live with WireGuard-only listener failed"
ok "--live passes when only the hub address listens and no other address answers"
write_stub "LISTEN 0 1024 0.0.0.0:$port 0.0.0.0:*" "127.0.0.1"
expect_fail "--live wildcard listener" env PATH="$work/bin:$PATH" "$script" "$url" --live
write_stub "" "127.0.0.1"
expect_fail "--live nothing listening" env PATH="$work/bin:$PATH" "$script" "$url" --live
# localhost resolves to the same socket: an "other address" that answers.
write_stub "LISTEN 0 1024 127.0.0.1:$port 0.0.0.0:*" "127.0.0.1 localhost"
expect_fail "--live port answers on another address" env PATH="$work/bin:$PATH" "$script" "$url" --live

kill "$pid"; wait "$pid" 2>/dev/null || true; pid=""
expect_fail "stopped hub" "$script" "$url"

# An IPv6 WireGuard address: the URL host is bracketed, `ss` and `hostname -I` print it bare.
if python3 -c 'import socket; socket.socket(socket.AF_INET6).bind(("::1",0))' 2>/dev/null; then
  port6="$(python3 -c 'import socket; s=socket.socket(socket.AF_INET6); s.bind(("::1",0)); print(s.getsockname()[1])')"
  printf 'bind = "[::1]:%s"\ndatabase = "%s"\n' "$port6" "$work/hub.sqlite" > "$work/hub6.toml"
  "$bin" --config "$work/hub6.toml" serve 2>"$work/serve6.log" &
  pid=$!
  for _ in $(seq 1 50); do curl -s -o /dev/null "http://[::1]:$port6/healthz" && break; sleep 0.1; done
  write_stub "LISTEN 0 1024 [::1]:$port6 [::]:*" "::1"
  PATH="$work/bin:$PATH" "$script" "http://[::1]:$port6" --live >/dev/null || die "--live with an IPv6 address failed"
  ok "--live passes for an IPv6 hub address"
  write_stub "LISTEN 0 1024 [::]:$port6 [::]:*" "::1"
  expect_fail "--live IPv6 wildcard listener" env PATH="$work/bin:$PATH" "$script" "http://[::1]:$port6" --live
  kill "$pid"; wait "$pid" 2>/dev/null || true; pid=""
fi
echo "smoke tests: $pass passed"
