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


def release(old, new, project):
    if new == old:
        return ""
    if new < old:
        raise ValueError("Refusing a hub version downgrade")
    value = ".".join(map(str, new))
    files = project["releases"].get(value)
    if files is not None:
        if len(files) != 4 or sum(f["packagetype"] == "bdist_wheel" for f in files) != 3 or sum(
            f["packagetype"] == "sdist" for f in files
        ) != 1:
            raise ValueError("Incomplete PyPI release. Check the original artefacts before resuming.")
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
