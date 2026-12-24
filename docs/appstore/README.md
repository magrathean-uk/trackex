# App Store submission

The App Store Connect inputs for Trackex, kept beside the code they describe. `scripts/check-appstore-readiness.sh` (run by `scripts/gate.sh`) checks the field lengths, the URLs against `docs/legal/app-store-urls.md`, the privacy answer against the privacy manifests, and the Info.plist keys.

| File | App Store Connect section |
|---|---|
| `metadata.md` | App Information, version page text, age rating, category |
| `privacy-answers.md` | App Privacy |
| `review-notes.md` | App Review Information, notes |

Screenshots: `screenshots.md` lists the scenes, sizes and how to capture and frame them from the sample data; the committed set is in `screenshots/`, and the originals stay outside git.

## The preview video

`previews/iphone-6.9/Trackex.mp4` is the finished App Preview for the 6.9-inch iPhone. It shows the sample data on the Map, Days and Day details screens with captions, and was made in December 2026 for version 2027.1.0.

| | |
|---|---|
| Size | 27,034,697 bytes |
| SHA-256 | `72b8e01577e440f330303706057910232a0d5ab64b94272517a311de9d0dcd42` |
| Format | 886 x 1920, 30 frames a second, 20 seconds, H.264 with stereo AAC sound |

- **Rule for finished store media:** the video and the framed pictures are committed, because this is their only public copy. Originals and working files stay outside git.
- Nothing builds, checks or reads the video. It is only for the upload to App Store Connect, and nothing here can make it again.
- What is not recorded: the commit it was filmed from, its poster frame, and whether it is on the store page. Add them here with the next version of the video.
- Every new version adds about 16 MB to the history for good, so replace it only when the screens it shows have changed.

## Make and upload a store build

`tools/release/testflight.sh` archives the apps, uploads the archive's dSYMs to the crash server and sends the build to App Store Connect. The name is older than its use: the build goes to no TestFlight group and nothing is submitted for review. It needs a Mac with Xcode, XcodeGen, `jq`, the `asc` command line tool and `op-cached`, and is the maintainer's to run.

1. Raise the version in `Config/Version.xcconfig`, then run `scripts/gate.sh` and `scripts/build-apps.sh --release`. The gate builds only Debug.
2. Copy the live listing into `metadata.md` and write What's New for the version. The listing in that file is not the live one: in December 2026 the store showed the name "Trackex: Location History", the subtitle "Private self-hosted travel map", another promotional text and a longer description, while the file holds "Trackex" and "Self-hosted location history". Copy the live name, subtitle, promotional text, description, keywords and What's New, keeping the newer texts that the top of `metadata.md` names. The live description links to a Terms of Use page at `/solutions/trackex/app/terms/`: confirm that the page exists and what the Licence agreement field holds, then record both in `metadata.md` and `docs/legal/app-store-urls.md`. The readiness check names the missing What's New as a gap, and the check of a candidate archive refuses to pass without it.
3. Name the credentials, which have no defaults, and connect the full VPN profile. The crash server refuses the DNS-only one.

   ```sh
   export ASC_OP_ITEM='op://<vault>/<item of the App Store Connect key>'
   export SENTRY_TOKEN_REF='op://<vault>/<item>/<field of the dSYM upload token>'
   ```

4. From a clean checkout of the commit to release, run `tools/release/testflight.sh upload`. It ends with the path of the archive, the build number and the commit.
5. Check the archive as below. Then choose the build for the version in App Store Connect. Submitting it is the owner's decision.

   Before submitting, take the store pictures again from the release commit and upload them, as [screenshots.md](screenshots.md) describes: `tools/appstore/export-screenshots.sh "$SHOTS"`, then `tools/appstore/frame-screenshots.sh "$SHOTS"`. The committed pictures in `docs/appstore/screenshots/` show screens that changed before release, and so do those in `docs/assets`, which the README uses; replace both. The scripts write to `$SHOTS`, so copy `receipts.json` and `framed/manifest.json` from there together with the pictures. Otherwise the readiness check keeps reporting the old capture commit and the old hashes. The committed Watch picture, `screenshots/watch/appstore-watch-01-status.png`, shows a state the Watch cannot be in, tracking while the phone is with you. The capture mode now shows tracking with "Phone left behind", so take that picture again and correct the note about it under Honesty notes in `screenshots.md`.
6. Once the version is on the App Store, tag the commit from step 4 and record the release ([Steps of a release](../releases/versioning.md#steps-of-a-release)).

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
