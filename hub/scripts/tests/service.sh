#!/usr/bin/env bash
# Tests hub/packaging/trackex-hub.service: every hardening directive of teslatlas-hub.service is
# present with the same value, the service runs as its own user, and the paths match the defaults
# in hub/src/cli.rs and hub/src/config.rs. A unit missing a directive fails.
set -euo pipefail

hub_dir="$(cd "$(dirname "$0")/../.." && pwd)"
unit="${1:-$hub_dir/packaging/trackex-hub.service}"

# teslatlas-hub.service hardening, copied as key=value (no path-specific keys).
required=(
  "UMask=0077" "CapabilityBoundingSet=" "NoNewPrivileges=true" "PrivateDevices=true"
  "PrivateTmp=true" "ProtectControlGroups=true" "ProtectHome=true" "ProtectKernelModules=true"
  "ProtectKernelTunables=true" "ProtectSystem=strict" "RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6"
  "RestrictSUIDSGID=true" "SystemCallArchitectures=native" "StateDirectoryMode=0700"
  "Restart=always" "User=trackex" "Group=trackex" "StateDirectory=trackex-hub"
  "ReadWritePaths=/var/lib/trackex-hub"
)
bad=0
for line in "${required[@]}"; do
  grep -qxF "$line" "$unit" || { echo "not ok - missing: $line" >&2; bad=1; }
done
grep -q '^ExecStart=.* --config /etc/trackex-hub/config.toml serve$' "$unit" \
  || { echo "not ok - ExecStart does not serve with /etc/trackex-hub/config.toml" >&2; bad=1; }
! grep -q '^ExecStartPre=' "$unit" \
  || { echo "not ok - ExecStartPre found; serve migrates only after it holds its listener" >&2; bad=1; }
grep -q 'DEFAULT_CONFIG: &str = "/etc/trackex-hub/config.toml"' "$hub_dir/src/cli.rs" \
  || { echo "not ok - cli.rs default config differs" >&2; bad=1; }
grep -q 'DEFAULT_DATABASE: &str = "/var/lib/trackex-hub/' "$hub_dir/src/config.rs" \
  || { echo "not ok - config.rs default database is outside the state directory" >&2; bad=1; }
[ "$bad" -eq 0 ] || exit 1
echo "ok - trackex-hub.service is hardened like teslatlas-hub.service (${#required[@]} directives)"
