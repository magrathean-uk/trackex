#!/usr/bin/env python3
# Source: teslatlas-service (app/Scripts/generate-third-party-legal.py), AGPL-3.0-only, adapted: a SwiftPM
# app inventory plus a separate cargo hub inventory, licence texts deduplicated by hash.
"""Generate the third-party licence inventories for the app and the hub.

Two inventories, each a CycloneDX 1.5 SBOM plus a notices file with the full
licence texts:

- App (bundled in TrackexUI): the SwiftPM pins in Package.resolved. Licence
  files are read from git at the exact pinned revision in a local SwiftPM
  checkout under $CLEAN_DEV_BUILDS/trackex (scripts/swift-test.sh creates one).
- Hub (docs/legal/): the normal (not dev or build) dependency closure of
  trackex-hub from hub/Cargo.lock, for the hub's release targets. Licence files
  are read from the crate sources in the local cargo registry.

Nothing is fetched: cargo runs with --offline and SwiftPM checkouts are only
read. A missing source, an unknown licence or an empty licence file is an error
(fail closed), never a guess.

Usage:
  python3 scripts/generate-third-party-legal.py --write
  python3 scripts/generate-third-party-legal.py --check
Environment:
  TRACKEX_LEGAL_SPM_ROOTS  extra SwiftPM scratch directories to search (os.pathsep separated)
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

PROJECT_ROOT = Path(__file__).resolve().parents[1]
PACKAGE_RESOLVED = Path("Package.resolved")
# The app target's own remote packages (project.yml) are resolved by Xcode, not by Package.swift: their exact
# versions are read from the package state scripts/build-apps.sh leaves under $CLEAN_DEV_BUILDS/trackex.
XCODE_PACKAGE_STATE = Path("xcode-packages/workspace-state.json")
PROJECT_SPEC = Path("project.yml")
# Magrathean's own packages: not third-party, so not listed.
OWN_PACKAGES = {"magrathean-telemetry"}
HUB_MANIFEST = Path("hub/Cargo.toml")
HUB_LOCK = Path("hub/Cargo.lock")
APP_SBOM = Path("Sources/TrackexUI/Resources/ThirdPartySBOM.json")
APP_NOTICES = Path("Sources/TrackexUI/Resources/ThirdPartyNotices.md")
HUB_SBOM = Path("docs/legal/hub-third-party-sbom.json")
HUB_NOTICES = Path("docs/legal/hub-third-party-notices.md")

# The hub ships for these targets (VPS and the public packages); the closure is their union.
HUB_TARGETS = (
    "aarch64-apple-darwin",
    "aarch64-unknown-linux-gnu",
    "aarch64-unknown-linux-musl",
    "x86_64-apple-darwin",
    "x86_64-unknown-linux-gnu",
    "x86_64-unknown-linux-musl",
)

# SwiftPM packages declare no licence, so each pin needs an entry here. The text is
# still read from the package itself and must carry the family's marker.
APP_LICENCES = {
    "grdb.swift": "MIT",
    "sentry-cocoa": "MIT",
}
LICENCE_MARKERS = {
    "MIT": "Permission is hereby granted, free of charge",
    "Apache-2.0": "Apache License",
    "BSD-3-Clause": "Redistribution and use in source and binary forms",
}

# Crates whose published source ships no licence file. Each entry is checked against the
# declared licence; the text comes from LICENSES/ and the notice says so. Any other crate
# without a licence file fails the run.
CRATE_FALLBACKS = {
    ("yasna", "0.5.2"): ("MIT OR Apache-2.0", "Apache-2.0", Path("LICENSES/Apache-2.0.txt")),
}

NOTICE_NAME = re.compile(
    r"^(?:licen[cs]e|copying|notice|copyright|unlicense|third[_-]party[_-]notices)(?:[._-].*)?$", re.IGNORECASE
)
CYCLONEDX_SCHEMA = "http://cyclonedx.org/schema/bom-1.5.schema.json"


class LegalGenerationError(RuntimeError):
    """The inventory cannot be reproduced safely."""


@dataclass(frozen=True)
class Notice:
    label: str
    text: str
    sha256: str


@dataclass(frozen=True)
class Component:
    name: str
    version: str
    licence: str
    repository: str | None
    purl: str
    source: str
    notices: tuple[Notice, ...]
    # Extra SBOM properties as (name, value) pairs, and the purls of the components this one depends on
    # (None: the inventory does not record relationships).
    properties: tuple[tuple[str, str], ...] = ()
    depends_on: tuple[str, ...] | None = None


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def notice_text(raw: bytes, what: str) -> str:
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as error:
        raise LegalGenerationError(f"{what} is not UTF-8") from error
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    # House style allows no em dash in Markdown; only sentry-cocoa's notice headings use one.
    text = text.replace("\u2014", "-")
    if not text.strip():
        raise LegalGenerationError(f"{what} is empty")
    return text


def make_notice(label: str, raw: bytes, what: str) -> Notice:
    return Notice(label=label, text=notice_text(raw, what), sha256=sha256_bytes(raw))


# App: SwiftPM


def spm_roots() -> list[Path]:
    roots = [Path(p) for p in os.environ.get("TRACKEX_LEGAL_SPM_ROOTS", "").split(os.pathsep) if p]
    builds = os.environ.get("CLEAN_DEV_BUILDS")
    if builds:
        base = Path(builds) / "trackex"
        roots += [base / "spm", base / "xcode-packages", base / "spm-bench"]
    return roots


def git(repo: Path, *args: str) -> bytes:
    result = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, check=False)
    if result.returncode != 0:
        raise LegalGenerationError(f"git {' '.join(args)} failed in {repo}")
    return result.stdout


def has_commit(repo: Path, revision: str) -> bool:
    result = subprocess.run(
        ["git", "-C", str(repo), "cat-file", "-e", f"{revision}^{{commit}}"], capture_output=True, check=False
    )
    return result.returncode == 0


def find_spm_repository(repo_name: str, revision: str, roots: list[Path]) -> Path:
    for root in roots:
        candidates = [root / "checkouts" / repo_name]
        repositories = root / "repositories"
        if repositories.is_dir():
            candidates += sorted(repositories.glob(f"{repo_name}-*"))
        for candidate in candidates:
            if candidate.is_dir() and has_commit(candidate, revision):
                return candidate
    raise LegalGenerationError(
        f"no SwiftPM checkout of {repo_name} at {revision}; run scripts/swift-test.sh first "
        "(it resolves into $CLEAN_DEV_BUILDS/trackex/spm) or set TRACKEX_LEGAL_SPM_ROOTS"
    )


def xcode_pins() -> list[dict]:
    """Remote packages Xcode resolved for the app target, as Package.resolved-style pins."""
    builds = os.environ.get("CLEAN_DEV_BUILDS")
    if not builds:
        raise LegalGenerationError("CLEAN_DEV_BUILDS is not set; the app's Xcode packages are read from it")
    path = Path(builds) / "trackex" / XCODE_PACKAGE_STATE
    try:
        state = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise LegalGenerationError(f"cannot read {path}; run scripts/build-apps.sh first: {error}") from error
    container = state.get("object") if isinstance(state, dict) else None
    dependencies = container.get("dependencies") if isinstance(container, dict) else None
    if not isinstance(dependencies, list) or not dependencies:
        raise LegalGenerationError(f"{path} lists no dependencies; run scripts/build-apps.sh again")
    pins = []
    for dependency in dependencies:
        ref = dependency.get("packageRef") if isinstance(dependency, dict) else None
        if not isinstance(ref, dict) or not isinstance(ref.get("identity"), str) or not ref["identity"]:
            raise LegalGenerationError(f"{path} has a dependency without a package identity")
        if ref.get("kind") not in (None, "remoteSourceControl"):
            continue
        details = dependency.get("state")
        checkout = details.get("checkoutState") if isinstance(details, dict) else None
        if not isinstance(checkout, dict):
            raise LegalGenerationError(f"{path}: {ref['identity']} has no checkout state")
        pins.append({
            "identity": ref["identity"],
            "location": ref.get("location"),
            "state": {"version": checkout.get("version"), "revision": checkout.get("revision")},
        })
    return pins


def project_pins(project_root: Path) -> dict[str, str]:
    """The exact versions of the app's own remote packages in project.yml, by SwiftPM identity."""
    try:
        text = (project_root / PROJECT_SPEC).read_text(encoding="utf-8")
    except (OSError, ValueError) as error:
        raise LegalGenerationError(f"cannot read {PROJECT_SPEC}: {error}") from error
    section = re.search(r"(?ms)^packages:[ \t]*\n(.*?)(?=^[^\s#]|\Z)", text)
    if section is None:
        raise LegalGenerationError(f"{PROJECT_SPEC} has no packages section")
    pins = {}
    for block in re.split(r"(?m)^  (?=[^\s#])", section.group(1)):
        url = re.search(r"(?m)^    url:[ \t]*(\S+)", block)
        if url is None:
            continue  # a local package
        identity = url.group(1).strip("'\"").rstrip("/").split("/")[-1].removesuffix(".git").casefold()
        version = re.search(r"(?m)^    exactVersion:[ \t]*['\"]?([^\s'\"#]+)", block)
        if version is None:
            raise LegalGenerationError(f"{PROJECT_SPEC}: {identity} needs an exactVersion")
        if identity in pins:
            raise LegalGenerationError(f"{PROJECT_SPEC} names {identity} twice")
        pins[identity] = version.group(1)
    return pins


def pins_by_identity(pins: list, source: str) -> dict[str, dict]:
    result: dict[str, dict] = {}
    for pin in pins:
        identity = pin.get("identity") if isinstance(pin, dict) else None
        if not isinstance(identity, str) or not identity:
            raise LegalGenerationError(f"{source} has a pin without an identity")
        if identity.casefold() in result:
            raise LegalGenerationError(f"{source} lists {identity} twice")
        state = pin.get("state")
        if not isinstance(state, dict) or not all(
            isinstance(v, str) and v for v in (pin.get("location"), state.get("version"), state.get("revision"))
        ):
            raise LegalGenerationError(f"pin {identity!r} in {source} needs an exact version and revision")
        result[identity.casefold()] = pin
    return result


def pin_key(pin: dict) -> tuple[str, str, str]:
    location = pin["location"].rstrip("/").removesuffix(".git").casefold()
    return location, pin["state"]["version"], pin["state"]["revision"]


def merged_pins(project_root: Path) -> list[dict]:
    """Package.resolved and Xcode's state as one pin per identity; they and project.yml must agree."""
    try:
        resolved = json.loads((project_root / PACKAGE_RESOLVED).read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise LegalGenerationError(f"cannot read {PACKAGE_RESOLVED}: {error}") from error
    pins = resolved.get("pins") if isinstance(resolved, dict) else None
    if not isinstance(pins, list) or not pins:
        raise LegalGenerationError(f"{PACKAGE_RESOLVED} has no pins")
    merged = pins_by_identity(pins, str(PACKAGE_RESOLVED))
    xcode = pins_by_identity(xcode_pins(), "the Xcode package state")
    for identity, version in project_pins(project_root).items():
        found = xcode.get(identity)
        if found is None:
            raise LegalGenerationError(f"the Xcode package state lacks {identity}, which {PROJECT_SPEC} pins")
        if found["state"]["version"] != version:
            raise LegalGenerationError(
                f"the Xcode package state has {identity} {found['state']['version']}, {PROJECT_SPEC} pins {version}"
            )
    for identity, pin in xcode.items():
        if identity in merged and pin_key(merged[identity]) != pin_key(pin):
            raise LegalGenerationError(f"{identity} differs between {PACKAGE_RESOLVED} and the Xcode package state")
        merged.setdefault(identity, pin)
    missing = sorted(set(APP_LICENCES) - set(merged))
    if missing:
        raise LegalGenerationError(f"required app dependencies are missing: {', '.join(missing)}")
    return [pin for identity, pin in merged.items() if identity not in OWN_PACKAGES]


def app_components(project_root: Path, roots: list[Path]) -> list[Component]:
    components = []
    for pin in merged_pins(project_root):
        identity, location = pin["identity"], pin["location"]
        version, revision = pin["state"]["version"], pin["state"]["revision"]
        licence = APP_LICENCES.get(identity)
        if licence is None:
            raise LegalGenerationError(f"no licence recorded for SwiftPM package {identity}; add it to APP_LICENCES")
        repo_name = location.rstrip("/").split("/")[-1].removesuffix(".git")
        repo = find_spm_repository(repo_name, revision, roots)
        files = sorted(
            (n for n in git(repo, "ls-tree", "--name-only", revision).decode("utf-8").splitlines()
             if NOTICE_NAME.fullmatch(n)),
            key=str.casefold,
        )
        notices = tuple(
            make_notice(n, git(repo, "show", f"{revision}:{n}"), f"{n} of {repo_name} {version}") for n in files
        )
        if not notices:
            raise LegalGenerationError(f"no LICENSE/COPYING/NOTICE file in {repo_name} {version}")
        check_marker(repo_name, licence, notices)
        owner_repo = "/".join(location.rstrip("/").removesuffix(".git").split("/")[-2:])
        components.append(Component(
            name=repo_name,
            version=version,
            licence=licence,
            repository=location,
            purl=f"pkg:swift/github.com/{owner_repo}@{version}",
            source=f"SwiftPM pin {identity}, revision {revision}",
            notices=notices,
        ))
    return sorted(components, key=lambda c: (c.name.casefold(), c.version))


def check_marker(name: str, licence: str, notices: tuple[Notice, ...]) -> None:
    marker = LICENCE_MARKERS.get(licence)
    if marker is None:
        raise LegalGenerationError(f"no text marker for licence {licence} ({name})")
    if not any(marker in n.text for n in notices):
        raise LegalGenerationError(f"{name}: licence files do not read as {licence}")


# Hub: cargo


def cargo_metadata(project_root: Path, target: str) -> dict:
    command = [
        "cargo", "metadata", "--offline", "--locked", "--format-version", "1",
        "--manifest-path", str(project_root / HUB_MANIFEST), "--filter-platform", target,
    ]
    result = subprocess.run(command, capture_output=True, text=True, check=False)
    if result.returncode != 0:
        detail = result.stderr.strip().splitlines()[-1:] or ["no output"]
        raise LegalGenerationError(f"cargo metadata for {target} failed: {detail[0]}")
    try:
        return json.loads(result.stdout)
    except ValueError as error:
        raise LegalGenerationError("cargo metadata did not return JSON") from error


def normal_closure(metadata: dict) -> set[str]:
    resolve = metadata.get("resolve") or {}
    root = resolve.get("root")
    nodes = {n["id"]: n for n in resolve.get("nodes") or [] if isinstance(n, dict) and "id" in n}
    if root not in nodes:
        raise LegalGenerationError("cargo metadata has no resolved root")
    packages = {p["id"]: p for p in metadata.get("packages") or [] if isinstance(p, dict) and "id" in p}
    closure: set[str] = set()
    pending = [root]
    while pending:
        package_id = pending.pop()
        if package_id in closure:
            continue
        node = nodes.get(package_id)
        if node is None:
            raise LegalGenerationError(f"cargo resolve is missing {package_id}")
        closure.add(package_id)
        # A procedural macro runs in the compiler only; what it depends on is not in the binary unless
        # something else needs it, so the walk stops at the proc-macro edge.
        if package_id in packages and is_proc_macro(packages[package_id]):
            continue
        for dep in node.get("deps") or []:
            # A normal dependency has kind null; dev and build edges never reach the binary.
            if any(k.get("kind") is None for k in dep.get("dep_kinds") or [] if isinstance(k, dict)):
                pending.append(dep["pkg"])
    closure.discard(root)
    return closure


def is_proc_macro(package: dict) -> bool:
    kinds = [k for t in package.get("targets") or [] for k in t.get("kind") or []]
    return "proc-macro" in kinds and "lib" not in kinds


def normal_edges(metadata: dict) -> dict[str, set[str]]:
    """The normal (not dev or build) dependency edges of every resolved node."""
    resolve = metadata.get("resolve") or {}
    edges: dict[str, set[str]] = {}
    for node in resolve.get("nodes") or []:
        if isinstance(node, dict) and "id" in node:
            edges[node["id"]] = {
                dep["pkg"] for dep in node.get("deps") or []
                if any(k.get("kind") is None for k in dep.get("dep_kinds") or [] if isinstance(k, dict))
            }
    return edges


def bundled_sqlite_version(package: dict) -> str:
    """The SQLite release libsqlite3-sys compiles into the binary, read from its bundled header."""
    header = Path(package["manifest_path"]).parent / "sqlite3" / "sqlite3.h"
    try:
        found = re.search(r'^#define SQLITE_VERSION\s+"([0-9][0-9.]*)"', header.read_text(encoding="utf-8"), re.M)
    except OSError as error:
        raise LegalGenerationError(f"cannot read the bundled SQLite header of {package['name']}: {error}") from error
    if found is None:
        raise LegalGenerationError(f"{header} names no SQLITE_VERSION")
    return found.group(1)


def crate_notices(package: dict, project_root: Path) -> tuple[Notice, ...]:
    name, version = package["name"], package["version"]
    package_root = Path(package["manifest_path"]).parent.resolve(strict=True)
    selected: list[Path] = []
    licence_file = package.get("license_file")
    if licence_file:
        selected.append((package_root / licence_file).resolve())
    selected += sorted((p for p in package_root.iterdir() if NOTICE_NAME.fullmatch(p.name)), key=lambda p: p.name.casefold())
    notices, seen = [], set()
    for path in selected:
        real = path.resolve()
        if real in seen:
            continue
        seen.add(real)
        if not real.is_relative_to(package_root):
            raise LegalGenerationError(f"licence file escapes the source of {name} {version}")
        if not real.is_file():
            continue
        what = f"{path.name} of {name} {version}"
        notices.append(make_notice(real.relative_to(package_root).as_posix(), real.read_bytes(), what))
    if notices:
        return tuple(notices)
    fallback = CRATE_FALLBACKS.get((name, version))
    if fallback is None:
        raise LegalGenerationError(f"no LICENSE/COPYING/NOTICE file for hub dependency {name} {version}")
    declared, elected, text_path = fallback
    if package.get("license") != declared:
        raise LegalGenerationError(f"{name} {version} now declares {package.get('license')!r}; update CRATE_FALLBACKS")
    try:
        raw = (project_root / text_path).read_bytes()
    except OSError as error:
        raise LegalGenerationError(f"cannot read {text_path}: {error}") from error
    label = f"{text_path.as_posix()} ({elected} elected from {declared}; the crate ships no licence file)"
    return (make_notice(label, raw, f"fallback text for {name} {version}"),)


def hub_components(project_root: Path) -> list[Component]:
    packages: dict[str, dict] = {}
    closure: set[str] = set()
    edges: dict[str, set[str]] = {}
    for target in HUB_TARGETS:
        metadata = cargo_metadata(project_root, target)
        packages.update({p["id"]: p for p in metadata.get("packages") or []})
        closure |= normal_closure(metadata)
        for package_id, targets in normal_edges(metadata).items():
            edges.setdefault(package_id, set()).update(targets)
    shipped = {i for i in closure if i in packages and not is_proc_macro(packages[i])}
    purl = lambda i: f"pkg:cargo/{packages[i]['name']}@{packages[i]['version']}"  # noqa: E731
    components = []
    for package_id in closure:
        package = packages.get(package_id)
        if package is None:
            raise LegalGenerationError(f"cargo metadata lacks package {package_id}")
        if is_proc_macro(package):
            continue  # runs in the compiler only; none of its code is in the binary
        licence = package.get("license")
        if not licence:
            raise LegalGenerationError(f"hub dependency {package['name']} {package['version']} declares no licence")
        source = package.get("source") or ""
        if not source.startswith("registry+"):
            raise LegalGenerationError(f"hub dependency {package['name']} is not from a registry: {source or 'path'}")
        components.append(Component(
            name=package["name"],
            version=package["version"],
            licence=licence,
            repository=package.get("repository"),
            purl=f"pkg:cargo/{package['name']}@{package['version']}",
            source="crates.io",
            notices=crate_notices(package, project_root),
            properties=(("trackex:bundled-sqlite-version", bundled_sqlite_version(package)),)
            if package["name"] == "libsqlite3-sys" else (),
            depends_on=tuple(sorted(purl(d) for d in edges.get(package_id, set()) & shipped)),
        ))
    return sorted(components, key=lambda c: (c.name.casefold(), c.version))


# Rendering


def spdx_expression(licence: str) -> str | None:
    """`licence` as an SPDX expression when it combines licences (cargo's old `A/B` meaning `A OR B`), else None."""
    text = " ".join(licence.replace("/", " OR ").split())
    return text if re.search(r"\s(?:AND|OR|WITH)\s", f" {text} ") else None


def render_sbom(product: str, scope: str, lock_name: str, lock_sha256: str, components: list[Component],
                include_text: bool) -> bytes:
    def entry(c: Component) -> dict:
        licence: dict = {"name": c.licence}
        if include_text:
            licence["text"] = {"contentType": "text/plain", "content": "\n\n".join(n.text.rstrip("\n") for n in c.notices)}
        # A compound declaration is an SPDX expression, not the name of one licence; the inventory that carries
        # licence texts keeps the name, since an expression cannot hold the text.
        expression = None if include_text else spdx_expression(c.licence)
        result = {
            "bom-ref": c.purl,
            "type": "library",
            "name": c.name,
            "version": c.version,
            "purl": c.purl,
            "licenses": [{"expression": expression}] if expression else [{"license": licence}],
            "properties": [
                {"name": "trackex:source", "value": c.source},
                {"name": "trackex:licence-files", "value": "; ".join(n.label for n in c.notices)},
                {"name": "trackex:licence-sha256", "value": "; ".join(n.sha256 for n in c.notices)},
                *({"name": name, "value": value} for name, value in c.properties),
            ],
        }
        if c.repository:
            result["externalReferences"] = [{"type": "vcs", "url": c.repository}]
        return result

    document = {
        "$schema": CYCLONEDX_SCHEMA,
        "bomFormat": "CycloneDX",
        "specVersion": "1.5",
        "version": 1,
        "metadata": {
            "component": {"name": product, "type": "application", "licenses": [{"license": {"id": "AGPL-3.0-only"}}]},
            "properties": [
                {"name": "trackex:scope", "value": scope},
                {"name": f"trackex:{lock_name}-sha256", "value": lock_sha256},
                {"name": "trackex:generator", "value": "scripts/generate-third-party-legal.py"},
            ],
        },
        "components": [entry(c) for c in components],
    }
    if any(c.depends_on is not None for c in components):
        document["dependencies"] = [{"ref": c.purl, "dependsOn": list(c.depends_on or ())} for c in components]
    return (json.dumps(document, indent=2, sort_keys=True, ensure_ascii=False) + "\n").encode("utf-8")


def fence_for(text: str) -> str:
    longest = max((len(m) for m in re.findall(r"`+", text)), default=0)
    return "`" * max(3, longest + 1)


def render_notices(title: str, intro: list[str], components: list[Component]) -> bytes:
    lines = [f"# {title}", "", *intro, "", "Generated by `scripts/generate-third-party-legal.py --write`; do not edit.", "",
             "## Components", ""]
    texts: dict[str, Notice] = {}
    users: dict[str, list[str]] = {}
    for c in components:
        refs = []
        for n in c.notices:
            texts.setdefault(n.sha256, n)
            users.setdefault(n.sha256, []).append(f"{c.name} {c.version}")
            refs.append(f"{n.label} (text {n.sha256[:12]})")
        repo = f", {c.repository}" if c.repository else ""
        lines.append(f"- {c.name} {c.version}: {c.licence}{repo}. Licence files: {'; '.join(refs)}.")
    lines += ["", "## Licence texts", ""]
    for sha in sorted(texts, key=lambda s: (users[s][0].casefold(), s)):
        n = texts[sha]
        fence = fence_for(n.text)
        lines += [f"### Text {sha[:12]}", "", f"SHA-256 {sha}. Used by: {', '.join(users[sha])}.", "",
                  f"{fence}text", n.text.rstrip("\n"), fence, ""]
    return ("\n".join(lines).rstrip("\n") + "\n").encode("utf-8")


def generated_documents(project_root: Path, roots: list[Path] | None = None) -> dict[Path, bytes]:
    def lock_hash(path: Path) -> str:
        try:
            return sha256_bytes((project_root / path).read_bytes())
        except OSError as error:
            raise LegalGenerationError(f"cannot read {path}: {error}") from error

    app = app_components(project_root, spm_roots() if roots is None else roots)
    hub = hub_components(project_root)
    resolved_sha, lock_sha = lock_hash(PACKAGE_RESOLVED), lock_hash(HUB_LOCK)
    return {
        APP_SBOM: render_sbom("Trackex", "SwiftPM packages linked into the iPhone app and its Watch app",
                              "package-resolved", resolved_sha, app, include_text=True),
        APP_NOTICES: render_notices("Trackex app third-party notices", [
            "Every open-source package linked into the Trackex iPhone app and its Watch app, with its licence text",
            "as it appears in the package at the pinned revision (`Package.resolved`).",
        ], app),
        HUB_SBOM: render_sbom("Trackex hub", "normal dependency closure of trackex-hub for " + ", ".join(HUB_TARGETS),
                              "cargo-lock", lock_sha, hub, include_text=False),
        HUB_NOTICES: render_notices("Trackex hub third-party notices", [
            "Every crate compiled into the `trackex-hub` binary (the normal dependency closure in",
            "`hub/Cargo.lock` for " + ", ".join(f"`{t}`" for t in HUB_TARGETS) + "),",
            "with the licence files from each crate's published source. Identical texts appear once.",
            "Development, build-only and procedural-macro crates run only at compile time, are not part",
            "of the binary and are not listed.",
            "rusqlite builds the SQLite library into the binary; SQLite itself is in the public domain.",
        ], hub),
    }


def write_atomically(path: Path, content: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as handle:
        handle.write(content)
    os.chmod(handle.name, 0o644)
    os.replace(handle.name, path)


def main(arguments: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--write", action="store_true", help="rewrite the generated files")
    action.add_argument("--check", action="store_true", help="fail if a generated file is missing or stale")
    parser.add_argument("--root", type=Path, default=PROJECT_ROOT, help=argparse.SUPPRESS)
    parsed = parser.parse_args(arguments)
    root = parsed.root.resolve()
    try:
        documents = generated_documents(root)
    except LegalGenerationError as error:
        print(f"third-party legal generation failed: {error}", file=sys.stderr)
        return 1
    if parsed.write:
        for path, content in documents.items():
            write_atomically(root / path, content)
            print(f"wrote {path} ({len(content)} bytes)")
        return 0
    stale = []
    for path, expected in documents.items():
        try:
            if (root / path).read_bytes() != expected:
                stale.append(f"stale: {path}")
        except OSError:
            stale.append(f"missing: {path}")
    if stale:
        print("\n".join(stale), file=sys.stderr)
        print("run scripts/generate-third-party-legal.py --write", file=sys.stderr)
        return 1
    print(f"third-party legal files are current ({len(documents)} files)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
