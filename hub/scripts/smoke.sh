#!/usr/bin/env bash
# Smoke test of a running hub.
#
#   smoke.sh <url>          GET <url>/healthz must answer 200 {"status":"ok"} and
#                           GET <url>/readyz 200 {"status":"ready"}
#   smoke.sh <url> --live   also: on the box (SSH host alias $TRACKEX_SMOKE_HOST, default `trackex-hub`) the
#                           port listens on the URL's host (the WireGuard address) and on no other
#                           address, and from here the port does not answer on any other address
#                           the box reports (`hostname -I`)
#
# Read-only: on the box it runs only `ss` and `hostname`. Exits non-zero on the first failure.
# TLS is not verified here (the certificate is self-signed and pinned by the app at pairing).
set -euo pipefail

usage() { echo "usage: smoke.sh <url> [--live]" >&2; exit 2; }
fail() { echo "smoke: FAIL: $*" >&2; exit 1; }
[ $# -ge 1 ] && [ $# -le 2 ] || usage
url="${1%/}"; live=0
if [ $# -eq 2 ]; then [ "$2" = "--live" ] || usage; live=1; fi

case "$url" in http://*|https://*) ;; *) usage ;; esac
authority="${url#*://}"; authority="${authority%%/*}"
host="${authority%:*}"; port="${authority##*:}"
[ "$host" != "$authority" ] && [ -n "$port" ] && [ -z "${port//[0-9]/}" ] || fail "URL needs an explicit port: $url"
host="${host#[}"; host="${host%]}" # an IPv6 literal is compared without its brackets

check() { # path, expected body
  local body code
  body="$(curl -ksS --max-time 5 -w '\n%{http_code}' "$url$1" 2>&1)" || fail "$1: no answer: $body"
  code="${body##*$'\n'}"; body="${body%$'\n'*}"
  [ "$code" = 200 ] || fail "$1: HTTP $code: $body"
  [ "$body" = "$2" ] || fail "$1: unexpected body: $body"
  echo "smoke: ok $1"
}
check /healthz '{"status":"ok"}'
check /readyz '{"status":"ready"}'
[ "$live" -eq 1 ] || exit 0

box="${TRACKEX_SMOKE_HOST:-trackex-hub}"
listeners="$(ssh -o BatchMode=yes "$box" "ss -Hltn 'sport = :$port'" | awk '{print $4}')" || fail "cannot list listeners on $box"
[ -n "$listeners" ] || fail "nothing listens on port $port on $box"
while read -r local; do
  addr="${local%:*}"; addr="${addr#[}"; addr="${addr%]}"; addr="${addr%%%*}"
  [ "$addr" = "$host" ] || fail "port $port also listens on $local on $box"
done <<< "$listeners"
echo "smoke: ok port $port listens only on $host on $box"

addresses="$(ssh -o BatchMode=yes "$box" "hostname -I")" || fail "cannot list addresses on $box"
for addr in $addresses; do
  [ "$addr" = "$host" ] && continue
  case "$addr" in *:*) target="[$addr]" ;; *) target="$addr" ;; esac
  if curl -ksS --max-time 3 -o /dev/null "${url%%://*}://$target:$port/healthz" 2>/dev/null; then
    fail "port $port answers on $addr"
  fi
done
echo "smoke: ok port $port does not answer on any other address of $box"
