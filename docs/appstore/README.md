# App Store submission

The App Store Connect inputs for Trackex, kept beside the code they describe. `scripts/check-appstore-readiness.sh` (run by `scripts/gate.sh`) checks the field lengths, the URLs against `docs/legal/app-store-urls.md`, the privacy answer against the privacy manifests, and the Info.plist keys.

| File | App Store Connect section |
|---|---|
| `metadata.md` | App Information, version page text, age rating, category |
| `privacy-answers.md` | App Privacy |
| `review-notes.md` | App Review Information, notes |

Screenshots: `screenshots.md` lists the scenes, sizes and how to capture and frame them from the sample data; the pictures live outside git in `~/dev/records/trackex/appstore/screenshots/`.
