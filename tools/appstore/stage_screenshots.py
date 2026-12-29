#!/usr/bin/env python3
"""Validates a new set of screenshots and only then replaces the previous one (docs/appstore/screenshots.md).

  stage_screenshots.py iphone <attachments dir> <out> --routes FILE --build B --commit C --device D --runtime R
  stage_screenshots.py watch <watch-shots dir> <out> --build B --commit C --device D --runtime R
  stage_screenshots.py plan <out> <copy.json> <work dir>
      Checks the caption and the original of every store scene, prepares <work dir>/<scene>/ for asc-screens
      and prints the scene names.
  stage_screenshots.py frame <framed dir> <out> <copy.json>

iphone, watch and frame build the new files in <out>/.stage.*, check them, then swap them in by renaming. A
failure or a signal before the swap leaves <out> as it was, and a failure inside it puts the old files back.
Each command replaces its own device kind only.

Only the standard library.
"""
import argparse
import contextlib
import hashlib
import importlib.util
import json
import os
import shutil
import signal
import struct
import sys
import tempfile
import zlib

spec = importlib.util.spec_from_file_location(
    "receipts", os.path.join(os.path.dirname(os.path.abspath(__file__)), "receipts.py"))
receipts = importlib.util.module_from_spec(spec)
spec.loader.exec_module(receipts)

# The store pictures, in storefront order. Any other iPhone capture must be an appstore-review-* one.
STORE_SCENES = (
    "appstore-01-map",
    "appstore-02-map-area",
    "appstore-03-days",
    "appstore-04-day",
    "appstore-05-day-details",
    "appstore-06-settings",
    "appstore-07-welcome",
)
REVIEW_PREFIX = "appstore-review-"
WATCH_SCENE = "appstore-watch-01-status"
COMPLICATIONS = ("circular", "corner", "rectangular", "inline")
PHONE_SIZE = (1320, 2868)
WATCH_SIZE = (422, 514)
FRAMED_SIZES = {"iphone-6.9": PHONE_SIZE, "iphone-6.3": (1206, 2622)}


def check_png(path, size=None):
    """Reads the whole file: every chunk complete with its CRC, image data and an end. Returns the colour type."""
    with open(path, "rb") as f:
        data = f.read()
    at, kinds = 8, []
    while data[:8] == receipts.PNG_SIGNATURE and at + 12 <= len(data) and kinds[-1:] != [b"IEND"]:
        length = struct.unpack(">I", data[at:at + 4])[0]
        body = data[at + 4:at + 8 + length]
        if data[at + 8 + length:at + 12 + length] != struct.pack(">I", zlib.crc32(body)):
            break
        kinds.append(body[:4])
        at += 12 + length
    if kinds[:1] != [b"IHDR"] or b"IDAT" not in kinds or kinds[-1] != b"IEND":
        raise ValueError(f"{path} is not a complete PNG")
    found = receipts.png_size(path)
    if size and found != size:
        raise ValueError(f"{path} is {found[0]}x{found[1]}, not {size[0]}x{size[1]}")
    return data[25]


def sha(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


@contextlib.contextmanager
def staging(out):
    os.makedirs(out, exist_ok=True)
    stage = tempfile.mkdtemp(prefix=".stage.", dir=out)
    try:
        yield stage
    finally:
        old = os.path.join(stage, "old")
        # Something still in `old` means a file could not be put back: it is the only copy.
        if os.path.isdir(old) and os.listdir(old):
            print(f"stage_screenshots: previous files are kept in {old}", file=sys.stderr)
        else:
            shutil.rmtree(stage, ignore_errors=True)


def swap(stage, pairs):
    """Renames each staged path onto its final path. All of them, or the old files are put back."""
    old = os.path.join(stage, "old")
    os.mkdir(old)
    for _, final in pairs:
        os.makedirs(os.path.dirname(final), exist_ok=True)
    handlers = {s: signal.signal(s, signal.SIG_IGN) for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)}
    moved = []
    try:
        for index, (new, final) in enumerate(pairs):
            backup = None
            if os.path.lexists(final):
                backup = os.path.join(old, str(index))
                os.rename(final, backup)
            moved.append((new, final, backup))
            os.rename(new, final)
    except BaseException:
        for new, final, backup in reversed(moved):
            if not os.path.lexists(new):
                os.rename(final, new)
            if backup:
                os.rename(backup, final)
        raise
    else:
        shutil.rmtree(old, ignore_errors=True)
    finally:
        for number, handler in handlers.items():
            signal.signal(number, handler)


def stage_receipts(stage, out, originals, kind, args):
    staged, final = os.path.join(stage, "receipts.json"), os.path.join(out, "receipts.json")
    if os.path.exists(final):
        shutil.copyfile(final, staged)
    receipts.receipts(originals, staged, args.build, args.commit, args.device, args.runtime, kind,
                      published=os.path.join(out, "originals", kind))
    return staged, final


def iphone(args):
    out = os.path.abspath(args.out)
    with staging(out) as stage:
        originals = os.path.join(stage, "originals")
        names = [os.path.splitext(n)[0] for n in receipts.export(args.attachments, originals)]
        missing = [s for s in STORE_SCENES if s not in names]
        if missing:
            raise ValueError("missing store scenes: " + ", ".join(missing))
        unknown = [n for n in names if n not in STORE_SCENES and not n.startswith(REVIEW_PREFIX)]
        if unknown:
            raise ValueError("unknown scenes: " + ", ".join(unknown))
        for name in names:
            check_png(os.path.join(originals, name + ".png"), PHONE_SIZE if name in STORE_SCENES else None)
        routes = os.path.join(stage, "sample-routes.txt")
        shutil.copyfile(args.routes, routes)
        swap(stage, [(originals, os.path.join(out, "originals", "iphone")),
                     (routes, os.path.join(out, "sample-routes.txt")),
                     stage_receipts(stage, out, originals, "iphone", args)])


def watch(args):
    out = os.path.abspath(args.out)
    with staging(out) as stage:
        originals, complications = os.path.join(stage, "originals"), os.path.join(stage, "complications")
        os.mkdir(originals)
        os.mkdir(complications)
        status = os.path.join(originals, WATCH_SCENE + ".png")
        shutil.copyfile(os.path.join(args.shots, "design-watch-tracking.png"), status)
        check_png(status, WATCH_SIZE)
        for family in COMPLICATIONS:
            name = f"design-complication-{family}.png"
            shutil.copyfile(os.path.join(args.shots, name), os.path.join(complications, name))
            check_png(os.path.join(complications, name))
        swap(stage, [(originals, os.path.join(out, "originals", "watch")),
                     (complications, os.path.join(out, "complications")),
                     stage_receipts(stage, out, originals, "watch", args)])


def captions(path):
    with open(path) as f:
        scenes = json.load(f)["scenes"]
    found = {}
    for scene in STORE_SCENES:
        caption = scenes.get(scene, {}).get("en-GB")
        if not isinstance(caption, dict) or not all(
                isinstance(caption.get(k), str) and caption[k].strip() for k in ("title", "subtitle")):
            raise ValueError(f"no en-GB caption for {scene} in {path}")
        found[scene] = caption
    return found


def plan(args):
    found = captions(args.copy)
    originals = {s: os.path.join(args.out, "originals", "iphone", s + ".png") for s in STORE_SCENES}
    for path in originals.values():
        check_png(path, PHONE_SIZE)
    for scene, path in originals.items():
        source = os.path.join(args.work, scene, "source", "iphone")
        os.makedirs(source)
        shutil.copyfile(path, os.path.join(source, scene + ".png"))
        with open(os.path.join(args.work, scene, "copy.json"), "w") as f:
            json.dump({"en-GB": found[scene]}, f)
        print(scene)


def frame(args):
    out = os.path.abspath(args.out)
    found = captions(args.copy)
    with staging(out) as stage:
        entries = []
        for folder, size in FRAMED_SIZES.items():
            os.mkdir(os.path.join(stage, folder))
            for scene in STORE_SCENES:
                name = scene + ".png"
                staged = os.path.join(stage, folder, name)
                shutil.copyfile(os.path.join(args.framed, folder, name), staged)
                if check_png(staged, size) in (4, 6):
                    raise ValueError(f"{folder}/{name} has an alpha channel")
                original = os.path.join(out, "originals", "iphone", name)
                entries.append({"file": os.path.join(out, "framed", folder, name), "set": folder, "scene": scene,
                                "width": size[0], "height": size[1], "sha256": sha(staged),
                                "caption": found[scene], "original": original, "original_sha256": sha(original)})
        manifest, copy = os.path.join(stage, "manifest.json"), os.path.join(stage, "copy.json")
        with open(manifest, "w") as f:
            json.dump({"format": 1, "screenshots": entries}, f, indent=2)
        shutil.copyfile(args.copy, copy)
        swap(stage, [(os.path.join(stage, folder), os.path.join(out, "framed", folder)) for folder in FRAMED_SIZES]
             + [(manifest, os.path.join(out, "framed", "manifest.json")), (copy, os.path.join(out, "copy.json"))])
    print(f"stage_screenshots: {len(entries)} framed pictures checked; manifest at {out}/framed/manifest.json")


def main(argv):
    parser = argparse.ArgumentParser(prog="stage_screenshots.py")
    sub = parser.add_subparsers(dest="command", required=True)
    for command, run, positional in (("iphone", iphone, ("attachments", "out")), ("watch", watch, ("shots", "out")),
                                     ("plan", plan, ("out", "copy", "work")),
                                     ("frame", frame, ("framed", "out", "copy"))):
        p = sub.add_parser(command)
        p.set_defaults(run=run)
        for name in positional:
            p.add_argument(name)
        if command in ("iphone", "watch"):
            for flag in ("--build", "--commit", "--device", "--runtime"):
                p.add_argument(flag, required=True)
        if command == "iphone":
            p.add_argument("--routes", required=True)
    args = parser.parse_args(argv)
    try:
        args.run(args)
    except (OSError, ValueError, KeyError) as error:
        sys.exit(f"stage_screenshots: {error}")


if __name__ == "__main__":
    main(sys.argv[1:])
