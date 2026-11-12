# Shared helpers, sourced by the other scripts. Not executable on its own.
# TRACKEX_ROOT overrides the repository root (used to seed failures in a copy).
ROOT="${TRACKEX_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$ROOT" || exit 1

if [ -z "${CLEAN_DEV_BUILDS:-}" ]; then
  echo "error: CLEAN_DEV_BUILDS is not set; build output must go under \$CLEAN_DEV_BUILDS/trackex" >&2
  exit 2
fi
BUILD_DIR="$CLEAN_DEV_BUILDS/trackex"
mkdir -p "$BUILD_DIR"

fail() { echo "FAIL: $*" >&2; exit 1; }
