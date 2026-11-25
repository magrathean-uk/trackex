#!/bin/sh
# /usr/bin/trackex-hub from the Debian package. Every command except `init` runs as the service
# user when called as root, so files the hub writes into /var/lib/trackex-hub (database, WAL,
# invitations, backups) stay owned by trackex-hub and the service can still open them.
# `init` runs as the caller: it writes /etc/trackex-hub/config.toml, which needs root.
set -eu
real=/usr/lib/trackex-hub/trackex-hub
for arg do
  if [ "$arg" = init ]; then
    exec "$real" "$@"
  fi
done
if [ "$(id -u)" -eq 0 ] && getent passwd trackex-hub >/dev/null; then
  cd /
  exec runuser -u trackex-hub -- "$real" "$@"
fi
exec "$real" "$@"
