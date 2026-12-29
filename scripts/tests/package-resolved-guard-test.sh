#!/usr/bin/env bash
# Checks package-resolved-guard.sh and the scripts that call it: whatever fails or is interrupted, the original
# Package.resolved is in its place or its saved copy is kept and named. Uses throwaway folders and a stand-in for cp.
set -euo pipefail
here="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/prguard.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $case_name: $*" >&2; sed 's/^/  | /' "$tmp/log" >&2 || true; exit 1; }

# cp fails or stops as the file "plan" says, one word per call (ok, fail, partial, kill); without a word it copies.
mkdir -p "$tmp/bin"
cat >"$tmp/bin/cp" <<EOF
#!/usr/bin/env bash
word="\$(head -n 1 "$tmp/plan")"
tail -n +2 "$tmp/plan" >"$tmp/plan.rest"
/bin/cat "$tmp/plan.rest" >"$tmp/plan"
from="\${@: -2:1}" to="\${@: -1}"
case "\$word" in
  fail) echo "cp: stand-in failure" >&2; exit 1 ;;
  partial) head -c 5 "\$from" >"\$to" ;;
  kill) head -c 5 "\$from" >"\$to"; kill -TERM "\$PPID"; sleep 1 ;;
  *) exec "$(command -v cp)" "\$@" ;;
esac
EOF
chmod +x "$tmp/bin/cp"

root="$tmp/root" saves="$tmp/saves" file="$tmp/root/Package.resolved"
original="$tmp/original"
printf '{ "originHash" : "synthetic original" }\n' >"$original"
guard="$here/scripts/package-resolved-guard.sh"
own_trap='cleanup() { local s=$?; trackex_restore_package_resolved || [ "$s" -ne 0 ] || s=1; exit "$s"; }; trap cleanup EXIT
trap "exit 143" TERM; trap "exit 129" HUP'
build='echo changed by the build >"$ROOT/Package.resolved"'

# start <name> [missing]: a fresh root, with the original unless it is to be missing, and no plan for cp.
start() {
  case_name="$1"
  rm -rf "$root" "$saves"
  mkdir -p "$root" "$saves"
  : >"$tmp/plan"
  [ "${2:-}" = missing ] || cat "$original" >"$file"
}
# plan <word>...: what the next calls of cp do.
plan() { printf '%s\n' "$@" >"$tmp/plan"; }
# script <expected status> <text>: runs the text as a script that has sourced the guard.
script() {
  local want="$1" got=0
  printf '%s\n' 'set -euo pipefail' ". '$guard'" "$2" >"$tmp/script.sh"
  ROOT="$root" TMPDIR="$saves" PATH="$tmp/bin:$PATH" bash "$tmp/script.sh" >"$tmp/log" 2>&1 || got=$?
  [ "$got" -eq "$want" ] || fail "exit $got, expected $want"
}
kept() { find "$saves" -type f; }
intact() { cmp -s "$original" "$file" || fail "the original is not in place"; }
nothing_kept() { [ -z "$(kept)" ] || fail "a copy was left behind"; }

# Both kinds of exit trap: the guard's own, and one the script set before.
for trap_text in "$own_trap" ''; do
  kind="${trap_text:+ (own trap)}"

  start "normal run$kind"
  script 0 "$trap_text
trackex_guard_package_resolved
$build"
  intact; nothing_kept

  start "local changes come back too$kind"
  echo "a local change" >>"$file"
  cat "$file" >"$tmp/local"
  script 0 "$trap_text
trackex_guard_package_resolved
$build"
  cmp -s "$tmp/local" "$file" || fail "the local change is lost"
  nothing_kept

  start "unchanged file$kind"
  script 0 "$trap_text
trackex_guard_package_resolved"
  intact; nothing_kept

  start "missing before$kind" missing
  script 0 "$trap_text
trackex_guard_package_resolved
$build"
  [ ! -e "$file" ] || fail "the build's file was left"
  nothing_kept

  start "the build removed it$kind"
  script 0 "$trap_text
trackex_guard_package_resolved
rm \"\$ROOT/Package.resolved\""
  intact; nothing_kept

  for word in fail partial; do
    start "save: $word$kind"
    plan "$word"
    script 1 "$trap_text
trackex_guard_package_resolved
echo BUILT"
    ! grep -q BUILT "$tmp/log" || fail "the build ran without a saved copy"
    intact; nothing_kept
  done

  start "save interrupted$kind"
  plan kill
  script 143 "$trap_text
trackex_guard_package_resolved
echo BUILT"
  ! grep -q BUILT "$tmp/log" || fail "the build ran without a saved copy"
  intact; nothing_kept

  start "no temporary file$kind"
  rmdir "$saves"
  script 1 "$trap_text
trackex_guard_package_resolved
echo BUILT"
  grep -qF "could not save Package.resolved" "$tmp/log" || fail "the message does not say what was not saved"
  ! grep -q BUILT "$tmp/log" || fail "the build ran without a saved copy"
  intact

  # A signal that arrives while the temporary file is being made. Another run's copy beside it must stay.
  start "interrupted while the copy is created$kind"
  echo "another run's copy" >"$saves/trackex-package-resolved.other"
  script 143 "$trap_text
mktemp() { command mktemp \"\$@\"; kill -TERM \$\$; }
trackex_guard_package_resolved
echo BUILT"
  ! grep -q BUILT "$tmp/log" || fail "the build ran without a saved copy"
  intact
  [ "$(kept)" = "$saves/trackex-package-resolved.other" ] || fail "its own copy was left, or another's removed"

  for word in fail partial; do
    start "restore: $word$kind"
    plan ok "$word"
    script 1 "$trap_text
trackex_guard_package_resolved
$build"
    [ "$(kept | wc -l | tr -d ' ')" = 1 ] || fail "the saved copy is gone"
    cmp -s "$original" "$(kept)" || fail "the saved copy is not the original"
    grep -qF "$(kept)" "$tmp/log" || fail "the message does not name the saved copy"
  done

  start "a failed restore keeps the build's status$kind"
  plan ok fail
  script 7 "$trap_text
trackex_guard_package_resolved
$build
exit 7"
  [ -n "$(kept)" ] || fail "the saved copy is gone"

  start "the exit trap tries a failed restore again$kind"
  plan ok fail ok
  script 0 "$trap_text
trackex_guard_package_resolved
$build
if trackex_restore_package_resolved; then exit 9; fi
trackex_guard_package_resolved"
  intact; nothing_kept

  start "restored twice$kind"
  script 0 "$trap_text
trackex_guard_package_resolved
$build
trackex_restore_package_resolved
echo later >\"\$ROOT/Package.resolved\"
trackex_restore_package_resolved"
  [ "$(cat "$file")" = later ] || fail "the second restore wrote again"
  nothing_kept

  for signal in TERM:143 HUP:129; do
    start "signal ${signal%:*}$kind"
    script "${signal#*:}" "$trap_text
trackex_guard_package_resolved
$build
kill -${signal%:*} \$\$
sleep 1"
    intact; nothing_kept
  done
done

# The callers. Each cleanup is taken out of its script and run with a restore that fails: it must exit 1 after a good
# run, and with the earlier status after a bad one.
# function_of <script> <name>: the text of that function.
function_of() { sed -n "/^$2() {\$/,/^}\$/p" "$here/$1"; }
callers='tools/appstore/export-screenshots.sh:cleanup tools/e2e/ui-test.sh:cleanup tools/e2e/watch-shots.sh:cleanup
tools/release/install-device.sh:end_install'
for caller in $callers; do
  text="$(function_of "${caller%:*}" "${caller#*:}")"
  helpers=""
  if [ "${caller#*:}" = end_install ]; then
    helpers="$(function_of "${caller%:*}" in_lock_guard)
$(function_of "${caller%:*}" release_install_lock)"
  fi
  for status in 0 7; do
    start "$caller after status $status"
    [ -n "$text" ] || fail "the function was not found"
    plan ok fail
    mkdir "$tmp/root/work"
    script "$([ "$status" = 0 ] && echo 1 || echo "$status")" "work='$tmp/root/work' install_lock='$tmp/root/work' ok=1 phase=build
created=() udid= shut_udid= child_pid= watchdog_pid= gate_sleep_pid= xcb_pid= hub_pid= sampler_pid=
say() { echo \"\$*\"; }
$helpers
$text
trap ${caller#*:} EXIT
trackex_guard_package_resolved
$build
exit $status"
    [ -n "$(kept)" ] || fail "the saved copy is gone"
  done
done

release_build="$(function_of tools/release/install-device.sh release_build)"
for words in "fail:1:could not save" "ok fail:1:the build succeeded, but" "ok ok:0:"; do
  cps="${words%%:*}" want="${words#*:}"
  start "release_build with cp $cps"
  # shellcheck disable=SC2086
  plan $cps
  script 0 "derived= CLEAN_DEV_BUILDS= build_trouble= build_status=0
xcodebuild() { echo BUILT >'$tmp/root/built'; $build; }
$release_build
status=0
release_build '$tmp/root/log' team 1 commit || status=\$?
[ \"\$status\" = ${want%%:*} ]
echo \"trouble: \$build_trouble\""
  grep -qF "trouble: ${want#*:}" "$tmp/log" || fail "the wrong reason is given"
  [ "$cps" != fail ] || [ ! -e "$tmp/root/built" ] || fail "the build ran without a saved copy"
  intact
done
echo "ok"
