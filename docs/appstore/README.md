# App Store submission

The App Store Connect inputs for Trackex, kept beside the code they describe. `scripts/check-appstore-readiness.sh` (run by `scripts/gate.sh`) checks the field lengths, the URLs against `docs/legal/app-store-urls.md`, the privacy answer against the privacy manifests, and the Info.plist keys.

| File | App Store Connect section |
|---|---|
| `metadata.md` | App Information, version page text, age rating, category |
| `privacy-answers.md` | App Privacy |
| `review-notes.md` | App Review Information, notes |

Screenshots: `screenshots.md` lists the scenes, sizes and how to capture and frame them from the sample data; the pictures live outside git in `~/dev/records/trackex/appstore/screenshots/`.

## Check a candidate archive

Use the full commit and build number from the frozen candidate record. Run this from the matching source checkout with the archive path and the report destination outside the repository.

```sh
scripts/check-appstore-readiness.sh --archive "$ARCHIVE" \
    --candidate "$COMMIT" "$BUILD_NUMBER" --report "$REPORT"
```

The candidate check compares the version, bundle ID, build number and embedded commit for the iPhone app, Watch app and widget. It records SHA-256 hashes of all three archived executables alongside the privacy report. Use a fresh report path and accept the report only on exit 0. The plain `--archive` mode remains available for privacy review of historical builds.

Record signing and distribution evidence separately. Confirm the installed build and channel on the target devices. An exported or store-processed executable can differ from the archived one. Keep diagnostic-device results separate from checks on the actual distribution build.
