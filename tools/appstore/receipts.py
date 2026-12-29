#!/usr/bin/env python3
"""App Store screenshot helpers for tools/appstore/export-screenshots.sh (docs/appstore/screenshots.md).

  receipts.py export <xcresulttool attachments dir> <originals dir>
      Copies each PNG attachment whose name starts with "appstore-" byte for byte to <originals>/<name>.png.
      Two attachments with one name are refused before anything is copied.
  receipts.py receipts <originals dir> <receipts.json> --build B --commit C --device D --runtime R --kind K
      Adds one entry per PNG in <originals dir> to receipts.json: path, pixel size, bytes, SHA-256, capture
      time (file modification, UTC), app build, source commit, simulator and kind (iphone or watch). Entries
      of the same kind are replaced; others stay, so the iPhone and Watch runs share one file.

tools/appstore/stage_screenshots.py runs both into a staging folder and publishes the result.

Only the standard library: the PNG size comes from the IHDR chunk.
"""
import argparse
import datetime
import hashlib
import json
import os
import re
import shutil
import struct
import sys

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"


def png_size(path):
    with open(path, "rb") as f:
        head = f.read(24)
    if len(head) < 24 or head[:8] != PNG_SIGNATURE or head[12:16] != b"IHDR":
        raise ValueError(f"{path} is not a PNG")
    return struct.unpack(">II", head[16:24])


def export(raw, out):
    with open(os.path.join(raw, "manifest.json")) as f:
        manifest = json.load(f)
    found, duplicates = {}, set()
    for test in manifest:
        for item in test.get("attachments", []):
            exported, suggested = item["exportedFileName"], item["suggestedHumanReadableName"]
            if not exported.lower().endswith(".png"):
                continue
            # Xcode suggests <attachment name>_<index>_<UUID>.png; keep the attachment name.
            match = re.match(r"^(.+?)_[0-9]+_[0-9A-F-]{36}\.png$", suggested, re.IGNORECASE)
            name = match.group(1) if match else os.path.splitext(suggested)[0]
            if not re.fullmatch(r"appstore-[A-Za-z0-9-]+", name):
                continue
            if name + ".png" in found:
                duplicates.add(name)
            found[name + ".png"] = exported
    if duplicates:
        raise SystemExit("export: more than one attachment named " + ", ".join(sorted(duplicates)))
    if not found:
        raise SystemExit("export: the run holds no appstore-* PNG attachment")
    os.makedirs(out, exist_ok=True)
    for name in sorted(found):
        shutil.copyfile(os.path.join(raw, found[name]), os.path.join(out, name))
        print("export: " + os.path.join(out, name))
    return sorted(found)


def receipts(originals, path, build, commit, device, runtime, kind, published=None):
    """`published` is the folder the pictures will be in, when `originals` is a staging folder."""
    entries = []
    for name in sorted(os.listdir(originals)):
        if not name.lower().endswith(".png"):
            continue
        full = os.path.join(originals, name)
        width, height = png_size(full)
        with open(full, "rb") as f:
            digest = hashlib.sha256(f.read()).hexdigest()
        mtime = datetime.datetime.fromtimestamp(os.path.getmtime(full), datetime.timezone.utc)
        entries.append({
            "file": os.path.abspath(os.path.join(published or originals, name)),
            "kind": kind,
            "scene": os.path.splitext(name)[0],
            "width": width,
            "height": height,
            "bytes": os.path.getsize(full),
            "sha256": digest,
            "exported_at": mtime.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "build": build,
            "commit": commit,
            "simulator": {"device": device, "runtime": runtime},
            "source": "simulator capture of the sample data reached through Try with sample data",
        })
    if not entries:
        raise SystemExit(f"receipts: no PNG in {originals}")
    kept = []
    if os.path.exists(path):
        with open(path) as f:
            kept = [e for e in json.load(f).get("screenshots", []) if e.get("kind") != kind]
    doc = {"format": 1, "screenshots": kept + entries}
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(doc, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)
    return doc


def main(argv):
    parser = argparse.ArgumentParser(prog="receipts.py")
    sub = parser.add_subparsers(dest="command", required=True)
    e = sub.add_parser("export")
    e.add_argument("raw")
    e.add_argument("out")
    r = sub.add_parser("receipts")
    r.add_argument("originals")
    r.add_argument("path")
    for flag in ("--build", "--commit", "--device", "--runtime"):
        r.add_argument(flag, required=True)
    r.add_argument("--kind", required=True, choices=["iphone", "watch"])
    args = parser.parse_args(argv)
    if args.command == "export":
        export(args.raw, args.out)
    else:
        doc = receipts(args.originals, args.path, args.build, args.commit, args.device, args.runtime, args.kind)
        print(f"receipts: {len(doc['screenshots'])} entries in {args.path}")


if __name__ == "__main__":
    main(sys.argv[1:])
