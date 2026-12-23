# Release channel evidence

What each release channel actually carries, compared on 19 December 2026 against this repository (issues #276 and #280). It records only what was observed. Where a receipt is not available the row says so, and a gap here bars promoting that channel. Nothing was signed, uploaded or changed in any external repository. The packages were downloaded from PyPI and run against synthetic databases only.

## Hub on PyPI

Source of each package: the public sdist. "Matches" means every file under `src/`, `migrations/`, `Cargo.toml` and `Cargo.lock` (63 files) is byte-identical to `hub/` at that private commit.

| Version | Uploaded (UTC) | macOS wheel SHA-256 | Schema it writes | Source commit it matches | Binary checked |
| --- | --- | --- | --- | --- | --- |
| 1.0.0 | 2026-11-29 | `13cc6b87…ee386d2d` | 10 | the private tag `v1.0.0` is `88e38223`; not compared file by file | `trackex-hub 1.0.0`; a new database reports schema 10 |
| 1.0.2 | 2026-12-10 | `70c220d7…08d20` | 19 | `e8805e6d` (63 of 63 files). Not the commit that set the number, `a9ed6575`, which differs in 38 files | `trackex-hub 1.0.2`; a new database reports schema 19 |
| 1.1.0 | 2026-12-15 | `aba372ed…b457` | 19 | `fa96604d` (63 of 63 files) | `trackex-hub 1.1.0`; a new database reports schema 19 |

The full SHA-256 values of the wheels and sdists are in the PyPI file list for each version. PyPI 1.0.1 was not requested.

The migration files 0001 to 0019 in the 1.0.2 and 1.1.0 sdists are byte-identical to `hub/migrations/` on main, as 0001 to 0010 are in the 1.0.0 sdist. The 1.0.2 release notes say schema 19, so they are correct; the schema 17 mentioned in the issue was an intermediate step that no package shipped.

**Resolved in the tree, not yet published: the version number 1.1.0 was already taken.** Main now says `1.2.0` (schema 20), set for release but not tagged, published or uploaded; PyPI has no 1.2.0 yet. What follows is the state before that change.

**Blocker as observed: 1.1.0 was already taken.** Main's `hub/Cargo.toml` says `1.1.0` and has migration 0020 (the store mark, schema 20), but the published 1.1.0 stops at schema 19 and its source is `fa96604d`. This tree's hub differs from that package in 18 files. A published PyPI version cannot be replaced, so a candidate built from this tree under that number would be a different program with the same name, and PyPI would refuse the upload. The candidate needs a new version number (the owner's decision; this change did not touch any version). Until then, the candidate used here reports `trackex-hub 1.1.0`, and the evidence below separates "1.1.0 from PyPI" from "candidate" by its schema.

## Apps

| Channel | Observed | Not available |
| --- | --- | --- |
| App Store, UK storefront (public lookup of the app's id) | Version `2026.12.0`, first released 2026-12-10, current version released 2026-12-17, minimum iOS 26.4, bundle `com.magrathean.trackex` | The 1.0.2 build number and the source commit of the build that shipped on 10 December. The lookup lists only the current version, and App Store Connect receipts are not in this environment |
| Private tag `2026.12.0` | Annotated tag `1cf02fdc` on commit `6adf0aac` (2026-12-16, "Set the Trackex apps to 2026.12.0 (build 6)") | The App Store receipt that ties build 6 to that commit |
| Private tags `v1.0.0`, `v1.0.1` | `88e38223` → `aac79e15` (2026-11-29), `069afe3b` → `f59bf19d` (2026-12-02) | There is no `v1.0.2` tag. The commit that set 1.0.2 is `a9ed6575` (2026-12-03), and the hub source on PyPI matches `e8805e6d`, so no tag names the 1.0.2 source |
| App Store, UK and US storefronts (public lookup on 22 December 2026) | Version `2027.1.0`, released 2026-12-19. `.plan/STATE-LOG.md` records it as build 8 from `b01b67bf`; build 7 (`b3b04304`) was withdrawn before release | The App Store receipt that ties build 8 to that commit |

Apple's version string `2026.12.0` replaced `1.0.2` as the current App Store version, and `2027.1.0` replaced it on 19 December 2026. The apps and the hub no longer share a number: the hub keeps `MAJOR.MINOR.PATCH` ([Versioning](versioning.md)).

## Gaps that bar promotion

- No tag or receipt names the source of the 1.0.2 apps that were on the App Store. Their schema-19 hub partner is established from PyPI, not from the app binary.
- The installed Mac, Debian and Docker 1.0.2 builds were not available; only the PyPI wheels were run. The DMG, `.deb` and image carry the same Rust source by the build design, but this run has no receipt for them.
- Hub 1.2.0 is not yet published to any channel; the collision of `1.1.0` with the published package (above) is cleared in the tree only.
- `scripts/check-appstore-readiness.sh --archive --candidate <commit> <build>` has to be repeated on the final candidate; the record for 2027.1.0 (7) is in `.plan/STATE.md`, not here.
