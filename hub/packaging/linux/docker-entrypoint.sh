#!/bin/sh
# Entrypoint of the trackex hub image. Before `serve` it checks that TRACKEX_PUBLISH_ADDRESS (the
# host address compose publishes the port on) is loopback or private: with bridge networking the
# hub can see the Docker gateway as the peer, so its LAN filter cannot tell LAN from internet, and
# publishing on a private host address is what keeps it off the internet. IPv4 (RFC 1918,
# 100.64/10, 127/8) and IPv6 (unique local fc00::/7, ::1) are accepted, an IPv6 address with or
# without brackets. On the first start it writes a LAN config into the volume (`init`),
# advertising TRACKEX_ADVERTISE_HOST or, when that is empty, the publish address, and listening on
# all interfaces whatever that address is: 0.0.0.0, or [::] for an IPv6 one, which on Linux also
# takes the IPv4 connections Docker forwards; an existing config that binds loopback is rewritten
# the same way. Every other command (invite, status, backup...) is passed through.
set -eu

bin="${TRACKEX_HUB_BIN:-/usr/bin/trackex-hub}"
config="${TRACKEX_HUB_CONFIG:-/var/lib/trackex-hub/config.toml}"
port="${TRACKEX_PORT:-8443}"

# Succeeds when $1 is a loopback or private IPv4 address (RFC 1918, 100.64/10, 127/8).
is_private_v4() {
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

# Succeeds when $1 is ::1 or a unique local IPv6 address (fc00::/7). Only the shape is checked
# (hex groups, one "::" at most); the hub itself rejects anything malformed. Link-local is refused:
# it needs a zone and cannot be published.
is_private_v6() {
  case "$1" in
    '' | *[!0-9A-Fa-f:]* | *:::* | *::*::*) return 1 ;;
    ::1 | 0:0:0:0:0:0:0:1) return 0 ;;
    [Ff][CcDd][0-9A-Fa-f][0-9A-Fa-f]:*) ;;
    *) return 1 ;;
  esac
  old_ifs=$IFS
  IFS=:
  # shellcheck disable=SC2086 # split the groups on purpose
  set -- $1
  IFS=$old_ifs
  [ $# -le 8 ] || return 1
  for group do
    [ ${#group} -le 4 ] || return 1
  done
}

# The publish address without IPv6 brackets ("[fd00::20]" and "fd00::20" are the same address).
publish_host() {
  case "$1" in
    \[*\]) host=${1#\[}; printf '%s' "${host%\]}" ;;
    *) printf '%s' "$1" ;;
  esac
}

is_private() {
  case "$1" in
    *:*) is_private_v6 "$1" ;;
    *) is_private_v4 "$1" ;;
  esac
}

# The bind address in the config file $1.
bind_of() {
  sed -n 's/^bind = "\(.*\)"$/\1/p' "$1"
}

# Rewrites the bind of the config file $1 to all interfaces of its family on the same port: Docker
# forwards the published port to the container's network address, never to its loopback, so the
# hub always listens on all interfaces (0.0.0.0, or [::] for IPv6). init cannot tell: a loopback
# advertised host is the container's own loopback to it, and it would bind only that. The file is
# replaced in one rename and keeps its mode.
listen_all() {
  bind="$(bind_of "$1")"
  case "$bind" in
    \[*) any="[::]:${bind##*:}" ;;
    *) any="0.0.0.0:${bind##*:}" ;;
  esac
  cp -p "$1" "$1.new"
  sed "s/^bind = .*/bind = \"$any\"/" "$1" > "$1.new"
  mv "$1.new" "$1"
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
  host="$(publish_host "$publish")"
  if ! is_private "$host"; then
    echo "trackex-hub: TRACKEX_PUBLISH_ADDRESS $publish is not a private or loopback address" \
      "(IPv4 or unique local IPv6); publishing anywhere else could expose the hub beyond the LAN" >&2
    exit 64
  fi
  case "$port" in
    '' | *[!0-9]*) echo "trackex-hub: TRACKEX_PORT must be a port number" >&2; exit 64 ;;
  esac
  if [ ! -e "$config" ]; then
    # init writes beside the config and the bind is rewritten there, so an interrupted first
    # start leaves no config and the next one starts again from init.
    rm -f "$config.init"
    "$bin" --config "$config.init" init --port "$port" \
      --advertise-host "${TRACKEX_ADVERTISE_HOST:-$host}"
    listen_all "$config.init"
    mv "$config.init" "$config"
  else
    # A config an older image wrote (or init bound to a loopback advertised host) can bind only
    # the container's loopback, which the published port never reaches.
    case "$(bind_of "$config")" in
      127.* | \[::1\]:* | \[0:0:0:0:0:0:0:1\]:*) listen_all "$config" ;;
    esac
  fi
fi

exec "$bin" --config "$config" "$@"
