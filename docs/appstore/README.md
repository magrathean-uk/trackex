# App Store submission

The App Store Connect inputs for Trackex, kept beside the code they describe. `scripts/check-appstore-readiness.sh` (run by `scripts/gate.sh`) checks the field lengths, the URLs against `docs/legal/app-store-urls.md`, the privacy answer against the privacy manifests, and the Info.plist keys.

| File | App Store Connect section |
|---|---|
| `metadata.md` | App Information, version page text, age rating, category |
| `privacy-answers.md` | App Privacy |
| `review-notes.md` | App Review Information, notes |

Screenshots: `screenshots.md` lists the scenes, sizes and how to capture and frame them from the sample data; the committed set is in `screenshots/`, and the originals stay outside git.

## Make and upload a store build

`tools/release/testflight.sh` archives the apps, uploads the archive's dSYMs to the crash server and sends the build to App Store Connect. The name is older than its use: the build goes to no TestFlight group and nothing is submitted for review. It needs a Mac with Xcode, XcodeGen, `jq`, the `asc` command line tool and `op-cached`, and is the maintainer's to run.

1. Raise the version in `Config/Version.xcconfig`, then run `scripts/gate.sh` and `scripts/build-apps.sh --release`. The gate builds only Debug.
2. Copy the live listing into `metadata.md` and write What's New for the version.
3. Name the credentials, which have no defaults, and connect the full VPN profile. The crash server refuses the DNS-only one.

   ```sh
   export ASC_OP_ITEM='op://<vault>/<item of the App Store Connect key>'
   export SENTRY_TOKEN_REF='op://<vault>/<item>/<field of the dSYM upload token>'
   ```

4. From a clean checkout of the commit to release, run `tools/release/testflight.sh upload`. It ends with the path of the archive, the build number and the commit.
5. Check the archive as below. Then choose the build for the version in App Store Connect. Submitting it is the owner's decision.

If the dSYM upload cannot work now, `SKIP_DSYM_UPLOAD=1` lets the build go first. Send the dSYMs afterwards, or the crash reports of that build cannot be read:

```sh
scripts/upload-dsyms.sh trackex "$ARCHIVE"
```

`tools/release/testflight.sh setup` registers the identifiers and the app record. That is done, and is needed again only for a new app identity.

## Check a candidate archive

Use the full commit and build number from the frozen candidate record. Run this from the matching source checkout with the archive path and the report destination outside the repository.

```sh
scripts/check-appstore-readiness.sh --archive "$ARCHIVE" \
    --candidate "$COMMIT" "$BUILD_NUMBER" --report "$REPORT"
```

The candidate check compares the version, bundle ID, build number and embedded commit for the iPhone app, Watch app and widget. It records SHA-256 hashes of all three archived executables alongside the privacy report. It also fails while `metadata.md` has no What's New for the version. Use a fresh report path and accept the report only on exit 0. The plain `--archive` mode remains available for privacy review of historical builds.

Record signing and distribution evidence separately. Confirm the installed build and channel on the target devices. An exported or store-processed executable can differ from the archived one. Keep diagnostic-device results separate from checks on the actual distribution build.
