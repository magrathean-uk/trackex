#!/usr/bin/env bash
# Tests hub/scripts/check-backup.sh: a fresh snapshot from `trackex-hub backup` passes (locally and
# through a stub `ssh` standing in for the box, flat and in the nightly <stamp>/ layout, newest by
# snapshot name); names carrying shell metacharacters are ignored and never run on the box; a
# non-SQLite file, a truncated snapshot, a missing file, a snapshot without points, an old newest
# snapshot, an empty remote directory and an unsafe remote directory fail. The scratch root must be
# empty afterwards.
set -euo pipefail

hub_dir="$(cd "$(dirname "$0")/../.." && pwd)"
script="$hub_dir/scripts/check-backup.sh"
work="$(mktemp -d "${TMPDIR:-/tmp}/trackex-check-backup-test.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
export TRACKEX_SCRATCH_ROOT="$work/scratch"
mkdir -p "$TRACKEX_SCRATCH_ROOT"
pass=0
ok() { echo "ok - $1"; pass=$((pass + 1)); }
die() { echo "not ok - $1" >&2; exit 1; }
expect_fail() { # name, args...
  local name="$1"; shift
  if out="$("$@" 2>&1)"; then die "$name passed: $out"; fi
  echo "$out" | grep -q 'check-backup: FAIL' || die "$name: no FAIL line: $out"
  ok "$name fails ($(echo "$out" | tail -n 1))"
}

# A fresh snapshot of a database holding three points, written by the hub itself.
printf 'bind = "127.0.0.1:8443"\ndatabase = "%s"\n' "$work/hub.sqlite" > "$work/hub.toml"  # migrate only: never listens, and port 0 is refused
cargo run -q --manifest-path "$hub_dir/Cargo.toml" --bin trackex-hub -- --config "$work/hub.toml" migrate >/dev/null
sqlite3 "$work/hub.sqlite" "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon,
  horizontal_accuracy, speed, course, source, synthetic, break_before, keep) VALUES
  ('d', 1, 0, '1970-01-01', 1, 1, 5, 1, 0, 'phone', 0, 0, 0),
  ('d', 2, 0, '1970-01-01', 1, 1, 5, 1, 0, 'phone', 0, 0, 0),
  ('d', 3, 0, '1970-01-01', 1, 1, 5, 1, 0, 'phone', 0, 0, 0);"
snap="$(cargo run -q --manifest-path "$hub_dir/Cargo.toml" --bin trackex-hub -- --config "$work/hub.toml" backup --out "$work/box")"
before="$(shasum -a 256 "$snap")"
schema="$(sqlite3 "$work/hub.sqlite" 'PRAGMA user_version;')"

out="$("$script" "$snap")" || die "fresh snapshot failed: $out"
echo "$out" | grep -qx "check-backup: ok $(basename "$snap") points 3 schema $schema" || die "unexpected output: $out"
[ "$(shasum -a 256 "$snap")" = "$before" ] || die "the local snapshot was modified"
ok "fresh local snapshot passes with its point count"

printf 'this is not a database\n%.0s' $(seq 1 200) > "$work/not-sqlite.sqlite"
expect_fail "non-SQLite file" "$script" "$work/not-sqlite.sqlite"
head -c 3000 "$snap" > "$work/truncated.sqlite"
expect_fail "truncated snapshot" "$script" "$work/truncated.sqlite"
expect_fail "missing file" "$script" "$work/absent.sqlite"

# F-156: a hub started on an empty new database still makes sound snapshots, with nothing in them.
printf 'bind = "127.0.0.1:8443"\ndatabase = "%s"\n' "$work/empty.sqlite" > "$work/empty.toml"
cargo run -q --manifest-path "$hub_dir/Cargo.toml" --bin trackex-hub -- --config "$work/empty.toml" migrate >/dev/null
empty="$(cargo run -q --manifest-path "$hub_dir/Cargo.toml" --bin trackex-hub -- --config "$work/empty.toml" backup --out "$work/empty")"
expect_fail "snapshot without points" "$script" "$empty"
TRACKEX_BACKUP_ALLOW_EMPTY=1 "$script" "$empty" >/dev/null || die "TRACKEX_BACKUP_ALLOW_EMPTY=1 refused an empty hub"
ok "a snapshot without points passes only when that is allowed"

# The remote path, against a stub ssh that serves $work/box and logs every remote command.
mkdir -p "$work/bin"
cat > "$work/bin/ssh" <<STUB
#!/usr/bin/env bash
host=""; while [ \$# -gt 1 ]; do case "\$1" in -o) shift 2 ;; *) host="\$1"; shift; break ;; esac; done
echo "\$host|\$*" >> "$work/ssh.log"
cmd="\${*//sudo -n /}"
exec bash -c "\$cmd"
STUB
chmod +x "$work/bin/ssh"
sleep 1
older="$work/box/trackex-19700101T000000Z.sqlite"
cp "$work/not-sqlite.sqlite" "$older"
listing="$(ls -l "$work/box")"
out="$(PATH="$work/bin:$PATH" TRACKEX_BACKUP_DIR="$work/box" "$script")" || die "remote newest failed: $out"
echo "$out" | grep -qx "check-backup: ok $(basename "$snap") points 3 schema $schema age 0h" || die "remote: unexpected output: $out"
[ "$(ls -l "$work/box")" = "$listing" ] || die "the box directory changed"
allowed='^trackex-hub\|sudo -n (sh -c .cd -- "\$1" \|\| exit 1; ls -1 -- trackex-\*\.sqlite \*/trackex-\*\.sqlite 2>/dev/null; exit 0. sh [A-Za-z0-9/._-]+|cat -- [A-Za-z0-9/._-]+)$'
if grep -v -E "$allowed" "$work/ssh.log"; then die "a remote command other than ls/cat ran"; fi
ok "remote: newest snapshot copied and checked; only ls and cat ran on the box"

# The nightly dump writes <stamp>/trackex-<stamp>.sqlite: a newer nested snapshot wins although
# its subdirectory sorts before the flat files.
sleep 1
sqlite3 "$work/hub.sqlite" "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon,
  horizontal_accuracy, speed, course, source, synthetic, break_before, keep) VALUES
  ('d', 4, 0, '1970-01-01', 1, 1, 5, 1, 0, 'phone', 0, 0, 0);"
nested="$(cargo run -q --manifest-path "$hub_dir/Cargo.toml" --bin trackex-hub -- --config "$work/hub.toml" backup --out "$work/box/20000101T000000Z")"
nested_rel="20000101T000000Z/$(basename "$nested")"
out="$(PATH="$work/bin:$PATH" TRACKEX_BACKUP_DIR="$work/box" "$script")" || die "remote nested failed: $out"
echo "$out" | grep -qx "check-backup: ok $nested_rel points 4 schema $schema age 0h" || die "remote nested: unexpected output: $out"
ok "remote: newest snapshot in a <stamp>/ subdirectory is picked by snapshot name"

# Hostile names on the box: a quote-carrying file name that sorts newest and a valid snapshot name
# in a subdirectory carrying shell syntax. Both are ignored; nothing they spell runs.
: > "$work/box/trackex-3';touch PWNED;'Z.sqlite"
mkdir -p "$work/box/x;touch PWNED2"
cp "$work/not-sqlite.sqlite" "$work/box/x;touch PWNED2/trackex-29990101T000000Z.sqlite"
mkdir -p "$work/run"
: > "$work/ssh.log"
out="$(cd "$work/run" && PATH="$work/bin:$PATH" TRACKEX_BACKUP_DIR="$work/box" "$script" 2>&1)" || die "remote hostile names failed: $out"
echo "$out" | grep -qx "check-backup: ok $nested_rel points 4 schema $schema age 0h" || die "remote hostile names: unexpected output: $out"
echo "$out" | grep -q "ignoring unexpected name: trackex-3';touch PWNED;'Z.sqlite" || die "quote name not reported: $out"
echo "$out" | grep -q "ignoring unexpected name: x;touch PWNED2/" || die "unsafe subdirectory not reported: $out"
[ -z "$(find "$work" -name 'PWNED*')" ] || die "a hostile name ran on the box: $(find "$work" -name 'PWNED*')"
if grep -v -E "$allowed" "$work/ssh.log"; then die "a remote command other than ls/cat ran"; fi
ok "remote: names with shell metacharacters are ignored and never reach a remote command"

expect_fail "relative remote directory" env PATH="$work/bin:$PATH" TRACKEX_BACKUP_DIR="box" "$script"
expect_fail "unsafe remote directory" env PATH="$work/bin:$PATH" TRACKEX_BACKUP_DIR="$work/box;touch PWNED3" "$script"
[ -z "$(find "$work" -name 'PWNED*')" ] || die "an unsafe remote directory ran: $(find "$work" -name 'PWNED*')"

# F-245: the newest snapshot on the box is sound but 40 hours old, so the nightly backup stopped.
mkdir -p "$work/old-box"
cp "$snap" "$work/old-box/trackex-$(sqlite3 :memory: "SELECT strftime('%Y%m%dT%H%M%SZ', 'now', '-40 hours');").sqlite"
expect_fail "remote newest is old" env PATH="$work/bin:$PATH" TRACKEX_BACKUP_DIR="$work/old-box" "$script"
out="$(PATH="$work/bin:$PATH" TRACKEX_BACKUP_DIR="$work/old-box" TRACKEX_BACKUP_MAX_AGE_HOURS=48 "$script")" || die "a raised age limit failed: $out"
[[ "$out" == *" age 40h" ]] || die "old snapshot: unexpected output: $out"
ok "remote: an old newest snapshot passes only under a raised limit"

mkdir -p "$work/empty-box"
expect_fail "remote with no snapshot" env PATH="$work/bin:$PATH" TRACKEX_BACKUP_DIR="$work/empty-box" "$script"
rm "$snap"; cp "$work/not-sqlite.sqlite" "$work/box/trackex-29990101T000000Z.sqlite"
expect_fail "remote newest is not SQLite" env PATH="$work/bin:$PATH" TRACKEX_BACKUP_DIR="$work/box" "$script"

[ -z "$(ls -A "$TRACKEX_SCRATCH_ROOT")" ] || die "scratch copies left behind: $(ls -A "$TRACKEX_SCRATCH_ROOT")"
ok "every scratch copy was removed"
echo "check-backup tests: $pass passed"
