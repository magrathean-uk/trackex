#!/usr/bin/env python3
"""Fail when a pinned Swift dependency is affected by a published advisory (OSV, ecosystem SwiftURL).

Usage: audit-swift-advisories.py [--pin github.com/owner/repo=1.2.3 ...] [Package.resolved ...]
Fails closed when OSV cannot be reached; TRACKEX_AUDIT_OFFLINE=1 skips the lookup with a loud warning.
"""
import json
import os
import re
import sys
import urllib.error
import urllib.request

OSV = "https://api.osv.dev/v1/query"


def normalise(location):
    name = re.sub(r"^[a-z+]+://", "", location.strip())
    name = re.sub(r"^git@([^:]+):", r"\1/", name)
    return re.sub(r"(\.git)?/*$", "", name)


def query(name, version):
    body = json.dumps({"package": {"name": name, "ecosystem": "SwiftURL"}, "version": version}).encode()
    req = urllib.request.Request(OSV, body, {"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=20) as r:
        return [v["id"] for v in json.load(r).get("vulns", [])]


def main(argv):
    pins, files = [], []
    it = iter(argv)
    for a in it:
        if a == "--pin":
            name, _, ver = next(it).rpartition("=")
            pins.append((normalise(name), ver))
        else:
            files.append(a)
    for f in files:
        for pin in json.load(open(f))["pins"]:
            pins.append((normalise(pin["location"]), pin.get("state", {}).get("version", "")))
    if not pins:
        print("FAIL: no Swift pins to check", file=sys.stderr)
        return 1
    if os.environ.get("TRACKEX_AUDIT_OFFLINE") == "1":
        print("WARNING: TRACKEX_AUDIT_OFFLINE=1, Swift advisory check SKIPPED; "
              "pins are NOT checked against any advisory database", file=sys.stderr)
        return 0
    bad = False
    for name, ver in pins:
        try:
            ids = query(name, ver)
        except (urllib.error.URLError, OSError, ValueError) as e:
            print(f"FAIL: cannot reach api.osv.dev ({e}); set TRACKEX_AUDIT_OFFLINE=1 to skip "
                  "the Swift advisory check knowingly", file=sys.stderr)
            return 1
        if ids:
            bad = True
            print(f"FAIL: {name} {ver} is affected by {', '.join(ids)}", file=sys.stderr)
        else:
            print(f"ok: {name} {ver} has no published advisory")
    return 1 if bad else 0


sys.exit(main(sys.argv[1:]))
