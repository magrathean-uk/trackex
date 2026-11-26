#!/usr/bin/env bash
# Secret scan of every commit reachable from HEAD (item 10C), with the repository's gitleaks rules. The
# gate's gitleaks step scans only the working tree; a secret committed and later removed is found here.
# Findings are redacted. Exit 1 on any finding.
set -euo pipefail
ROOT="${TRACKEX_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$ROOT"
command -v gitleaks >/dev/null || { echo "FAIL: gitleaks is not installed" >&2; exit 2; }
git rev-parse --git-dir >/dev/null 2>&1 || { echo "FAIL: $ROOT is not a git checkout" >&2; exit 2; }
exec gitleaks git . --config .gitleaks.toml --no-banner --redact --log-level warn
