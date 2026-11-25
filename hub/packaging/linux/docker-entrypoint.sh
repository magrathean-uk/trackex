#!/bin/sh
# Entrypoint of the trackex hub image. Before `serve` it checks that TRACKEX_PUBLISH_ADDRESS (the
# host address compose publishes the port on) is loopback or private: with bridge networking the
# hub can see the Docker gateway as the peer, so its LAN filter cannot tell LAN from internet, and
# publishing on a private host address is what keeps it off the internet. On the first start it
# writes a LAN config into the volume (`init`), advertising TRACKEX_ADVERTISE_HOST or, when that
# is empty, the publish address. Every other command (invite, status, backup...) is passed through.
set -eu

bin="${TRACKEX_HUB_BIN:-/usr/bin/trackex-hub}"
config="${TRACKEX_HUB_CONFIG:-/var/lib/trackex-hub/config.toml}"
port="${TRACKEX_PORT:-8443}"

# Succeeds when $1 is a loopback or private IPv4 address (RFC 1918, 100.64/10, 127/8). IPv6 is
# refused: `init` writes an IPv4 wildcard listener, so an IPv6 hub_url would not reach the hub.
is_private() {
  old_ifs=$IFS
  IFS=.
  # shellcheck disable=SC2086 # split the dotted quad on purpose
  set -- $1
  IFS=$old_ifs
  [ $# -eq 4 ] || return 1
  for octet do
    case "$octet" in
      '' | *[!0-9]*) return 1 ;;
    esac
    [ ${#octet} -le 3 ] && [ "$octet" -le 255 ] || return 1
  done
  case "$1" in
    10 | 127) return 0 ;;
    172) [ "$2" -ge 16 ] && [ "$2" -le 31 ] ;;
    192) [ "$2" -eq 168 ] ;;
    100) [ "$2" -ge 64 ] && [ "$2" -le 127 ] ;;
    *) return 1 ;;
  esac
}

if [ "$#" -eq 0 ]; then
  set -- serve
fi

if [ "$1" = serve ]; then
  publish="${TRACKEX_PUBLISH_ADDRESS:-}"
  if [ -z "$publish" ]; then
    echo "trackex-hub: set TRACKEX_PUBLISH_ADDRESS to this host's private LAN address" >&2
    exit 64
  fi
  if ! is_private "$publish"; then
    echo "trackex-hub: TRACKEX_PUBLISH_ADDRESS $publish is not a private or loopback IPv4" \
      "address; publishing anywhere else could expose the hub beyond the LAN" >&2
    exit 64
  fi
  case "$port" in
    '' | *[!0-9]*) echo "trackex-hub: TRACKEX_PORT must be a port number" >&2; exit 64 ;;
  esac
  if [ ! -e "$config" ]; then
    "$bin" --config "$config" init --port "$port" \
      --advertise-host "${TRACKEX_ADVERTISE_HOST:-$publish}"
  fi
fi

exec "$bin" --config "$config" "$@"
