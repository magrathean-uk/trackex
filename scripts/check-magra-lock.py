#!/usr/bin/env python3
"""Compares the copies of the magra design kit with the hashes magra.lock recorded when they were installed.

    python3 -I scripts/check-magra-lock.py [root]

It needs no copy of the kit, so it shows a local edit, not that the kit itself has moved on: scripts/magra-check.sh
does the second. Exit 1 when a file differs, is missing, or when a Swift source under magra/app is not in the lock.
"""

import hashlib
import json
import sys
from pathlib import Path


def check(root):
    lock = json.loads((root / "magra.lock").read_text(encoding="utf-8"))
    problems, listed = [], set()
    for entry in lock["files"]:
        path = root / entry["to"]
        listed.add(path)
        if not path.is_file():
            problems.append(f"{entry['to']}: missing")
        elif hashlib.sha256(path.read_bytes()).hexdigest() != entry["installed_sha256"]:
            problems.append(f"{entry['to']}: differs from the installed copy")
    if not listed:
        problems.append("magra.lock: lists no file")
    # A source added beside the copies is compiled into the kit, so it is a local edit too.
    for path in sorted((root / "magra/app").glob("*/Sources/**/*.swift")):
        if path not in listed:
            problems.append(f"{path.relative_to(root)}: not in magra.lock")
    return len(listed), problems


def main(argv):
    root = Path(argv[1]) if len(argv) > 1 else Path(__file__).resolve().parents[1]
    count, problems = check(root)
    for problem in problems:
        print(f"FAIL: {problem}", file=sys.stderr)
    if problems:
        print("Change the kit and copy it again (docs/design/DESIGN.md, magra); do not edit the copy.", file=sys.stderr)
        return 1
    print(f"magra: {count} files match magra.lock")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
