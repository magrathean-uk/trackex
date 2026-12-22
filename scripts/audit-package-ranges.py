#!/usr/bin/env python3
"""Fails when a Package.swift declares a `.package(...)` dependency by branch, revision or range.

Reads each `.package(` call to its closing parenthesis, so a declaration split over several lines is judged
as a whole. Comments and strings are ignored. Usage: audit-package-ranges.py Package.swift...
"""
import re
import sys

FORBIDDEN = re.compile(r"\b(branch|revision|from)\s*:|\.\.\.|\.\.<|\bupToNextMajor\b|\bupToNextMinor\b")


def blank(source: str) -> str:
    """The source with comments and the contents of strings replaced by spaces (newlines kept)."""
    out, i, n = [], 0, len(source)
    while i < n:
        two = source[i:i + 2]
        if two == "//":
            while i < n and source[i] != "\n":
                out.append(" "); i += 1
        elif two == "/*":
            depth = 0
            while i < n:
                if source[i:i + 2] == "/*":
                    depth += 1; out.append("  "); i += 2
                elif source[i:i + 2] == "*/":
                    depth -= 1; out.append("  "); i += 2
                    if depth == 0:
                        break
                else:
                    out.append("\n" if source[i] == "\n" else " "); i += 1
        elif source[i] == '"':
            out.append('"'); i += 1
            while i < n and source[i] != '"':
                if source[i] == "\\":
                    out.append(" "); i += 1
                out.append("\n" if source[i] == "\n" else " "); i += 1
            out.append('"'); i += 1
        else:
            out.append(source[i]); i += 1
    return "".join(out)


def offending(source: str) -> list[tuple[int, str]]:
    """(line, declaration) of each non-exact `.package(...)` call."""
    text = blank(source)
    found = []
    for match in re.finditer(r"\.package\s*\(", text):
        depth, i = 1, match.end()
        while i < len(text) and depth:
            depth += {"(": 1, ")": -1}.get(text[i], 0)
            i += 1
        call = text[match.start():i]
        if FORBIDDEN.search(call):
            found.append((source.count("\n", 0, match.start()) + 1, " ".join(call.split())))
    return found


def main(paths: list[str]) -> int:
    status = 0
    for path in paths:
        try:
            with open(path, encoding="utf-8") as handle:
                source = handle.read()
        except (OSError, UnicodeDecodeError) as error:
            print(f"{path}: cannot read: {error}", file=sys.stderr)
            status = 1
            continue
        for line, call in offending(source):
            print(f"{path}:{line}: {call}", file=sys.stderr)
            status = 1
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
