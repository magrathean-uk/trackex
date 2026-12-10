# Versioning

## One version for the app and the hub

The iPhone app, the Watch app and the hub share one version number of three parts, `MAJOR.MINOR.PATCH`, for example `1.0.2`. A release changes all of them together, even when only one part has changed.

| Part | Where the version is set | Where you can read it |
| --- | --- | --- |
| iPhone and Watch apps | `MARKETING_VERSION` in `Config/Version.xcconfig` | The App Store page. Settings > About > **Version** in the app shows the version with the build number in brackets, which is set separately (`CURRENT_PROJECT_VERSION`) |
| Hub | `version` in `hub/Cargo.toml` | `trackex-hub --version`, the `version` field of `trackex-hub status`, `RELEASE.txt` in each release, and the package file names |
| Source | A git tag `v<version>`, for example `v1.0.0` | `git tag` in the repository |

1.0.0 is described in [CHANGELOG.md](../../CHANGELOG.md); later versions have release notes in this folder, starting with [1.0.2](release-notes-1.0.2.md), which also covers 1.0.1.

Worked example, checking the hub version on the hub computer:

```sh
trackex-hub --version
```

```text
trackex-hub 1.0.2
```

## Release numbers and the API version

- Every version so far is `1.0.x`: `1.0.0`, `1.0.1` and `1.0.2`. A patch release may add a hub database migration, which the hub applies by itself when it starts.
- The release number and the API version are separate. The app and the hub speak version 1 of the HTTP API (`/v1/` in every path) whatever the release number. A change that broke the API would need a new API version.
- A version number is never reused. A PyPI release in particular cannot be replaced, so a fix always gets a new number.

## Which app and hub versions work together

The app talks to the hub through version 1 of the [HTTP API](../reference/http-api.md) (`/v1/`). Within version 1, changes are additive: existing routes and replies do not change, and new features are new routes or optional fields.

- **A newer app with an older hub.** The app checks what the hub supports and falls back. For example, it only offers import undo against a hub that has it, draws the map without route tiles from a hub that has none, and holds Watch gap batches until the hub accepts them. Upgrade the hub to get every feature.
- **An older app with a newer hub.** The routes the older app uses are unchanged, so it keeps working.
- **A hub using managed recovery** (the `[recovery]` section). After a restore it serves history only to an app that understands recovery, which is 1.0.1 or later. Keep the app up to date if you use it.

The simple rule: keep the app and the hub on the same version. Security fixes go into the latest 1.0.x release only ([SECURITY.md](../../SECURITY.md)).

## Upgrades and downgrades of the hub

- When a new hub version starts, it migrates the database to its schema before it serves anything. With `backup_before_upgrade = true` in the configuration it first writes a snapshot to `pre-upgrade/` beside the database and keeps the three newest.
- An older hub refuses to open a database that a newer hub has migrated. It stops with: `database schema version <found> is newer than this hub supports (<supported>)`. To go back to an older version, restore the backup you took before upgrading.

The upgrade steps for each install are in [Maintenance](../hub/maintenance.md). How to check what you downloaded is in [Verifying a release](verification.md).

If something does not work, see [Troubleshooting](../guides/troubleshooting.md).
