#!/usr/bin/env python3
"""Fail when a Source header names a donor missing from NOTICE, an MPL file lost its header, a file NOTICE lists
under a donor carries no Source header or one naming only other donors, or a file cannot be read."""
import os
import re
import sys

SKIP_DIRS = {".git", ".plan", "LICENSES", "node_modules", "target", ".build", "build"}
MPL_MARK = "Mozilla Public License, v. 2.0"
HEADER_LINES = 30
SOURCE_RE = re.compile(r"^\W*Source:\s*(\S+)")
# A machine-readable Debian copyright file (DEP-5): its "Source:" field is where upstream lives, not a donor.
DEP5_MARK = "Format: https://www.debian.org/doc/packaging-manuals/copyright-format/"


# A repository path named in a NOTICE row's use column, e.g. "(hub/src/geo/tiles.rs)".
LISTED_PATH_RE = re.compile(r"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+\.[A-Za-z0-9]+")


def load_notice(root):
    """The donors with their licences, and the files each row's use column names, as {path: donors}."""
    donors = {}
    listed = {}
    with open(os.path.join(root, "NOTICE"), encoding="utf-8") as f:
        for line in f:
            parts = [p.strip() for p in line.split("|")]
            if len(parts) >= 2 and parts[0] and parts[0] != "Donor":
                donors[parts[0]] = parts[1]
                for path in LISTED_PATH_RE.findall(" ".join(parts[2:])):
                    listed.setdefault(path, set()).add(parts[0])
    return donors, listed


# Files with these suffixes are text: one that does not decode is an error, not a binary to pass over. Anything
# else that does not decode (fuzz seeds, images, archives) is binary data and carries no header.
TEXT_SUFFIXES = {
    ".swift", ".rs", ".py", ".sh", ".md", ".yml", ".yaml", ".json", ".toml", ".plist", ".txt", ".h", ".c", ".m",
    ".js", ".ts", ".css", ".html", ".xml", ".strings", ".entitlements", ".xcconfig", ".env", ".cfg", ".lock",
}


def read_head(path):
    """The first HEADER_LINES lines as text; None for a binary file. Raises on a file that cannot be read, and on
    a text file (by suffix) that does not decode."""
    with open(path, "rb") as f:
        raw = [f.readline() for _ in range(HEADER_LINES)]
    if any(b"\0" in line for line in raw):
        return None
    try:
        return [line.decode("utf-8") for line in raw]
    except UnicodeDecodeError:
        if os.path.splitext(path)[1].lower() in TEXT_SUFFIXES:
            raise
        return None


def check(root):
    errors = []
    donors, listed = load_notice(root)
    with_header = {}
    here = os.path.join("tools", "provenance")
    for d, dirs, files in os.walk(root):
        rel = os.path.relpath(d, root)
        dirs[:] = [x for x in dirs if x not in SKIP_DIRS and os.path.join(rel, x) != here]
        for name in files:
            if rel == "." and name == "NOTICE":
                continue
            path = os.path.join(d, name)
            rp = os.path.relpath(path, root)
            try:
                head = read_head(path)
            except (UnicodeDecodeError, OSError) as e:
                errors.append(f"{rp}: cannot be read for its header ({type(e).__name__}: {e})")
                continue
            if head is None:
                continue
            head_text = "".join(head)
            if head_text.startswith(DEP5_MARK):
                continue
            named = []
            for line in head:
                m = SOURCE_RE.match(line.strip().lstrip("/#*; "))
                if m:
                    named.append(m.group(1).rstrip(",;:"))
            if not named:
                continue
            with_header[rp] = set(named)
            for donor in named:
                if donor not in donors:
                    errors.append(f"{rp}: donor '{donor}' not in NOTICE")
                elif not donors[donor]:
                    errors.append(f"{rp}: donor '{donor}' has no licence in NOTICE")
            # A listed path keeps the terms of every donor NOTICE assigns to it, whatever its header names.
            terms = set(named) | listed.get(rp, set())
            if any("MPL-2.0" in donors.get(d, "") for d in terms) and MPL_MARK not in head_text:
                errors.append(f"{rp}: MPL-2.0 header missing")
    for rp, assigned in sorted(listed.items()):
        if not os.path.isfile(os.path.join(root, rp)) or rp.startswith("NOTICE"):
            continue
        under = ", ".join(f"'{d}'" for d in sorted(assigned))
        if rp not in with_header:
            errors.append(f"{rp}: listed under donor {under} in NOTICE but carries no Source header")
        elif not assigned & with_header[rp]:
            named = ", ".join(f"'{d}'" for d in sorted(with_header[rp]))
            errors.append(f"{rp}: listed under donor {under} in NOTICE but its Source header names {named}")
    return errors


def main(argv):
    root = argv[1] if len(argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
    errs = check(os.path.abspath(root))
    for e in errs:
        print(e, file=sys.stderr)
    return 1 if errs else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
