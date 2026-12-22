# Sourced by the wrappers that run xcodebuild. Not executable on its own.
# The generated Xcode project includes the root package locally, so xcodebuild rewrites the root Package.resolved
# (it adds the sentry-cocoa pin and changes originHash) and SwiftPM later drops it again. The legal check hashes
# that file, so a build must leave it as it found it.
#
#   trackex_guard_package_resolved   save the file; needs ROOT; call after the script's own traps are set
#   trackex_restore_package_resolved put it back (safe to call twice; a script with its own EXIT trap calls it there)
#
# When the script has no EXIT trap of its own the guard installs one, plus INT, TERM and HUP traps that exit so the
# EXIT trap runs on a kill as well as on failure.
_trackex_pr_saved=""
_trackex_pr_present=0

trackex_guard_package_resolved() {
  [ -z "$_trackex_pr_saved" ] || return 0
  local file="$ROOT/Package.resolved"
  _trackex_pr_saved="$(mktemp "${TMPDIR:-/tmp}/trackex-package-resolved.XXXXXX")" || return 1
  if [ -f "$file" ]; then
    cp -p "$file" "$_trackex_pr_saved" || return 1
    _trackex_pr_present=1
  fi
  if [ -z "$(trap -p EXIT)" ]; then
    trap trackex_restore_package_resolved EXIT
    [ -n "$(trap -p INT)" ] || trap 'exit 130' INT
    [ -n "$(trap -p TERM)" ] || trap 'exit 143' TERM
    [ -n "$(trap -p HUP)" ] || trap 'exit 129' HUP
  fi
}

trackex_restore_package_resolved() {
  [ -n "$_trackex_pr_saved" ] || return 0
  local file="$ROOT/Package.resolved" saved="$_trackex_pr_saved"
  _trackex_pr_saved=""
  if [ "$_trackex_pr_present" = 1 ]; then
    cmp -s "$saved" "$file" || cp -p "$saved" "$file"
  else
    rm -f "$file"
  fi
  rm -f "$saved"
  return 0
}
