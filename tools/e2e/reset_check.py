#!/usr/bin/env python3
"""Checks what a finished Reset Trackex left in the app's data container (tools/e2e/ui-test.sh runs it).

    reset_check.py <data container> [--mark <text>]...

Exit 1: Application Support holds something no reset leaves there, the reset's own log does not end with a finished
run, the store it started afresh holds a row, or a file still holds one of the marks (the old hub's address and
certificate pin). Exit 2: bad input. New folders and new tables fail until they are listed here, so data the reset
does not know about cannot pass unseen. Output names files and tables, never their contents.
"""

import argparse
import os
import sqlite3
import sys
from pathlib import Path

SUPPORT = Path("Library/Application Support")
CHUNK_BYTES = 64 * 1024
LOG = "reset-log.txt"  # ResetLog
STORE = Path("Trackex/trackex.sqlite")
# What may stand in Application Support after a reset: the folder of the fresh store, the empty folder for logs from
# the Watch, the reset's log, an erase the Watch has still to confirm, the random identifiers of the Watches heard from
# (a second one is erased when it next connects), and the anonymous usage counts.
LEFT_BY_A_RESET = {"Trackex", "Pilot", LOG, "watch-erase.json", "watch-installs.json", "MagratheanTelemetry"}
# Tables a store has rows in before anything is recorded: GRDB's list of migrations and two single-row settings.
FILLED_WHEN_NEW = {"grdb_migrations", "rules_revision", "zone_restore"}


def is_system(name):
    """The folders a system service keeps in the sandbox, as ResetTrackex.isSystemManaged tells them apart."""
    return name.startswith("com.apple.")


def unexpected_support(container):
    support = container / SUPPORT
    if not support.is_dir():
        return ["there is no Application Support folder"]
    return [f"{SUPPORT}/{entry.name} is still there" for entry in sorted(support.iterdir())
            if entry.name not in LEFT_BY_A_RESET and not is_system(entry.name)]


def unfinished_log(container):
    try:
        lines = (container / SUPPORT / LOG).read_text(encoding="utf-8").split("\n")
    except OSError:
        return [f"there is no {LOG}"]
    written = [line for line in lines if line]
    return [] if written and written[-1] == "finish ok" else [f"{LOG} does not end with a finished reset"]


def filled_tables(container):
    path = container / SUPPORT / STORE
    if not path.is_file():
        return [f"there is no fresh store at {STORE}"]
    try:
        store = sqlite3.connect(f"{path.as_uri()}?mode=ro", uri=True)
        try:
            names = [name for (name,) in store.execute(
                "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name")]
            if "point" not in names:
                return ["the store has no point table, so nothing was checked"]
            filled = [name for name in names if name not in FILLED_WHEN_NEW
                      and store.execute(f'SELECT EXISTS (SELECT 1 FROM "{name}")').fetchone()[0]]
        finally:
            store.close()
    except sqlite3.Error as error:
        return [f"the store cannot be read ({error})"]
    return [f"the store's table {name} still holds rows" for name in filled]


def holds_any(path, wanted):
    """Whether the file holds one of the byte strings, read in chunks that overlap by the longest mark less one."""
    overlap = max(len(mark) for mark in wanted) - 1
    tail = b""
    with path.open("rb") as file:
        while chunk := file.read(CHUNK_BYTES):
            data = tail + chunk
            if any(mark in data for mark in wanted):
                return True
            tail = data[max(0, len(data) - overlap):]
    return False


def marked_files(container, marks):
    if not marks:
        return []
    wanted = [mark.encode() for mark in marks]
    found = []
    for folder, folders, files in os.walk(container):
        folders[:] = sorted(name for name in folders if not is_system(name))
        for name in sorted(files):
            path = Path(folder) / name
            try:
                marked = holds_any(path, wanted)
            except OSError:
                continue  # a socket or a file the system took away meanwhile
            if marked:
                found.append(f"{path.relative_to(container)} still names the old hub")
    return found


def main(argv):
    parser = argparse.ArgumentParser(prog="reset_check.py")
    parser.add_argument("container", type=Path)
    parser.add_argument("--mark", action="append", default=[])
    args = parser.parse_args(argv)
    if not args.container.is_dir() or not all(args.mark):
        print("reset-check: needs the app's data container and marks that are not empty", file=sys.stderr)
        return 2
    container = args.container.resolve()
    problems = (unexpected_support(container) + unfinished_log(container) + filled_tables(container)
                + marked_files(container, args.mark))
    for problem in problems:
        print(f"reset-check: {problem}", file=sys.stderr)
    if not problems:
        print("reset-check: the reset left nothing of the old installation")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
