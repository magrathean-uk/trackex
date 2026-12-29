"""Decide whether a push to main introduced a new stable hub version."""
import json
import re
import sys
import tomllib
from pathlib import Path
from urllib.request import urlopen


def version(manifest):
    package = tomllib.loads(manifest)["package"]
    value = package["version"]
    if package["name"] != "trackex-hub" or not re.fullmatch(
        r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}", value
    ):
        raise ValueError("Expected trackex-hub with a stable x.y.z version")
    return tuple(map(int, value.split(".")))


def platform(filename, value):
    """The release slot a file fills, or None when it fills none."""
    if filename == f"trackex_hub-{value}.tar.gz":
        return "sdist"
    prefix, suffix = f"trackex_hub-{value}-py3-none-", ".whl"
    if not filename.startswith(prefix) or not filename.endswith(suffix):
        return None
    tags = filename[len(prefix) : -len(suffix)].split(".")
    if all(t.startswith("macosx_") for t in tags) and any(t.endswith("_universal2") for t in tags):
        return "macOS universal2"
    for arch in ("x86_64", "aarch64"):
        if all(re.fullmatch(rf"(?:manylinux|musllinux)[0-9_]*_{arch}", t) for t in tags) and any(
            t.startswith("manylinux") for t in tags
        ):
            return f"Linux {arch}"
    return None


EXPECTED = ("Linux aarch64", "Linux x86_64", "macOS universal2", "sdist")


def release(old, new, project):
    if new == old:
        return ""
    if new < old:
        raise ValueError("Refusing a hub version downgrade")
    value = ".".join(map(str, new))
    files = project["releases"].get(value)
    if files is not None:
        found = []
        for f in files:
            slot = platform(f["filename"], value)
            kind = "sdist" if slot == "sdist" else "bdist_wheel"
            found.append(slot if slot and f["packagetype"] == kind else f"unexpected {f['filename']}")
        if sorted(found) != sorted(EXPECTED):
            missing = [slot for slot in EXPECTED if slot not in found]
            extra = sorted(slot for slot in set(found) if slot not in EXPECTED or found.count(slot) > 1)
            raise ValueError(
                f"Incomplete PyPI release (missing: {', '.join(missing) or 'none'}; unexpected or "
                f"duplicated: {', '.join(extra) or 'none'}). Check the original artefacts before resuming."
            )
        return ""
    latest = tuple(map(int, project["info"]["version"].split(".")))
    if new <= latest:
        raise ValueError("The new version must exceed the current PyPI release")
    return value


if __name__ == "__main__":
    old = version(Path(sys.argv[1]).read_text())
    new = version(Path("hub/Cargo.toml").read_text())
    result = ""
    if new != old:
        with urlopen("https://pypi.org/pypi/trackex-hub/json", timeout=30) as response:
            result = release(old, new, json.load(response))
    print(f"version={result}")
