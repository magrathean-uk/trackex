# Versioning

## App and hub versions

The iPhone app and the Watch app share one version: from December 2026 they use calendar versions `YYYY.M.N` (year, month without a leading zero, then a counter from 0), such as `2026.12.0`, tagged without a `v`. The hub keeps `MAJOR.MINOR.PATCH`, for example `1.0.2`, with `v` tags. Up to `1.0.2` the apps and the hub shared one number; those tags stay as history. Compatibility is set by the HTTP API version (`/v1/`), not by the release numbers.

| Part | Where the version is set | Where you can read it |
| --- | --- | --- |
| iPhone and Watch apps | `MARKETING_VERSION` in `Config/Version.xcconfig` | The App Store page. Settings > About > **Version** in the app shows the version with the build number in brackets, which is set separately (`CURRENT_PROJECT_VERSION`) |
| Hub | `version` in `hub/Cargo.toml` | `trackex-hub --version`, the `version` field of `trackex-hub status`, `RELEASE.txt` in each release, and the package file names |
| Source | A git tag: hub releases use `v<version>`, for example `v1.0.0`; the app's App Store versions use calendar tags `YYYY.M.N` without a `v` prefix, such as `2026.12.0` (older tags stay as history) | `git tag` in the repository |

1.0.0 is described in [CHANGELOG.md](../../CHANGELOG.md); later versions have release notes in this folder: [1.0.2](release-notes-1.0.2.md), which also covers 1.0.1, and [1.2.0](release-notes-1.2.0.md) for the hub.

Worked example, checking the hub version on the hub computer:

```sh
trackex-hub --version
```

```text
trackex-hub 1.2.0
```

## Release numbers and the API version

- Every shared version up to 10 December 2026 is `1.0.x`: `1.0.0`, `1.0.1` and `1.0.2`, which write database schemas 10, 12 and 19. `1.1.0` also writes 19 and `1.2.0` writes 20 (see the table below). A patch release may add a hub database migration, applied on startup for ordinary hubs and [offline for managed hubs](../hub/maintenance.md#managed-schema-upgrades).
- The release number and the API version are separate. The app and the hub speak version 1 of the HTTP API (`/v1/` in every path) whatever the release number. A change that broke the API would need a new API version.
- A version number is never reused. A PyPI release in particular cannot be replaced, so a fix always gets a new number. What each channel actually carried is recorded in [Channel evidence](channel-evidence.md).

## Shipped hub versions and schemas

| Hub version | Database schema | State |
| --- | --- | --- |
| 1.0.0 | 10 | Published |
| 1.0.1 | 12 | Tagged; covered by the 1.0.2 notes |
| 1.0.2 | 19 | Published |
| 1.1.0 | 19 | Published to PyPI only, on 15 December 2026; not tagged |
| 1.2.0 | 20 | Published to PyPI only, on 19 December 2026; not tagged; this is the version in `hub/Cargo.toml` |

The Mac app, the Debian packages and the Docker kit come from the releases on GitHub, and the newest there is 1.0.2.

## Steps of a release

A release is finished when every step is done. For the hub:

1. Publish to PyPI ([how](../../hub/README.md#pypi)).
2. From the same commit, build the other packages with `hub/scripts/release-hub.sh`, put the published PyPI files in place of the ones it built and sign the checksums ([how](../../hub/README.md#release)).
3. Tag that commit `v<version>`, signed with the release key. `RELEASE.txt` names it.
4. Publish the release on GitHub under that tag, with every file in the release folder.
5. Update the newest versions in [Choose an install](../hub/README.md#choose-an-install), the table above, the [changelog](../../CHANGELOG.md) and [Channel evidence](channel-evidence.md).

If a version is to stay on PyPI only, steps 1, 3 and 5 still apply, and the table in step 5 says so.

For the apps: once a version is on the App Store, tag the commit its build came from `YYYY.M.N`, push the tag, and record the version in the changelog and in [Channel evidence](channel-evidence.md). The commit must be in this repository: it is the source the app's **Source code** link and [NOTICE](../../NOTICE) promise.

Not done yet: hub 1.1.0 and 1.2.0 and the app versions from 2026.12.0 on have no tag in this repository, so nothing here names their source commits except [Channel evidence](channel-evidence.md). The source of hub 1.2.0 and app 2027.1.0 came into this repository in one step, with commit `033143ef`; the commits named in Channel evidence are from before that and are not here. For app 2027.1.0, `033143ef` is the source to read: the files the apps are built from are the same as in the commit recorded for build 8, except that `Config/Version.xcconfig` now says build 8. Hub 1.1.0 and app 2026.12.0 have no commit of their own here. The source of hub 1.1.0 is its source distribution on PyPI.

## Which app and hub versions work together

The app talks to the hub through version 1 of the [HTTP API](../reference/http-api.md) (`/v1/`). Within version 1, changes are additive: existing routes and replies do not change, and new features are new routes or optional fields.

- **A newer app with an older hub.** The app checks what the hub supports and falls back. For example, it only offers import undo against a hub that has it, draws the map without route tiles from a hub that has none, and holds Watch gap batches until the hub accepts them. Upgrade the hub to get every feature.
- **An older app with a newer hub.** The routes the older app uses are unchanged, so it keeps working.
- **A hub using managed recovery** (the `[recovery]` section). After a restore it serves history only to an app that understands recovery, which is 1.0.1 or later. Keep the app up to date if you use it.

The simple rule: keep the app and the hub up to date. Security fixes go into the latest release only ([SECURITY.md](../../SECURITY.md)).

## Upgrades and downgrades of the hub

- When an ordinary hub starts, it migrates the database to its schema before it serves anything. With `backup_before_upgrade = true` in the configuration it first writes a snapshot to `pre-upgrade/` beside the database and keeps the three newest.
- An older hub refuses to open a database that a newer hub has migrated. It stops with: `database schema version <found> is newer than this hub supports (<supported>)`. Keep the original database. Only serve a restored backup after accounting for every later write and deletion. Otherwise keep the copy offline and upgrade to a corrected version.

The upgrade steps for each install are in [Maintenance](../hub/maintenance.md). How to check what you downloaded is in [Verifying a release](verification.md).

If something does not work, see [Troubleshooting](../guides/troubleshooting.md).
