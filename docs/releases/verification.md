# Verifying a release

This page says what each hub release provides for checking what you downloaded, and how to check it. It also says plainly what a release does not provide.

The iPhone and Watch apps are on the App Store. Apple signs and checks apps it distributes; there is nothing for you to verify.

## What a hub release contains

Each hub release on GitHub is one set of files. The newest is 1.0.2: hub 1.1.0 and 1.2.0 were published on PyPI only, so for them there is no signed `SHA256SUMS`, no `RELEASE.txt` and no tag, only the SHA-256 that PyPI lists. The packages carry the version in their names:

| File | What it is |
| --- | --- |
| `Trackex-Hub-<version>.dmg` | The Mac menu-bar app |
| `trackex-hub_<version>_amd64.deb`, `trackex-hub_<version>_arm64.deb` | Debian and Ubuntu packages |
| `trackex_hub-<version>-py3-none-macosx_*_universal2.whl` and two `manylinux` wheels (x86_64 and aarch64) | The PyPI wheels, the same files `pipx install trackex-hub` downloads |
| `trackex_hub-<version>.tar.gz` | The PyPI source distribution |
| `trackex-hub-docker-<version>.tar.gz` | The Docker kit: build context, `compose.yaml` and the hub guides |
| `trackex-hub-image_<version>_<arch>.tar.gz` | A built Docker image for one architecture, for `docker load` |
| `LICENSE`, `NOTICE`, `THIRD-PARTY-NOTICES.md`, `third-party-sbom.json` | The AGPL-3.0 licence, the source offer, every compiled-in library's licence, and a CycloneDX software bill of materials |
| `RELEASE.txt` | The version, the git commit it was built from, the build time and whether the release is complete |
| `SHA256SUMS` | The SHA-256 of every other file in the release except its signature |
| `SHA256SUMS.asc` | An OpenPGP signature of `SHA256SUMS` made with the release key |

## What each check proves

| Provided | Proves | Does not prove |
| --- | --- | --- |
| `SHA256SUMS` | The file you have is the file in the release, byte for byte | Who made the release, on its own |
| `SHA256SUMS.asc` | `SHA256SUMS`, and so every file it lists, comes from the holder of the release key | That the key holder built the files from the named commit |
| Developer ID signature, notarisation and stapled ticket on the DMG and the Mac app | Apple has checked the Mac app and it is unchanged since it was signed | Anything about the other packages |
| `RELEASE.txt` names the source commit | Which commit to read or build | That the binaries were built from it: nothing in the release proves that |

Not provided: no separate signature on each `.deb` package, wheel or Docker image (the signed `SHA256SUMS` covers them), and no signed apt repository. If you need more assurance than that, build the hub from the tagged source yourself ([Build from source](../reference/build-from-source.md)).

## Verifying a release

Check the signature first, then the checksums. You need GnuPG (`gpg`).

1. Download `RELEASE_SIGNING_KEY.asc` from the repository and import it:

   ```sh
   curl -fsSLO https://raw.githubusercontent.com/magrathean-uk/trackex/main/RELEASE_SIGNING_KEY.asc
   gpg --import RELEASE_SIGNING_KEY.asc
   ```

2. Check that the key is the release key. The fingerprint must be exactly this:

   ```sh
   gpg --fingerprint contact@magrathean.uk
   ```

   ```text
   A8D0 E923 E503 293D 7497  1EFC D363 2193 7AEB BDAA
   ```

   The key belongs to György Bolyki, who publishes Trackex for MAGRATHEAN UK LTD. The same fingerprint is in [SECURITY.md](../../SECURITY.md) and [NOTICE](../../NOTICE).

3. Put `SHA256SUMS` and `SHA256SUMS.asc` from the release in one folder and check the signature:

   ```sh
   gpg --verify SHA256SUMS.asc SHA256SUMS
   ```

   The output must say `Good signature from "György Bolyki`, with one of the key's addresses, and name the fingerprint above. GnuPG also warns that the key is not certified with a trusted signature unless you have signed it yourself; that warning is expected, and checking the fingerprint in step 2 is what it asks you to do. `BAD signature` means `SHA256SUMS` was changed: do not use the release.

4. Check your files against the signed `SHA256SUMS`, as the next section describes.

Version tags signed with the same key can be checked after importing it: `git tag -v <tag>`.

## Check the checksums

1. Put `SHA256SUMS` in the same folder as the files you downloaded.
2. In that folder, on a Mac:

   ```sh
   shasum -a 256 -c SHA256SUMS --ignore-missing
   ```

   On Linux:

   ```sh
   sha256sum -c SHA256SUMS --ignore-missing
   ```

3. Every file you downloaded must be listed with `OK`:

   ```text
   trackex-hub_1.0.2_arm64.deb: OK
   ```

   `FAILED` means the file is damaged or not the released one: delete it and download it again. `--ignore-missing` skips the release files you did not download.

## Check a PyPI install

`pipx install trackex-hub` downloads a wheel from PyPI, and pip checks it against the SHA-256 that PyPI lists for that file. To compare those with the release's `SHA256SUMS` as well:

1. Download the wheel for your computer without installing it:

   ```sh
   python3 -m pip download trackex-hub==1.0.2 --no-deps --only-binary :all: -d trackex-download
   ```

2. Print its checksum:

   ```sh
   shasum -a 256 trackex-download/*.whl
   ```

3. The value must match the line for the same file name in `SHA256SUMS`.

After installing, `trackex-hub --version` prints the version you expect:

```text
trackex-hub 1.0.2
```

## Check the Mac app

The DMG and the app inside it are signed with a Developer ID Application certificate, notarised by Apple, and have the notarisation ticket stapled, so macOS can check them offline. macOS checks them when you open them. To check by hand:

1. Check the DMG:

   ```sh
   spctl -a -vv -t open --context context:primary-signature Trackex-Hub-1.0.2.dmg
   ```

   The output starts with the file name followed by `: accepted`, and includes `source=Notarized Developer ID`.

2. Check the stapled ticket (needs the Xcode command line tools):

   ```sh
   xcrun stapler validate Trackex-Hub-1.0.2.dmg
   ```

   ```text
   The validate action worked!
   ```

3. After copying the app to Applications, check it too:

   ```sh
   spctl -a -vv -t exec "/Applications/Trackex Hub.app"
   ```

   Again the output says `: accepted` after the path and includes `source=Notarized Developer ID`.

## Check the source commit

`RELEASE.txt` names the commit the release was built from:

```text
Trackex hub 1.0.2
commit: <40-character commit id>
built: <UTC build time>
status: complete
```

`status: complete` means every package, including the Mac DMG, was built. Use the `commit:` line to find the source the release names, and the version tag `v<version>` in the repository for the released source.

## Report a problem

A checksum that does not match after a fresh download, a `BAD signature` from `gpg`, or a signature that macOS rejects, may be a security problem. Report it as [SECURITY.md](../../SECURITY.md) describes, not in a public issue.

If an install fails for another reason, see [Troubleshooting](../guides/troubleshooting.md).

## Upgrade and restore evidence, 19 December 2026

Issues #276 (upgrade path) and #280 (upgrade, interruption and restore). Host only, synthetic data only. Nothing was signed, uploaded, installed over a real hub or run against a real database, and no version number was changed. What each channel shipped is in [Channel evidence](channel-evidence.md).

**Revision.** Main at `fe2724f1`, with no change to `hub/`; only the Swift test support in `Sources/TrackexE2E`, `Tests/TrackexE2ETests`, the guide and the script are changed. Apps: `MARKETING_VERSION` 2027.1.0, `CURRENT_PROJECT_VERSION` 7; no app was built here, so no app, Watch or package identity was checked against an archive: that is a **gap** to close on the final build with `scripts/check-appstore-readiness.sh --archive --candidate <commit> <build>`. Candidate hub: `cargo build --release` of `hub/` (reports `trackex-hub 1.1.0`, schema 20), SHA-256 `f14adce2…8a81892`. Published hubs, from the PyPI macOS wheels: 1.0.0, 1.0.2 and 1.1.0.

| Hub | Binary SHA-256 (universal macOS) | New database |
| --- | --- | --- |
| 1.0.0 | `9562bcd3d11642b36d1321de97720cc9ee438216656bd6bbe8629379ace7be86` | schema 10 |
| 1.0.2 | `e2cc8390fc15cfd3a775df1a06ce83524a1b3b20b239f9d6ba950d9fbfa097d9` | schema 19 |
| 1.1.0 | `af9b249bdf142fefad6caad096ca9fafa9a8aa0e0a030b3bedb00cb2d1054d09` | schema 19 |
| candidate | `f14adce2c63448ec3a996b5ae3196f2913f17bfa7a8dc0e3beeef2e9c8a81892` | schema 20 |

**Guide rehearsal.** `scripts/rehearse-hub-upgrade.sh <new work dir> <1.0.0> <1.0.2> <1.1.0> <candidate>`: exit 0, 548 checks passed, 0 failed. It runs the steps of [Maintenance](../hub/maintenance.md#check-the-schema-and-the-copy) for the 1.0.2, 1.1.0 and candidate binaries from disposable copies at schema 10 and 19 (made by the shipped 1.0.0 and 1.0.2 binaries) and 12 and 17 (this checkout's migrations on schema 10; no package shipped them), each with the backup setting omitted, `false` and `true`, upgraded by `migrate` and by `serve`: 72 upgrades. In each, `status` showed the starting schema, the manual `backup` opened (`integrity_check` ok, same schema, same point keys), `status` then showed the latest schema, every point still had the same device, time and source, and `pre-upgrade/` held one snapshot (opening at the old schema with the same keys) only with `true` and only when a migration was pending; omitted and `false` left none. A migration made to fail (schema 19 with a view named `store_mark`) exited 1, left schema 19 and the points, and kept the snapshot. 1.0.2 and 1.1.0 `migrate` and `serve` on a schema 20 database each exited 1 with `database schema version 20 is newer than this hub supports (19)` and left the file byte-identical.

That run compared nothing else of a point (not its place, day or speed), did not look at the deletion records, did not read the exit status of a stopped `serve`, and never put a snapshot back under the older hub. The script now checks all four: every column of `points` and `deleted_keys` that the starting schema has, in the upgraded database and in both copies, the exit status, and a rollback of 1.0.2 and 1.1.0 onto the snapshot of an upgraded hub with the same certificate. It has not been run in this form against the published hubs yet; run it before the next hub release that changes the schema.

Findings the rehearsal made, each now in the guide: `setup` does not add the backup line to an existing configuration; `status` reports `running: true` once `serve` holds its address, before the migrations have run (a SIGTERM in that window left a database at schema 16, so ordinary migrations commit one at a time); and each retry takes another snapshot, so three attempts remove the first.

**Phone against a hub.** `TRACKEX_TEST_HUB_BINARY=<hub> swift test --disable-sandbox --jobs 3 --scratch-path $CLEAN_DEV_BUILDS/trackex/spm --filter 'TrackexE2ETests.*(WatchMigrationTests|LateWatchPurgeHubTests|HubRestoreHostTests)'`, with a matching loopback hub:

| Hub under test | `migratedCopyReplaysAndRecoversToTheHub` | `lateWatchDeliveriesAcrossAnEmptyPurge` | `aPreDeleteCopyRestoredInPlaceHasItsDeletionSentAgain` | `aSchema19CopyRestoredUnderTheNewHubGetsADifferentMark` |
| --- | --- | --- | --- | --- |
| candidate (schema 20, with `TRACKEX_TEST_OLD_HUB_BINARY` = 1.0.2) | passed | passed | passed | passed |
| 1.1.0 | passed | passed | passed | skipped (no old hub given; a skip is not proof) |
| 1.0.2 | passed | passed | passed | failed its precondition: given 1.0.2 as both hubs, there is no schema 20 |
| 1.0.0 | passed | failed: the phone holds the Watch gap batch (`pendingPoints` stays above 0) because 1.0.0 has no `/v1/ingest/watch-gaps` route | passed | skipped |

`scripts/gate.sh` has since then run these tests against the hub it builds; with `TRACKEX_TEST_OLD_HUB_BINARY` set to a published 1.0.2 it runs the upgrade case as well.

The first run of `migratedCopyReplaysAndRecoversToTheHub` failed because the test needed `$TMPDIR`, which a plain shell lacks, and said nothing about the hub; it now uses the temporary directory the system names. The restore test with the candidate failed in four places when its repair flush was removed, then passed once restored. With a hub that sends no store mark (1.0.0, 1.0.2, 1.1.0) it checks what the guide says of an older hub: nothing is repaired and the deleted day comes back on the restored hub.

What the two restore cases prove, on a real loopback hub with the real phone store and outbox: a pre-delete copy put back in place of the live database brings the deleted day back and lacks the later input; the phone sees the lower count (same binary) or the new instance (schema 19 copy migrated by the candidate after an in-place 1.0.2 to candidate upgrade), queues the deletion again, and one flush removes the day from the hub, `GET /v1/days` and the day's track lines while the kept day stays. Input recorded after the copy is **not** recovered on the hub, as the guide says; it stays on the phone. New input after the restore is accepted, survives a restart, and a freshly paired phone reads the same counts. The original database was left untouched beside it.

**Hub tests.** `CARGO_TARGET_DIR=$HOME/dev/cache/clean-dev-builds/b4c-hub cargo test --manifest-path hub/Cargo.toml -j 4 --test <name>`: `store_mark` 2 passed, `backup` 6 passed, `cli_commands` 40 passed, exit 0 each. These ran on macOS, not on the Linux worker.

**Not done, so not proved.**
- Linux `cargo test --manifest-path hub/Cargo.toml` with the shared fixtures, and the full Swift suites, are for the lead's final run; none was run here.
- Day, both map paths, cached reads and export were not exercised after a restore; only `GET /v1/days`, day lines from `/v1/tracks` and the hub database were. Managed hold, interrupted managed migration and activation, and verified managed recovery are not covered.
- Phone-side migrations from 0021 to 0028 against a hub: the existing interrupted-0021 test is the only interruption proof; no 0022 to 0028 interruption or schema 12 and 17 hub transition ran against the phone.
- The 1.0.1 hub was not run (only its schema 12 was built, from this checkout's migrations). Linux, Debian, Docker and the Mac app packages were not run.
- No physical process kill was timed inside a migration on purpose; the schema 16 state above came from stopping a starting hub.
- The App Store 1.0.2 build number and source, and a `v1.0.2` tag, do not exist as receipts.
- The candidate reports hub version 1.1.0, which is already published to PyPI with different source (schema 19). It must not ship under that number. This run did not change it.
