#!/usr/bin/env python3
"""Fail when a Source header names a donor missing from NOTICE, or an MPL file lost its header."""
import os
import re
import sys

SKIP_DIRS = {".git", ".plan", "LICENSES", "node_modules", "target", ".build", "build"}
MPL_MARK = "Mozilla Public License, v. 2.0"
HEADER_LINES = 30
SOURCE_RE = re.compile(r"^\W*Source:\s*(\S+)")
# A machine-readable Debian copyright file (DEP-5): its "Source:" field is where upstream lives, not a donor.
DEP5_MARK = "Format: https://www.debian.org/doc/packaging-manuals/copyright-format/"


def load_notice(root):
    donors = {}
    with open(os.path.join(root, "NOTICE"), encoding="utf-8") as f:
        for line in f:
            parts = [p.strip() for p in line.split("|")]
            if len(parts) >= 2 and parts[0] and parts[0] != "Donor":
                donors[parts[0]] = parts[1]
    return donors


def check(root):
    errors = []
    donors = load_notice(root)
    here = os.path.join("tools", "provenance")
    for d, dirs, files in os.walk(root):
        rel = os.path.relpath(d, root)
        dirs[:] = [x for x in dirs if x not in SKIP_DIRS and os.path.join(rel, x) != here]
        for name in files:
            if rel == "." and name == "NOTICE":
                continue
            path = os.path.join(d, name)
            try:
                with open(path, encoding="utf-8") as f:
                    head = [next(f, "") for _ in range(HEADER_LINES)]
            except (UnicodeDecodeError, OSError):
                continue
            head_text = "".join(head)
            if head_text.startswith(DEP5_MARK):
                continue
            for line in head:
                m = SOURCE_RE.match(line.strip().lstrip("/#*; "))
                if m:
                    donor = m.group(1).rstrip(",;:")
                    rp = os.path.relpath(path, root)
                    if donor not in donors:
                        errors.append(f"{rp}: donor '{donor}' not in NOTICE")
                    elif "MPL-2.0" in donors[donor] and MPL_MARK not in head_text:
                        errors.append(f"{rp}: MPL-2.0 header missing")
                    break
    return errors


def main(argv):
    root = argv[1] if len(argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
    errs = check(os.path.abspath(root))
    for e in errs:
        print(e, file=sys.stderr)
    return 1 if errs else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
