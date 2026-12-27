# Pilot report tool

`report.py` reads the diagnostics logs exported from both devices (kept in a private folder, never in this repository) and judges the M01 pilot. Exit status: 0 pass, 1 a rule failed, 2 unusable input. An absent value fails, except a position a log no longer carries (round 3): a check that needs one says it is unmeasured.

- `report.py summary <logs>...`: the measured value of Q1 to Q9 for each protocol phase ("no data" when nothing was logged for that question in that phase).
- `report.py check docs/pilot/M01-watch-handover.md`: the report has a `build:` line, a `commit:` line (a commit hash), a `## Q<n>` section with a `measured:` line for each of Q1 to Q9, and the lines `bar 300 m: pass|fail` and `bar 150 m: pass|fail`. Empty, `TBD`, `-`, `n/a`, `none`, `no data` and similar placeholders count as absent, on the `build:`, `commit:` and `measured:` lines alike.
- `report.py outing --logs <dir> [--hub]`: every phone-less outing passes the touch count of its mechanism (A none, B one), under A the first kept point within 300 m of where the phone was left (or of that zone's edge; unmeasured on logs without positions), no two consecutive moving points (speed over 1 m/s) more than 60 s apart, and every kept watch point delivered to the phone exactly once. An outing runs from its `outing_start` to the first `outing_end` with the same id after it, and its points count from its first `tracking_start`; a start without an id fails. An outing that was a false start is listed as `FALSE START` and not judged: the watch went to zone sleep at its start, never to `full` and kept no point, and the phone answered the ping that started it `near` with `proximity_proven` (older logs: a `distance_m` of at most 150 m) from fixes both 0 to 60 s old at the answer (`phone_fix_age_s`, `watch_fix_age_s`; a near verdict without both fixes proves nothing) before the outing ended or within 60 s after (build 11 had three at home). With no other outing the run fails as having no phone-less outing. With `--hub` delivery is checked on the hub instead, from its SQLite database read-only (`hubdb.py`): `ssh trackex-hub "sudo -n sqlite3 -readonly 'file:$TRACKEX_HUB_DB_PATH?mode=ro'"` with the SQL on stdin, needing no credential and writing nothing. `TRACKEX_HUB_DB_PATH` is required; `TRACKEX_HUB_SSH_HOST` and `TRACKEX_HUB_SSH` change the host alias (`trackex-hub`) and the ssh command; `--hub-db <file>` (or `TRACKEX_HUB_DB`) reads a local copy instead. `--hub-api` keeps the old route: `GET /v1/days/{date}` with `--hub-url` (or `TRACKEX_HUB_URL`), the certificate pinned with `--fingerprint`, and a tool bearer read through `op-cached` from the 1Password reference in `--token-ref` (or `TRACKEX_HUB_TOKEN_REF`).
- `report.py zone-sleep --logs <dir>`: every zone stay has no full-accuracy fix inside the zone after the one that placed the watch inside, and its first kept point after leaving is within 150 m of the zone edge. A stay only sees fixes after the previous watch zone line and up to its exit (or, without one, the next enter), so repeated stays in the same zone are judged apart. Where the logs hold `fix_summary` lines (the watch no longer writes a `fix` line for fixes it does not keep), the rule counts their `full_in_zone` over the summaries that overlap the stay, which already leaves out the placing fix, and a stay no summary overlaps fails; older logs with a `fix` line per fix are judged from those lines.

Each failure prints `FAIL outing <id>: <rule>: ...` or `FAIL stay <n>: <rule>: ...`. Output never repeats a coordinate; times are offsets within the outing or stay.

Tests: `python3 -m unittest discover -s tools/pilot` (synthetic logs, a fixture database for the read-only route with a stand-in ssh, and a stub hub serving `fixtures/history/` for `--hub-api`).

## Day check

`tools/e2e/day-check.sh <YYYY-MM-DD> --zones <file>` reads the same database read-only by default (`tools/e2e/day_check_db.py`): the day has points, none inside a zone, and no cached `day_geometry` line at levels 0 to 3 enters one (a level not cached yet cannot be judged without writing: exit 3, rerun with `TRACKEX_DAYCHECK_ROUTE=api`; only `db` and `api` are accepted). `TRACKEX_DAYCHECK_ROUTE=api` uses the hub API instead, with the credentials of the 1Password item `TRACKEX_DAYCHECK_ITEM` names (required). A zones file without a zone is refused (exit 2). Tests: `python3 -m unittest discover -s tools/e2e/tests -p 'test_*.py'`.

## Getting the watch log

Primary route, a direct pull from the watch (proven 23 Nov 2026 on build 11, watch unlocked and near the Mac):

```
xcrun devicectl list devices    # the watch must show "available (paired)"
xcrun devicectl device copy from --device <watch UDID> --domain-type appDataContainer \
  --domain-identifier com.magrathean.trackex.watchkitapp \
  --source "Library/Application Support/trackex/diagnostics" --destination <dir>/watch
```

The watch keeps its log under lowercase `trackex/`; the phone keeps its own under `Trackex/`. A wrong-case or otherwise missing path fails with `Failed to retrieve the file node ... CoreDeviceError error 7000`, which is what broke the 09:46 pull on 23 Nov. `device info files` with the same domain and `--subdirectory` lists the files first. A tunnel error (CoreDevice 4000, RemotePairing 1001) means the watch is asleep or out of reach: wake it, keep it near the Mac and retry, or use the phone route.

Fallback through the phone, when the watch cannot be reached:

1. On the iPhone open Diagnostics (five taps on the Settings build line) and tap Export logs; or on the watch hold the status screen for a second and tap Export logs to phone. The phone asks the watch over WatchConnectivity, the watch sends one file holding all its rotated diagnostics files, and the phone keeps only the newest copy in `Library/Application Support/Pilot/watch-logs/` (`<uuid>-trackex-diagnostics-watch-<build>-<commit>.jsonl`). The export waits up to two minutes; a file that arrives later is still kept.
2. Share the export from the share sheet (the phone log and the watch copy), or pull the phone container: `--device <iPhone> --domain-identifier com.magrathean.trackex --source "Library/Application Support/Pilot/watch-logs"` (and `Library/Application Support/Trackex/diagnostics` for the phone log).

Then run `report.py outing --logs <dir>` and `report.py zone-sleep --logs <dir>`. The report reads every `*.jsonl` below `<dir>` and counts a line found in more than one file once, so a direct watch pull beside the phone's copy does no harm.

## Known limit

With a phone left at home that can still answer through Wi-Fi or Apple's relay, a near verdict needs the two positions to be close, so the outing is taken over once the watch is more than about 150 m away and the phone reports a current fix; if the phone cannot say where it is, the watch stays dormant, and the phase 2 walk will show which happens. A far verdict also needs a watch fix no older than 30 s, and a dormant watch gets a fix only every 50 m or so, so over a relay the takeover can come several hundred metres later than over Bluetooth alone; the `presence_answer` lines record both fix ages and the distance for that judgement.

## Candidate field receipt

Use one run's phone and Watch logs and the observations recorded on the field sheet:

```sh
python3 tools/pilot/report.py candidate --logs /path/to/run --mode field \
  --outstanding-batches 0 --alert shown --map updated \
  --health-progress counted --foreground-response responsive
```

Omit a flag when its observation is missing. A receipt reports those omissions and exits 1. Use `--mode synthetic` for a dry run. The output contains aggregate observations, selected event order and Health timings. The field sheet carries the distance, gaps and intervention thresholds separately.

## Log vocabulary

Every line is `{"t","device","build","commit","kind","fields"}` as written by `JSONLinesDiagnosticsLog` (interface 9); `t` is ISO 8601 UTC. The report reads these `fields`; any other field is ignored. Times in fields are UTC epoch milliseconds (`ts`). Positions are `lat` and `lon` in degrees.

| kind | device | fields | used for |
| --- | --- | --- | --- |
| `session` | either | `event: "phase"`, `phase` (1 to 8), `mechanism`; an optional marker that starts a phase for every device until the next one. The app no longer writes it (the phase stepper was removed with the pilot controls), so a log without markers is summarised as one "before any phase" window | per-phase summary |
| `session` | watch | `event: "outing_start"`, `outing` (id), `mechanism`; no position and no zone field (round 3: the log can be shared). Older logs may carry `phone_lat`, `phone_lon` and zone fields; an export strips them. Written when tracking starts and no outing is open | outing |
| `session` | watch | `event: "tracking_start"`, `trigger` (`auto`, `action_button`, `complication`, `app` for the button on the watch screen), `touches` (0 for `auto`, 1 for a press), `mechanism`, `outing` | Q2, Q4, touch count |
| `session` | watch | `event: "outing_end"`, `outing`; written once the phone heartbeat is back and the watch no longer tracks | outing window |
| `session` | watch | `event: "dormant_start"`, `reason`; `event: "dormant_end"`, `reason` (`phone_absent`, `watch_restart`, `stopped`, `mode_change`) | Q1 |
| `session` | watch | `event: "presence_ping"`, `id`, `queued` (false before WatchConnectivity is active; the ping then goes out at activation with a second line carrying `held: true`), `route` (`message` while the phone is reachable, which wakes the phone app; `transfer` otherwise, which iOS hands to the phone app only when it next runs); `event: "presence_ping_message_failed"`, `id`, `error`, `queued` (true when the ping was queued instead); `event: "presence_ping_delivered"`, `id` (the queued ping reached the phone, not yet its app); `event: "presence_answer"`, `id`, `verdict` (`near`, `far`), `matched` (false for an answer to an older ping, one more than 10 minutes late, or one to the ping of a tracking stretch that has ended, which changes nothing; a matched far answer that arrives while the watch tracks changes nothing either, while a matched near answer ends the stretch only when both fixes were at most 30 s old and at most 150 m apart; a near without that proof only settles the ping), `proximity_proven` (from round 4 the proof the policy is given: both fixes at most 30 s old at the answer and at most 150 m apart, false otherwise, on every answer; round 3 logs set it from the distance alone when both sides had a fix; older logs carried `distance_m`, which an export strips), `phone_fix_age_s` and `phone_accuracy_m` when the phone sent a fix (the age runs from the time the phone vouches for it), `watch_fix_age_s` and `watch_accuracy_m` when the watch had one, never a position; `event: "presence_end"`, `outcome` (`phone_nearby`, `phone_far`, `takeover`, `held_in_zone`, `not_moving`, `cancelled`), `waited_s`. Under A, movement while the phone counts as absent (heartbeat older than the staleness threshold and no near answer in the last minute) asks the phone first; at most one ping waits at a time, a new ping cancels an earlier one not yet delivered, and pings go out at most once a minute. Far needs the phone's fix vouched for at most 30 s before the answer arrived (the phone vouches for now while its tracking is paused or asleep in a zone), a watch fix at most 30 s old, and the two more than 150 m plus both accuracies plus 40 m for every second between their times apart; anything else is near. Near makes the phone count as present for one minute, which is not a heartbeat; far takes over at once; no answer within 30 s takes over, except inside a zone (`held_in_zone`): there the watch stays dormant, asks nothing more while it stays in the zone, and takes over at the moment it leaves, with the exit fix as the outing's first point, kept whatever its spacing up to 65 m accuracy (a quick re-entry is then zone sleep within the outing; until the ping is answered or 10 minutes old no heartbeat ends that outing, a proven near answer to it does; once the 10 minutes pass unanswered, a fresh heartbeat received after the takeover ends it); a heartbeat or a near answer ends the hold. A heartbeat while the ping waits ends the wait. After a takeover tracking ends at a heartbeat stamped after the takeover or after 10 minutes without movement | Q2 (`presence_end` outcomes counted) |
| `session` | watch | `event: "fix_summary"`, `fixes`, `kept`, `full_accuracy`, `gps`, `phone`, `full_in_zone` (full-accuracy fixes while already inside a zone), `accuracy_median`, `accuracy_best`, `demand`, `window_s`; one line a minute while fixes arrive (written by the next fix or the next 15 s tick), and whenever the demand changes; no position. Up to a minute of counts is lost when watchOS ends the app | Q5 (`gps`, `phone`), zone sleep (`full_in_zone`) |
| `session` | phone | `event: "exit_in_background"`; no position, so Q9 says whether the app was relaunched and "distance not collected". Older logs may carry `lat`, `lon`, which an export strips | Q9 |
| `fix` | watch | `ts`, `speed` (m/s, negative unknown), `accuracy`, `source` (`gps`, `phone`), `kept` (always true: only kept points get a line), `full_accuracy`, `demand`, `held: true` on a point kept 50 s after the last one although closer than 25 m (a stop in full tracking, so the route has no gap over 60 s; it is not movement for the stillness rule). No position and no zone distance (round 3); older logs carried `lat`, `lon` and `zone_edge_m`, which an export strips | outing, zone sleep recovery |
| `transfer` | phone | `direction: "received"`, `install_id`, `seq`, `count`, `committed` (false for a repeated batch), `app_state` (`not_running` when the app had not been opened and started less than 30 s before, `background`, `foreground`), `timestamps` (comma-separated `ts` of the batch's points) | Q6, exactly once |
| `wake` | watch | `task: "refresh"`, `fix_obtained` | Q3 |
| `launch` | either | `reason`; watch `after_restart`; older phone logs `lat`, `lon` (stripped on export) | Q7, Q9 |
| `rearm` | watch | `event` (`notification_posted`, with `via: "dead_man"` when the dead-man notification that fired while the app was not running counts as the episode's one; `tapped`, `needs_rearm`, `notification_failed`, `dead_man_delivered`) | Q7 |
| `import` | phone | `feature: "health-import"`, `reason` (the trigger), `workouts`, `points` (read), `stored`, `seconds`; one line per Health import run that imported a workout | import speed |
| `zone` | watch | `transition` (`enter`, `exit`) only; older builds also wrote `radius_m` and the centre, which an export strips | Q8, zone sleep |
| `heartbeat` | phone | `direction: "presence_ping"`, `id`, `age_s`, `app_state`, `answered` (the answer message was queued), `phone_fix` (it carried the phone's last fix; no position is logged), `answer_error` when it could not be queued; `failed` and `error` when the context could not be published | Q6: pings received, with or without a transfer in the phase, how many woke a not-running app, and their answers: queued (`answered` true), failed (false) or unknown (no `answered` field, as in older logs) |
| `heartbeat`, `alert` | either | free | not judged |

Exports from round 3 on carry no coordinate and no zone field on any line, old lines included. Checks that need a position (the first point of an outing, GPS sleep without `fix_summary` lines, recovery after a zone) report themselves as unmeasured instead of failing.
