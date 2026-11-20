# Release 1 notes (build 10, commit 2e8a858)

What the release candidate covers, by master-plan success criterion (see `protocol.md`):

- SC1: all-time map from the hub with period filter, speed colours and day view; routes now draw at every zoom level (per-tile drawing).
- SC2, SC3: phone tracking tiers and markers; a 150 m pause region wakes or relaunches tracking after a pause without a location indicator (DEC-049).
- SC4, SC5: mechanism A only (DEC-053): the watch takes over by itself after a 30 s presence wait; watch points reach the hub once.
- SC6, SC7: zones from the Zones screen drive phone and watch zone sleep; declined-purge zones are clipped on the map.
- SC8: deletion of days and areas, pending until the hub confirms.
- SC9: Health workout routes import 6 at a time with progress and carry on in the background; GPX import; no Google Timeline import (DEC-052).
- SC10: hub on the WireGuard address only; nightly backup passes `hub/scripts/check-backup.sh`; day and track reads stay fast at over a million points (migration 3).
- SC11: one notification per stop episode, none while still.
- SC12: this build and commit, in `release-1.md`.
- SC13: battery, G's judgement.
- Also: app icon on iPhone and watch; a slow hub is shown as "Showing saved map while the hub catches up", not "Offline".
