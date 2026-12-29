# Sourced by the wrappers that run xcodebuild. Not executable on its own.
# The generated Xcode project includes the root package locally, so xcodebuild rewrites the root Package.resolved
# (it adds the sentry-cocoa pin and changes originHash) and SwiftPM later drops it again. The legal check hashes
# that file, so a build must leave it as it found it.
#
#   trackex_guard_package_resolved   save the file; needs ROOT; call after the script's own traps are set. When it
#                                    fails nothing was saved and nothing may be built: stop there
#   trackex_restore_package_resolved put it back (safe to call twice; a script with its own EXIT trap calls it there).
#                                    When it fails it says where the saved copy is and keeps it, so a second call
#                                    tries again; a script that ends with it must then not exit zero
#
# When the script has no EXIT trap of its own the guard installs one, plus INT, TERM and HUP traps that exit so the
# EXIT trap runs on a kill as well as on failure.
#
# _trackex_pr_saved names a complete copy, or stays empty: a restore acts only on what was really saved.
# _trackex_pr_copy names a copy still being made, which an interrupted run removes.
_trackex_pr_saved=""
_trackex_pr_copy=""
_trackex_pr_present=0

trackex_guard_package_resolved() {
  [ -z "$_trackex_pr_saved" ] || return 0
  local file="$ROOT/Package.resolved" copy present=0
  if [ -z "$(trap -p EXIT)" ]; then
    trap _trackex_pr_on_exit EXIT
    [ -n "$(trap -p INT)" ] || trap 'exit 130' INT
    [ -n "$(trap -p TERM)" ] || trap 'exit 143' TERM
    [ -n "$(trap -p HUP)" ] || trap 'exit 129' HUP
  fi
  # One assignment records the new file: a trap runs between commands, so none can fall before the name is kept.
  _trackex_pr_copy="$(mktemp "${TMPDIR:-/tmp}/trackex-package-resolved.XXXXXX")" || {
    echo "error: could not save Package.resolved before the build: no temporary file for the copy" >&2
    return 1
  }
  copy="$_trackex_pr_copy"
  if [ -e "$file" ] || [ -L "$file" ]; then
    if ! cp -p "$file" "$copy" || ! cmp -s "$file" "$copy"; then
      rm -f "$copy"
      _trackex_pr_copy=""
      echo "error: could not save Package.resolved before the build" >&2
      return 1
    fi
    present=1
  fi
  # The name comes last: a signal between these lines leaves nothing to restore instead of a wrong answer.
  _trackex_pr_present="$present"
  _trackex_pr_saved="$copy"
  _trackex_pr_copy=""
}

trackex_restore_package_resolved() {
  if [ -z "$_trackex_pr_saved" ]; then
    [ -z "$_trackex_pr_copy" ] || rm -f "$_trackex_pr_copy"
    _trackex_pr_copy=""
    return 0
  fi
  local file="$ROOT/Package.resolved" saved="$_trackex_pr_saved"
  if [ "$_trackex_pr_present" = 1 ]; then
    if ! cmp -s "$saved" "$file"; then
      if ! cp -p "$saved" "$file" || ! cmp -s "$saved" "$file"; then
        echo "error: could not restore Package.resolved; the original is kept at $saved" >&2
        return 1
      fi
    fi
  elif ! rm -f "$file"; then
    echo "error: could not remove the Package.resolved the build made; there was none before" >&2
    return 1
  fi
  _trackex_pr_saved=""
  rm -f "$saved" || true
  return 0
}

# The guard's own EXIT trap: a failed restore fails the script, and an earlier failure keeps its status.
_trackex_pr_on_exit() {
  local status=$?
  trackex_restore_package_resolved || [ "$status" -ne 0 ] || status=1
  exit "$status"
}
