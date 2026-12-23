#!/usr/bin/env bash
# Checks a trackex snapshot: it must open, `PRAGMA integrity_check` must return `ok`, it must hold
# points, and the newest one on the box must be recent.
#
#   check-backup.sh              copy the newest trackex-<stamp>.sqlite under $TRACKEX_BACKUP_DIR
#                                (directly in it or in a <stamp>/ subdirectory, as the nightly dump writes
#                                it) from the box over SSH (host alias $TRACKEX_BACKUP_HOST, default `trackex-hub`), newest by
#                                snapshot name, and check the copy
#   check-backup.sh <snapshot>   check a local snapshot (copied first; the original is not opened)
#
# Only `ls` and `cat` run on the box (through sudo -n): nothing is written there. The copy lives in a
# scratch directory on the internal disk ($TRACKEX_SCRATCH_ROOT, default /private/tmp) and that
# directory, and nothing else, is deleted on exit. Prints the snapshot name, its point count and
# schema version, and for the box its age.
# TRACKEX_BACKUP_DIR has no default. Overrides: TRACKEX_BACKUP_HOST, TRACKEX_SCRATCH_ROOT,
# TRACKEX_BACKUP_MAX_AGE_HOURS (default 36: a nightly backup and half a day), and
# TRACKEX_BACKUP_ALLOW_EMPTY=1 for a hub that holds no points yet.
set -euo pipefail

host="${TRACKEX_BACKUP_HOST:-trackex-hub}"
remote_dir="${TRACKEX_BACKUP_DIR:-}"
max_age="${TRACKEX_BACKUP_MAX_AGE_HOURS:-36}"
scratch_root="${TRACKEX_SCRATCH_ROOT:-/private/tmp}"
[ -d "$scratch_root" ] || scratch_root=/tmp

fail() { echo "check-backup: FAIL: $*" >&2; exit 1; }
[ $# -le 1 ] || { echo "usage: check-backup.sh [<snapshot>]" >&2; exit 2; }
command -v sqlite3 >/dev/null || fail "sqlite3 not found"
case "$max_age" in
  *[!0-9]*|??????*) fail "TRACKEX_BACKUP_MAX_AGE_HOURS must be a number of hours: $max_age" ;;
esac

scratch="$(mktemp -d "$scratch_root/trackex-check-backup.XXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
chmod 700 "$scratch"
copy="$scratch/snapshot.sqlite"
newest_name=""

if [ $# -eq 1 ]; then
  [ -f "$1" ] || fail "no such file: $1"
  name="$(basename -- "$1")"
  cp -- "$1" "$copy"
else
  # The directory goes into a remote shell command, so only plain absolute paths are accepted.
  case "$remote_dir" in
    "") fail "set TRACKEX_BACKUP_DIR to the snapshot directory on the box" ;;
    /*) ;;
    *) fail "TRACKEX_BACKUP_DIR must be an absolute path: $remote_dir" ;;
  esac
  case "$remote_dir" in *[!A-Za-z0-9/._-]*) fail "unsafe TRACKEX_BACKUP_DIR: $remote_dir" ;; esac
  # The remote script is a fixed string; the directory is passed to it as a quoted argument.
  listing="$(ssh -o BatchMode=yes "$host" \
    "sudo -n sh -c 'cd -- \"\$1\" || exit 1; ls -1 -- trackex-*.sqlite */trackex-*.sqlite 2>/dev/null; exit 0' sh $(printf %q "$remote_dir")")" \
    || fail "cannot list $remote_dir on $host"
  # Keep only exact snapshot names, directly in the directory or one safe subdirectory deep,
  # and pick the newest by snapshot name (the stamp), not by the subdirectory.
  newest=""; newest_name=""
  while IFS= read -r rel; do
    file="${rel##*/}"
    case "$file" in
      trackex-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z.sqlite) ;;
      *) [ -z "$rel" ] || echo "check-backup: ignoring unexpected name: $rel" >&2; continue ;;
    esac
    if [ "$rel" != "$file" ]; then
      sub="${rel%/*}"
      case "$sub" in
        ""|.*|*/*|*[!A-Za-z0-9._-]*) echo "check-backup: ignoring unexpected name: $rel" >&2; continue ;;
      esac
    fi
    if [ -z "$newest" ] || [[ "$file" > "$newest_name" ]] || { [ "$file" = "$newest_name" ] && [[ "$rel" > "$newest" ]]; }; then
      newest="$rel"; newest_name="$file"
    fi
  done <<< "$listing"
  [ -n "$newest" ] || fail "no trackex snapshot in $remote_dir on $host"
  name="$newest"
  ssh -o BatchMode=yes "$host" "sudo -n cat -- $(printf %q "$remote_dir/$newest")" > "$copy" \
    || fail "cannot copy $remote_dir/$newest from $host"
fi
[ -s "$copy" ] || fail "$name is empty"

result="$(sqlite3 -readonly "$copy" 'PRAGMA integrity_check;' 2>&1)" || fail "$name does not open: $result"
[ "$result" = "ok" ] || fail "$name integrity_check: $result"
points="$(sqlite3 -readonly "$copy" 'SELECT count(*) FROM points;' 2>&1)" || fail "$name has no points table: $points"
schema="$(sqlite3 -readonly "$copy" 'PRAGMA user_version;' 2>&1)" || fail "$name has no schema version: $schema"
[ "$points" -gt 0 ] || [ "${TRACKEX_BACKUP_ALLOW_EMPTY:-}" = 1 ] \
  || fail "$name holds no points (TRACKEX_BACKUP_ALLOW_EMPTY=1 accepts a hub that has none yet)"

age=""
if [ -n "$newest_name" ]; then
  # The age comes from the stamp in the name; the box's file times are not read.
  s="${newest_name#trackex-}"
  stamp="${s:0:4}-${s:4:2}-${s:6:2} ${s:9:2}:${s:11:2}:${s:13:2}"
  seconds="$(sqlite3 :memory: "SELECT strftime('%s', 'now') - strftime('%s', '$stamp');")"
  [ -n "$seconds" ] || fail "$name has no valid time in its name"
  [ "$seconds" -ge -3600 ] || fail "$name is dated in the future; check the clock of $host"
  [ "$seconds" -le $((10#$max_age * 3600)) ] \
    || fail "$name is $((seconds / 3600)) hours old (limit $max_age): the nightly backup has stopped"
  age=" age $((seconds / 3600))h"
fi

echo "check-backup: ok $name points $points schema $schema$age"
