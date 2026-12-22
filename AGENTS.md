# Trackex

Trackex records personal location history across the phone, watch and self-hosted hub. Keep real coordinates, zones, exports, device logs and pilot data out of tests, commits and reports. Use synthetic routes and fixtures.

## Choose the affected boundary

- For watch recovery, distinguish a restarted session from a new recording. Check the permission state, whether the watch is armed and whether the phone has already accepted the batch.
- For store or hub changes, trace one batch through admission, persistence, retry and acknowledgement. Test interruption between steps. Verify both migration and recovery before accepting a schema change.
- For UI work, check the displayed state against the store. Keep third-party marks out of product naming and marketing.

This repository is public. `.plan/` and the root `fuzz/` folder are private, ignored by Git and present only in the owner's checkout: never add them, and never quote them in an issue, a pull request or a commit. Where `.plan/` exists, use `.plan/STATE.md` for the handover and `.plan/DECISIONS.md` for owner decisions. Check the selected branch against both. Keep experiments and release work on separate branches. Keep secrets, private paths, server details and personal data out of everything you push. Keep verification local and off hosted CI except for the hub PyPI workflow and GitHub's own code scanning. Increasing the stable hub version on main triggers package checks and public PyPI publication.

## Verification

The wrappers source `scripts/_common.sh`. They require `CLEAN_DEV_BUILDS` to point to a writable build root outside the checkout. They create a trackex subdirectory. Keep generated files out of source changes.

From the root, select a target from `Package.swift`. For watch synchronisation, run `scripts/swift-test.sh TrackexWatchSyncTests`. Add `--filter <pattern>` for a focused case. Use `scripts/build-apps.sh` for unsigned simulator builds and `scripts/gate.sh` for the full local gate. Report any checks that could not run. The wrappers that run Xcode save the root `Package.resolved` and restore it on exit, because Xcode rewrites it and the legal check hashes it.

Linux hub tests use `cargo test --manifest-path hub/Cargo.toml` from the repository root on the designated Linux worker. Keep the shared fixtures available. Run remote jobs only within an authorised task. Record the command, fixture and result, including any untested platform. Release, deployment and live data access need separate authority.
