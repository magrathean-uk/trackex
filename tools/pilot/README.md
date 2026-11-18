# Pilot report tool

`report.py` reads the diagnostics logs exported from both devices (kept in `~/dev/machine/records/trackex/pilot/`, never in this repository) and judges the M01 pilot. Exit status: 0 pass, 1 a rule failed, 2 unusable input. An absent value always fails.

- `report.py summary <logs>...`: the measured value of Q1 to Q9 for each protocol phase ("no data" when nothing was logged for that question in that phase).
- `report.py check docs/pilot/M01-watch-handover.md`: the report has a `build:` line, a `commit:` line (a commit hash), a `## Q<n>` section with a `measured:` line for each of Q1 to Q9, and the lines `bar 300 m: pass|fail` and `bar 150 m: pass|fail`. Empty, `TBD`, `-`, `n/a`, `none`, `no data` and similar placeholders count as absent, on the `build:`, `commit:` and `measured:` lines alike.
- `report.py outing --logs <dir> [--hub]`: every phone-less outing passes the touch count of its mechanism (A none, B one), under A the first kept point within 300 m of where the phone was left (or of that zone's edge), no two consecutive moving points (speed over 1 m/s) more than 60 s apart, and every kept watch point delivered to the phone exactly once. An outing runs from its `outing_start` to the first `outing_end` with the same id after it, and its points count from its first `tracking_start`; a start without an id fails. With `--hub` delivery is checked on the hub instead, read-only through `GET /v1/days/{date}` with `--hub-url` (or `TRACKEX_HUB_URL`), the certificate pinned with `--fingerprint`, and the tool bearer read through `op-cached` from `--token-ref`.
- `report.py zone-sleep --logs <dir>`: every zone stay has no full-accuracy fix inside the zone after the one that placed the watch inside, and its first kept point after leaving is within 150 m of the zone edge. A stay only sees fixes after the previous watch zone line and up to its exit (or, without one, the next enter), so repeated stays in the same zone are judged apart. Where the logs hold `fix_summary` lines (the watch no longer writes a `fix` line for fixes it does not keep), the rule counts their `full_in_zone` over the summaries that overlap the stay, which already leaves out the placing fix, and a stay no summary overlaps fails; older logs with a `fix` line per fix are judged from those lines.

Each failure prints `FAIL outing <id>: <rule>: ...` or `FAIL stay <n>: <rule>: ...`. Output never repeats a coordinate; times are offsets within the outing or stay.

Tests: `python3 -m unittest discover -s tools/pilot` (synthetic logs and a stub hub serving `fixtures/history/`).

## Log vocabulary

Every line is `{"t","device","build","commit","kind","fields"}` as written by `JSONLinesDiagnosticsLog` (interface 9); `t` is ISO 8601 UTC. The report reads these `fields`; any other field is ignored. Times in fields are UTC epoch milliseconds (`ts`). Positions are `lat` and `lon` in degrees.

| kind | device | fields | used for |
| --- | --- | --- | --- |
| `session` | either | `event: "phase"`, `phase` (1 to 8), `mechanism` (`A` or `B`) when set on the Diagnostics screen; starts a phase for every device until the next one | per-phase summary |
| `session` | watch | `event: "outing_start"`, `outing` (id), `mechanism`, `phone_lat`, `phone_lon` (where the watch was at the last fresh phone heartbeat); when that place is inside a zone also `zone_lat`, `zone_lon`, `zone_radius_m`. Written when tracking starts and no outing is open | outing |
| `session` | watch | `event: "tracking_start"`, `trigger` (`auto`, `action_button`, `complication`, `app` for the button on the watch screen), `touches` (0 for `auto`, 1 for a press), `mechanism`, `outing` | Q2, Q4, touch count |
| `session` | watch | `event: "outing_end"`, `outing`; written once the phone heartbeat is back and the watch no longer tracks | outing window |
| `session` | watch | `event: "dormant_start"`, `reason`; `event: "dormant_end"`, `reason` (`phone_absent`, `watch_restart`, `stopped`, `mode_change`) | Q1 |
| `session` | watch | `event: "presence_ping"`, `id`, `queued`; `event: "presence_ping_delivered"`; `event: "presence_end"`, `outcome` (`phone_nearby`, `takeover`, `not_moving`, `cancelled`), `waited_s`. Under A, movement with a stale heartbeat asks the phone first and takes over only when no fresh heartbeat arrives within 30 s | Q2 (`presence_end` outcomes counted) |
| `session` | watch | `event: "fix_summary"`, `fixes`, `kept`, `full_accuracy`, `gps`, `phone`, `full_in_zone` (full-accuracy fixes while already inside a zone), `accuracy_median`, `accuracy_best`, `demand`, `window_s`; one line a minute while fixes arrive, and whenever the demand changes; no position | Q5 (`gps`, `phone`), zone sleep (`full_in_zone`) |
| `session` | phone | `event: "exit_in_background"`, `lat`, `lon` | Q9 |
| `fix` | watch | `ts`, `lat`, `lon`, `speed` (m/s, negative unknown), `accuracy`, `source` (`gps`, `phone`), `kept` (always true: only kept points get a line), `full_accuracy`, `demand` | outing, zone sleep recovery |
| `transfer` | phone | `direction: "received"`, `install_id`, `seq`, `count`, `committed` (false for a repeated batch), `app_state` (`not_running` when the app had not been opened and started less than 30 s before, `background`, `foreground`), `timestamps` (comma-separated `ts` of the batch's points) | Q6, exactly once |
| `wake` | watch | `task: "refresh"`, `fix_obtained` | Q3 |
| `launch` | either | `reason`; watch `after_restart`; phone `lat`, `lon` when known | Q7, Q9 |
| `rearm` | watch | `event` (`notification_posted`, with `via: "dead_man"` when the dead-man notification that fired while the app was not running counts as the episode's one; `tapped`, `rearmed`, `dead_man_delivered`) | Q7 |
| `zone` | watch | `transition` (`enter`, `exit`), `lat`, `lon`, `radius_m` of the zone, `test_zone` | Q8, zone sleep |
| `heartbeat` | phone | `direction: "presence_ping"`, `id`, `age_s`, `app_state`; `failed` and `error` when the answer could not be published | Q6 (answered pings, and how many woke a not-running app) |
| `heartbeat`, `alert` | either | free | not judged |
