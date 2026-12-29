"""The newest simulator runtime of a platform, from `xcrun simctl list runtimes available -j` on standard input.

Usage: newest_runtime.py <iOS|watchOS> [--device-type]

Prints its identifier, or nothing when there is none. The version is compared by its numbers, so 26.10 is newer than
26.9. `--device-type` adds a space and one device type the runtime supports, for a Watch: an Ultra if there is one.
Used by ui-test.sh, watch-shots.sh and tools/appstore/export-screenshots.sh.
"""
import itertools
import json
import re
import sys


def version_key(runtime):
    """Orders by version, then build, both by their numbers; the identifier only breaks a tie, the plain one first."""
    parts = runtime["identifier"].split(".")[-1].split("-")[1:]
    numbers = [int(part) for part in itertools.takewhile(str.isdecimal, parts)]
    extra = len(parts) - len(numbers)  # suffixes such as -Internal
    # `version` can carry a patch number that the identifier leaves out.
    numbers = [int(part) for part in re.findall(r"\d+", runtime.get("version") or "")] or numbers
    build = [(int(number), text) for number, text in re.findall(r"(\d+)(\D*)", runtime.get("buildversion") or "")]
    return numbers, build, -extra, runtime["identifier"]


def newest(runtimes, platform):
    """The newest runtime of `platform`, or None. iPhone19 runtimes serve that one device only."""
    fitting = [
        runtime for runtime in runtimes
        if runtime["identifier"].split(".")[-1].startswith(platform + "-") and "iPhone19" not in runtime["identifier"]
    ]
    return max(fitting, key=version_key, default=None)


def device_type(runtime):
    """The last Ultra the runtime supports, else the last device type, else an empty text."""
    types = [kind["identifier"] for kind in runtime.get("supportedDeviceTypes", [])]
    return ([kind for kind in types if "Ultra" in kind] or types or [""])[-1]


def main(arguments):
    if not arguments or arguments[0] not in ("iOS", "watchOS") or arguments[1:] not in ([], ["--device-type"]):
        print("usage: newest_runtime.py <iOS|watchOS> [--device-type]", file=sys.stderr)
        return 2
    runtime = newest(json.load(sys.stdin)["runtimes"], arguments[0])
    if runtime is not None:
        print(" ".join([runtime["identifier"], device_type(runtime)] if arguments[1:] else [runtime["identifier"]]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
