#!/bin/sh
# /usr/bin/trackex-hub from the Debian package. Every command except `init` runs as the service
# user when called as root, so files the hub writes into /var/lib/trackex-hub (database, WAL,
# invitations, backups) stay owned by trackex-hub and the service can still open them. It keeps
# the caller's directory, so a relative path names the same place it would for the caller (one
# the service user cannot reach fails with a permission error instead of landing under /).
# `init` runs as the caller: it writes /etc/trackex-hub/config.toml, which needs root. As root it
# runs under umask 022, so the config is world-readable (as postinst leaves it) whatever the
# caller's umask, and the service user can read it.
set -eu
# cron's PATH has no /usr/sbin, where runuser is.
PATH="${PATH:-/usr/bin:/bin}:/usr/sbin:/sbin"
real=/usr/lib/trackex-hub/trackex-hub
for arg do
  if [ "$arg" = init ]; then
    if [ "$(id -u)" -eq 0 ]; then
      umask 022
    fi
    exec "$real" "$@"
  fi
done
if [ "$(id -u)" -eq 0 ] && getent passwd trackex-hub >/dev/null; then
  exec runuser -u trackex-hub -- "$real" "$@"
fi
exec "$real" "$@"
