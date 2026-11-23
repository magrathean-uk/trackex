# Trackex design

Visual and interaction design for the iPhone app, the Apple Watch Ultra 2 app and its complication. Agreed with G in the design side session of 13 November 2026. Mockups: `docs/design/mockups/index.html` (open in a browser; no server needed).

Every colour and font named here becomes a token in `Sources/TrackexUI/DesignSystem/` (colour sets in `Sources/TrackexUI/Resources/Colors.xcassets/`). Nothing outside that module names a colour or a font; `scripts/lint-design.sh` enforces it. The hex values below are the token values, written once here and once in the colour sets; the mockups read the same values from `docs/design/mockups/tokens.css`.

## Decisions

| topic | decision |
|---|---|
| Mood | Night instrument: near-black surfaces, neutral greys, one warm amber that is both the route glow and the app accent. The routes are the only colour on the map. |
| Appearance | Dark only, phone and watch. No light palette. |
| All-time route colour | One amber glow, brightness by visit frequency (additive with a soft ceiling, so a busy route stays amber). |
| Speed colour | Perceptual warm ramp, violet to magenta to orange to pale yellow, on a square-root scale so walking, cycling, town and motorway speeds all separate. |
| Map chrome | Floating minimal: full-bleed map, no tab bar, period pill at the top, round buttons bottom right, status dot top left. |
| Period navigation | The pill steps with chevrons; tapping it opens a time strip of years, months and days with small distance bars. |
| Zones and deleted areas on the map | Invisible. Routes stop at the edge; nothing outlines the place. Zones are visible only on the Zones screen. |
| Sync state | A status dot, hidden when all is well, amber when something waits or the map is cached, red when points are held back or tracking stopped. Tap opens the Sync sheet. |
| Stop alert in the app | Pinned banner on the map with the cause and one Fix button until tracking runs again; the status dot is red meanwhile. |
| Day view | Full-screen map of the day coloured by speed, with a floating figures strip that expands to the chart and delete. |
| Zones editing | "Add zone here" at the map centre or a long press on the map, panel below the map, restyled dark and amber. |
| Numbers | SF Pro everywhere, tabular figures; no SF Rounded. |
| Watch app | Minimal: it is a tracker, not a display. State glyph and word, one quiet caption, one control. |
| Complication | Glyph first: the glyph's shape carries the state, so it reads in Wayfinder's red night mode. |

## Principles

1. **The map is the product.** Chrome floats, is small and is translucent. Nothing sits permanently over the map that the map does not need.
2. **One colour means one thing.** Amber is the route and the accent. Status colours (pending, error, OK) appear only where a status is being reported. Speed colours appear only in speed mode and on the day route.
3. **Quiet when healthy, unmissable when broken.** A healthy app shows no status at all. Waiting data is a small amber dot; a stopped tracker is a banner.
4. **Never outline a private place.** Zones and deleted areas leave no mark on the map or the day view; routes simply end.
5. **State by shape and word, not colour alone.** Every status carries a glyph and a label, so it survives colour blindness, Reduce Transparency and the watch's monochrome night mode.
6. **Numbers are instruments.** Tabular figures, units always shown, the locale's units.

## Colour tokens

Names are the Swift `Color` static names in `ColorPalette.swift` and the colour set names in `Colors.xcassets` (UpperCamelCase). Dark only: each colour set holds one value, used for every appearance.

### Surfaces and text

| token | colour set | hex | use |
|---|---|---|---|
| `surfaceBase` | `SurfaceBase` | `#08090B` | app background, list background, watch background |
| `surfaceRaised` | `SurfaceRaised` | `#131518` | cards, list rows, panels, sheets |
| `surfaceControl` | `SurfaceControl` | `#1C1F23` | secondary buttons, chips, slider track, the Stop button |
| `mapBackdrop` | `MapBackdrop` | `#0B0D10` | behind the map before tiles load, day view placeholder |
| `textPrimary` | `TextPrimary` | `#F2F3F5` | titles, values |
| `textSecondary` | `TextSecondary` | `#A1A5AD` | labels, captions (7.3:1 on `surfaceRaised`) |
| `textTertiary` | `TextTertiary` | `#868B93` | hints, disabled, axis labels; never for essential text (5.8:1 on `surfaceBase`, 5.3:1 on `surfaceRaised`, 4.8:1 on `surfaceControl`) |
| `hairline` | `Hairline` | `#FFFFFF` at 8 % | separators, floating-surface border |

Floating surfaces (pill, round buttons, time strip, legend, day strip, banner base) use `TTUI.floatingSurface`, which is `.ultraThinMaterial` in the dark environment with a `hairline` border. With Reduce Transparency on it falls back to `surfaceRaised` at full opacity.

### Accent, route and status

| token | colour set | hex | use |
|---|---|---|---|
| `trackexAccent` | `TrackexAccent` | `#FFA845` | the accent: primary buttons, selected chips, active toggles, zone rings, watch tracking glyph (9.9:1 on `surfaceBase`) |
| `onFill` | `OnFill` | `#17100A` | text and glyphs on any accent or status fill |
| `routeGlow` | `RouteGlow` | `#FF9E33` | the all-time glow colour, drawn by `GlowRenderCore` with the `screen` blend (additive, soft ceiling) |
| `statusPending` | `StatusPending` | `#F4C452` | something waits: unsent points, pending deletion, cached map, notifications off |
| `statusError` | `StatusError` | `#FF6159` | tracking stopped, held-back points, re-arm needed, destructive actions |
| `statusOK` | `StatusOK` | `#5FD49B` | "everything is on the hub" in the Sync sheet, Health background import on; nowhere else |

Zone rings on the Zones screen: stroke `trackexAccent`, fill `trackexAccent` at `TTOpacity.light` (selected or draft: `TTOpacity.medium` fill and the thicker stroke).

### Speed ramp

Five stops, interpolated in sRGB. Position on the ramp is `t = sqrt(min(1, max(0, speed / 36)))` with speed in m/s (36 m/s is about 130 km/h, the top of the scale). Unknown speed falls back to `routeGlow`.

| token | colour set | hex | t | about |
|---|---|---|---|---|
| `speedRamp0` | `SpeedRamp0` | `#7A45C8` | 0.00 | standing |
| `speedRamp1` | `SpeedRamp1` | `#C04BAF` | 0.25 | walking |
| `speedRamp2` | `SpeedRamp2` | `#E2486A` | 0.50 | cycling, running |
| `speedRamp3` | `SpeedRamp3` | `#FA8E3F` | 0.75 | town and A-road driving |
| `speedRamp4` | `SpeedRamp4` | `#FCE68E` | 1.00 | motorway |

The legend labels 5, 20, 50 and 100 km/h (or 5, 10, 30, 60 mph in a miles locale) at their ramp positions. Slow is dim and fast is bright, but the two slow stops keep at least 3:1 against the map and surfaces, so the additive glow keeps its meaning in speed mode.

The renderer needs `CGColor`s on the macOS test host, so the ramp, the glow colour and the glow geometry live in a new `TTRoute` enum in the design system: `TTRoute.glow`, `TTRoute.speedStops`, `TTRoute.speedPosition(_:)`, `TTRoute.speedColour(_:)`, `TTRoute.speedScaleTop` (36 m/s), `TTRoute.legendTicksKmh`, and the glow numbers: `TTRoute.allTimeLineWidth` (2.5 pt), `TTRoute.allTimeBaseAlpha` (0.35), `TTRoute.dayLineWidth` (2.5 pt), `TTRoute.dayBaseAlpha` (0.9), `TTRoute.haloWidthFactor` (3), `TTRoute.haloAlpha` (0.4, was 0.25) and `TTRoute.minimumCoreAlpha` (0.6): a core is never drawn fainter than that, so a single visit in the slowest colour, with its halo, reaches 3:1 on the dark map (A11-14); `TTRoute.coreAlpha(base:visits:)` is the one place the rule lives. `GlowRenderCore`, `GlowOverlay`, `MapSpeedLegend` and the day route read only these.

### Retired tokens

The Teslatlas names go: `drivingBlue`, `chargingGreen`, `dcChargeRed`, `chartChargingGreen`, `chartDCChargeRed`, `idleGray`, `cautionAmber`, `errorRed`, `successGreen`. Mapping for the sweep: `cautionAmber` to `statusPending`, `errorRed` to `statusError`, `successGreen` to `statusOK`, `idleGray` to `textTertiary`, `drivingBlue` and `trackexAccent` to the new `trackexAccent`. `TTSeriesRole` keeps only `.motion` (`trackexAccent`) and `.idle` (`textTertiary`); the energy and rate roles are Tesla-only. `BackgroundGradient` becomes a flat `surfaceBase`. `TTUI.groupedBackground`, `cardFill`, `secondaryFill` and `systemBackground` map to `surfaceBase`, `surfaceRaised`, `surfaceControl` and `surfaceBase`.

## Type tokens

SF Pro (the system font) only, always a text style so Dynamic Type works. Every token that shows numbers adds `.monospacedDigit()`. Names are `TTType` statics in `TeslatlasPremiumUI.swift`.

| token | style | change |
|---|---|---|
| `pageTitle` | largeTitle bold | unchanged |
| `section` | title2 bold | unchanged |
| `sheetTitle` | title bold | unchanged |
| `cardTitle` | headline semibold | unchanged |
| `heroMetric` | title semibold, tabular | was rounded bold |
| `metricValue` | title2 semibold, tabular | was rounded |
| `metricSecondaryValue` | title3 semibold, tabular | was rounded |
| `label` | subheadline medium | unchanged |
| `bodyText` | body medium | unchanged |
| `rowTitle` | body | unchanged |
| `caption` | caption medium, tabular | adds tabular |
| `footnote` | footnote medium | unchanged |
| `code` | caption monospaced | unchanged |
| `mapPill` | subheadline semibold, tabular | new: period pill title |
| `mapPillDetail` | caption medium, tabular | new: day count under or beside the pill title |
| `stripLabel` | caption2 semibold, tabular | new: time strip chips, legend ticks, chart axes |
| `bannerTitle` | subheadline semibold | new: stop banner, Sync sheet header |
| `bannerBody` | footnote | new: stop banner cause line |
| `watchGlyph` | title2 semibold | new: watch state glyph |
| `watchState` | title3 semibold | new: watch state word |
| `watchCaption` | footnote, tabular | new: watch caption line |
| `watchControl` | body semibold | new: watch control label |

Widget and complication text uses `watchState` (rectangular title), `watchCaption` and the system defaults for inline and corner slots.

## Space, shape and motion

Keep `TTSpace` and `TTMotion` as they are. Additions:

- `TTLayout.floatingButton` 44 pt (round map buttons, back button), `TTLayout.mapEdgeInset` = `TTSpace.m` (12 pt from the safe area), `TTLayout.pillHeight` 40 pt, `TTLayout.statusDot` 10 pt, `TTLayout.stripBarMaxHeight` 22 pt, `TTLayout.legendWidth` 200 pt, `TTLayout.zoneStroke` 1.5 pt, `TTLayout.zoneStrokeSelected` 3 pt.
- `TTRadius.floating` 16 pt (time strip, legend, day strip, banner); pills and round buttons use `Capsule`/`Circle`.
- The time strip and the day strip move with `TTMotion.swapCurve`; with Reduce Motion they fade (`TTMotion.fade`).

## Screens

### All-time map (the app's root)

Full-bleed `GlowMapView` under the status bar, the muted dark map configuration it already uses. No tab bar: the map is the root of one `NavigationStack`, and Zones, Import, Sync and Settings are reached from the menu button.

- **Top left: status dot.** A `floatingButton`-sized circle on `floatingSurface` holding a `statusDot` (`statusPending` or `statusError`) and, when the hub is unreachable, the waiting point count. Hidden when all of these hold: the last upload attempt succeeded, no deletion is pending, no point is held back, the map is not showing cached history, notifications are allowed, tracking runs. Amber for any of the first four failing (or notifications off); red when points are held back or tracking stopped. Tap opens the Sync sheet.
- **Top centre: period pill.** `floatingSurface` capsule, `pillHeight`: chevron, title (`mapPill`), day count (`mapPillDetail`), chevron. "All time · 1,284 days" has no chevrons. "2026 · 214 days", "November 2026 · 12 days", "Tue 11 Nov 2026". Chevrons step to the previous or next period and are disabled at the ends. Tap the title to open the time strip. Accessibility identifiers `map.period`, `map.previous`, `map.next` and `map.dayCount` move here.
- **Time strip.** Drops from the pill, full width minus `mapEdgeInset`, `floatingSurface`, `TTRadius.floating`. Row 1: "All time" then one chip per year with history, each chip a label over a small bar whose height is that year's distance (max `stripBarMaxHeight`). Choosing a year adds row 2: twelve month chips with bars. Choosing a month adds row 3: a seven-column calendar of that month with a dot per day, dot opacity by distance, days without history in `textTertiary`. Every choice applies at once (the map redraws from the cache) and updates the pill. The selected chip has a `trackexAccent` outline and label. Tapping the map or swiping up closes it. Data: the `GET /v1/days` list already carries per-day distance.
- **Bottom right: round buttons.** `floatingButton` circles on `floatingSurface`, `TTSpace.s` apart: speed (`speedometer` glyph; on: `trackexAccent` fill with `onFill` glyph; identifier `map.speed`) and menu (`ellipsis`): Zones, Import, Sync, Settings.
- **Bottom left: speed legend** (speed mode only). `floatingSurface`, `legendWidth`: "Speed" (`stripLabel`, `textSecondary`), a 6 pt capsule of the ramp, ticks at 5, 20, 50, 100 km/h at their ramp positions. Identifier `map.speedLegend`.
- **Stop banner.** Under the top row, full width minus `mapEdgeInset`, `TTRadius.floating`: `floatingSurface` with a `statusError` tint at `TTOpacity.medium` and a `statusError` border. `location.slash.fill` glyph, "Tracking stopped" (`bannerTitle`), the cause (`bannerBody`): "Location is set to While Using", "Location is off", "Precise location is off". Trailing "Fix" capsule (`statusError` fill, `onFill` text): re-arm, or open iOS Settings when a permission must change. It stays until tracking runs again. It reads the permission state the shell already has (`Permissions`), so the `Watchdog` seam does not change.
- **Loading**: a 2 pt indeterminate `trackexAccent` line under the pill. **Pairing lost** (never paired, expired or revoked, or the hub's certificate changed, after first-run onboarding): the map stays, with a `surfaceRaised` card at the bottom left, clear of the round buttons and lifted above the speed legend: "Pair with your hub to see your history.", "Your pairing expired or was revoked. Pair again." or "The hub's certificate has changed. Pair again.", and "Pair" (accent), which opens the pairing screen as a sheet with "Not now". Onboarding is never shown again. Settings has a "Pair again" row. **No history yet**: centred `textSecondary` caption "No routes yet. Trackex records as you move." **Hub unreachable on first load with no cache**: the same card with "Try again".
- Tapping a route opens its day (unchanged hit testing).

### Day view

Pushed from a tapped route. Full-bleed dark map fitted to the day's route with padding for the chrome, route drawn by `GlowRenderCore` with the day style and coloured by speed, zones and deleted areas clipped and invisible.

- **Top**: round back button (`chevron.left`) top left; a pill with "‹ Tue 11 Nov 2026 ›" stepping to the previous and next day that has history.
- **Bottom: figures strip** (collapsed), `floatingSurface`, `TTRadius.floating`, a grabber, three figures in a row: distance, duration, max speed (`metricSecondaryValue` over `caption` labels). When the day comes from the cache, a `caption` line "Saved copy, hub unreachable" with `wifi.slash`.
- **Expanded** (tap or drag the strip up to about 60 % of the height; the map stays visible above): the four figures (distance, duration, max speed, mean speed) in a 2×2 grid, "Speed over time" chart (`TTSeriesCanvas`, line coloured by the speed ramp along its value, a faint `trackexAccent` fill at `TTOpacity.subtle`, `stripLabel` axes "km/h" and hours), the compact speed legend, and at the bottom a full-width "Delete this day" button (`statusError` text on `surfaceControl`; identifier `day.delete`).
- **Delete**: the confirmation alert as now ("Delete this day?", "Every point of this day is removed from this phone and from the hub."). On confirm the view returns to the map without the day; the status dot shows the pending deletion until the hub confirms, and the Sync sheet lists it.

### Zones

Pushed from the menu. The map opens on the phone's last known position, about 1 km across, with the user dot; a long press still adds a zone.

- Top: the same muted dark map configuration as the main map (`.standard(elevation: .flat, emphasis: .muted, pointsOfInterest: .excludingAll)`, dark), routes not drawn. The map runs up behind a transparent navigation bar and ends `TTLayout.zonesMapHeight` (372 pt) below it; the camera pulls back no further than 60 km, past which MapKit shows coloured land cover and city pins instead of the muted map. Zone rings `trackexAccent` per the colour section; the draft ring selected. A small cross marks the map centre and a `floatingSurface` chip, "Add zone here", puts a new zone there, while no draft is open. Until the phone has a position or the owner has moved the map, the chip is disabled and reads "Move the map to the place first", so a zone is never placed at the map's arbitrary default view.
- Below: a `surfaceRaised` panel. No draft: the zone list (name, radius in `caption` tabular), tapping a row centres the map and opens it as a draft. Draft: name field, "Radius 150 m" (`label`, tabular), slider 10 m to 5000 m in 10 m steps on a `surfaceControl` track with `trackexAccent` fill (spoken as "Radius, N metres"), then Cancel (plain), Delete (`statusError`, existing zones only), Save (`trackexAccent` capsule with `onFill`), each at least 44 pt. The draft panel scrolls at large text sizes. Delete asks first: "Points you chose to keep inside it will show on the map again."
- Purge offer: the alert ("Remove points inside this zone?", Remove / Keep), which says that removal also deletes from the hub and cannot be undone. Afterwards a line in the panel: `statusPending` dot, "Removed 312 here. Waiting for the hub.", turning to `statusOK` "Removed 312 here and 309 on the hub." when the hub answers.

### Sync sheet (outbox and deletion status)

Opened from the status dot and from the menu. Sheet with medium and large detents on `surfaceBase`, with no title bar: the header line is the top.

- **Header**: glyph and line in `bannerTitle`: `checkmark.circle.fill` `statusOK` "Everything is on the hub"; `arrow.up.circle` `statusPending` "312 points waiting"; `wifi.slash` `statusPending` "Hub unreachable"; `exclamationmark.triangle.fill` `statusError` "3 points held back"; while the pairing is lost `link.badge.plus` `statusPending` "Not paired", "Pairing expired" or "Hub certificate changed" (instead of "Hub unreachable"), with the card's line under it and a "Pair" button that opens the pairing sheet; with notifications refused and nothing else pending `bell.slash` `statusPending` "Notifications are off". The headline agrees with the status dot: it is green only while the dot is hidden. While tracking is stopped, including before Location was ever answered ("Location is not set up") the header comes first: `location.slash.fill` `statusError` "Tracking stopped", with the cause under it and an "Open Settings" button. The header sits above the list, with no gap under it. Otherwise a `caption` line with the last upload time.
- **Upload**: Waiting points, Queue ("1 item", "3 items"), Last upload, Held back points (value in `statusError` when above zero, with the footnote "The hub did not accept some of what this phone sent. It stays on this phone. Send again tries the points once more. Held back deletions are not sent again."), then the hub's reason (the code it gave) and a "Send again" button that moves the held back points to the outbox once; a point the hub refuses again is held back again. A held back deletion stays listed with its reason and is not sent again, because the hub request has no time cutoff and could remove newer points. These are the same rows and `SettingsText` formatting Settings already shows.
- **Deletions**: Pending deletions count, `statusPending` when above zero, footnote "A deletion shows as pending until the hub confirms it."
- **Map**: "History updated 10:42", "Showing saved history, hub unreachable", or just "Showing saved history" while the pairing is lost.
- **Alerts**: when notifications are refused, the existing "Notifications are off" card with "Open Settings".
- No upload actions: the outbox flushes on its own and also retries each time the app is opened.

### Stop alert

- Notification: one per episode as now. Copy unchanged ("Tracking is off" for a permission cause, "Tracking has stopped" with "You are on the move but trackex is not recording. Tap to resume." for not running).
- Pre-armed "Tracking is off" (R1-ALERTS): while the phone records movement one notification stays pending ten minutes ahead, pushed by every usable fix (an open stay stores nothing but still pushes it) and removed at once on a pause, a zone sleep or Stop and exit. Location is checked on every wake (launch, foreground, unlock, authorisation change, location event, upload session, Health delivery); a Location alert that was not delivered is tried again on the next wake, and one made stale by access coming back is taken back and not shown in front.
- Known iOS limit (lead ruling): an app already paused or asleep in a zone has nothing pending. If Always is revoked or Location Services switched off while it is suspended and no later wake comes, no app code runs and nothing alerts until the next wake or the owner opens the app.
- In the app: the stop banner on the map (see the map screen) and the red status dot, until tracking runs again. Opening the app from the notification tap re-arms as now; if a permission must change, Fix opens iOS Settings.

### Import

Pushed from the menu. Dark grouped list (`surfaceBase` background, `surfaceRaised` rows, `hairline` separators).

- **Apple Health**: status row with glyph: `statusOK` dot "Background import on"; not allowed: explanation and "Allow Health and import" (`trackexAccent` capsule). "Import Health routes now" as a plain accent text button. Footnote "New workout routes are added automatically in the background."
- **Files**: "Choose GPX files" (accent text button), footnote as now.
- **Running**: a determinate `trackexAccent` progress bar on `surfaceControl`; a Health import shows "120 of 640 workouts, 48,200 points" in `caption` tabular, a GPX file its points read and kept.
- **Results**: one section per import with the report rows as now, values tabular. Errors: `exclamationmark.triangle` in `statusError`.

### Settings, pairing, onboarding

- Settings: the same dark grouped list. The notifications-off card at the top uses `statusPending` for its glyph and title. Sections and rows as before (they satisfy M03-T09), with Quarantined points now Held back points and a "Pair again" row under the pairing line; the build line in `footnote` `textTertiary`.
- Pairing: dark screen, the invitation field in `code`, Paste, Scan (live camera QR scan) and Picture (photo picker, the fallback where the camera cannot scan) as `surfaceControl` buttons, Pair as the accent capsule. Camera access is asked on the first Scan. The scanner accepts only a code that reads as a trackex invitation; any other QR code is ignored and a line under the camera says so. A camera restricted by Screen Time says that Settings cannot help. A pairing sheet also shows why pairing was lost and "Not now".
- Onboarding: one dark page per step. A large glyph in `trackexAccent` (`heroSymbol`: `location.fill`, `bell.badge.fill`, `link`, `heart.fill` for the Health import step), title (`pageTitle`), two or three lines of `bodyText` in `textSecondary`, one accent capsule button at `TTLayout.buttonHeight`, page dots at the bottom. The text scrolls at large sizes while the buttons stay in view. Four steps: Location (when it is not Always and precise, a note naming the cause and an Open Settings button; the step moves on by itself when Location is fixed), notifications, pairing (with "Not now"), then places to leave out (one plain line and a button to Zones) above the Health import. The phone asks for no Motion access: it records from location alone.
- Watch (Settings): a read-only list from the last word the phone received from the watch. State (marked ", last known" when the last contact is over 12 hours old), Last contact, and "Sent, not yet saved" ("None known", "1 group of points", "Unknown" when the phone cannot read its own record), with the footnote that recent points may still be on the watch. A `statusPending` line, "No word from the watch for 14 hours. It may not be tracking.", appears when the last state was Armed or Tracking and the contact is that old; the restart line ("Open Trackex on the watch and tap Re-arm") shows when the watch restarted.
- The iPhone app is portrait only.

### Watch app

A tracker, not a display. One screen, no scrolling on the 49 mm Ultra 2, black (`surfaceBase`) background.

- Centred glyph (`watchGlyph`) over the state word (`watchState`), both in the state colour.
- One caption (`watchCaption`, `textSecondary`), two short lines: the phone and the handover ("312 waiting · last 10:42", or "All handed over · 10:42", or "Never handed over"). This keeps the four facts M04-T04 requires in the least space. The phone line claims only what the watch knows: "Phone with you" (a recent heartbeat), "Checking for phone" (the watch has asked the phone and waits for its answer), "Phone is elsewhere" (A is tracking after taking over and the phone is in touch again, but has not been heard from since the takeover, for example after it answered from far away; until a heartbeat from after the takeover), "Phone left behind" (A is tracking because the phone is out of touch), "No word from phone since 10:42" or "No word from phone" (quiet while the watch is not tracking: the phone may be in the next room). When the watch cannot record, the line is the fix instead: "Allow location in Settings" or "Turn on Precise Location".
- One full-width capsule control at the bottom (`watchControl`): Stop on `surfaceControl` with `textPrimary`; "Turn on tracking" (starting under B, arming under A, the same name as the Action button shortcut and the nudge notification) on `trackexAccent` with `onFill`; Re-arm on `statusError` with `onFill`.

| state | glyph | colour | word | control |
|---|---|---|---|---|
| full | `location.fill` | `trackexAccent` | Tracking | Stop |
| zoneSleep | `moon.fill` | `trackexAccent` | In a zone | Stop |
| dormant (A, normal) | `location` | `textSecondary` | Armed | Stop |
| idle (B, normal) | `location` | `textSecondary` | Idle | Turn on tracking |
| idle (A) | `location.slash` | `statusPending` | Not armed | Turn on tracking |
| stopped | `location.slash` | `textSecondary` | Stopped | Turn on tracking |
| blocked (armed or tracking, location off or not precise) | `location.slash` | `statusError` | Location off or Precise off | Stop |
| needsReArm | `exclamationmark.circle.fill` | `statusError` | Re-arm | Re-arm |

### Complication

Glyph first: the glyph shapes from the watch table carry the state, so the complication still reads when Wayfinder's night mode tints everything red. The glyph is `widgetAccentable`; its tint is the state colour (normally `trackexAccent`, `statusError` for re-arm).

- **Circular**: the glyph alone, large.
- **Corner**: the glyph, with a curved label of the waiting count when points wait, otherwise the state word.
- **Rectangular**: glyph and state word on the first line (`watchState`), a second line only when there is something to act on: the fix when the watch cannot record ("Allow location in Settings", "Turn on Precise Location"), "Tap to restore tracking" after a restart under A, or "312 waiting". It never repeats the phone line.
- **Inline**: "Trackex · Tracking".
- **After a restart** the complication looks again about every 15 minutes, without the app running. Under A an armed or tracking state from an earlier boot reads "Re-arm"; under B a tracking state from an earlier boot reads "Idle", because nothing needs re-arming and nothing is recording. A boot time that moves while the app runs is a clock correction and is adopted, not shown as a restart.
- Tap opens the app as now.

## Day route speed colour

`GlowRenderCore` colours each line by its mean speed, and `TrackLine` carries only `meanSpeed` (DEC-017), so the seam types stay as they are. `DayRoute.lines` cuts each segment into stretches whose edges fall on the same stop of the speed ramp, one line per stretch with that stretch's mean speed; neighbouring stretches share their boundary point, so the route stays continuous and changes colour along its way (the walk violet, the motorway stretch yellow). The all-time map stays one line per segment.

## Accessibility

- All type is a text style; layouts allow Dynamic Type up to the accessibility sizes (the pill truncates the day count first, then the title).
- Every tap target is at least `TTLayout.minimumTapTarget` (44 pt).
- Status is always glyph plus words; colour is never the only signal.
- Reduce Transparency: floating surfaces become opaque `surfaceRaised`. Reduce Motion: strips fade instead of sliding.
- VoiceOver: the status dot reads its state ("312 points waiting, hub unreachable"; held-back points read "held back"), the pill reads "Period: 2026, 214 days", the legend reads its range.

## Proposed implementation tasks

For the lead to turn into tasks through change control. Ownership notes follow ARCHITECTURE.md. Each keeps `scripts/lint-design.sh`, `scripts/swift-test.sh TrackexUITests` and `scripts/build-apps.sh` passing.

1. **Trackex palette and dark-only colour sets.** Files: `Sources/TrackexUI/Resources/Colors.xcassets/**`, `Sources/TrackexUI/DesignSystem/ColorPalette.swift`, `Sources/TrackexUI/DesignSystem/BackgroundGradient.swift`, `Sources/TrackexUI/DesignSystem/TeslatlasPremiumUI.swift` (`TTUI` surfaces), `Tests/TrackexUITests/DesignSystemTests.swift`; call sites in `App/**` for the renamed tokens. Done: every colour set in the colour tables exists with one value; the retired names are gone and every call site uses the mapping above; a test checks `textPrimary` and `textSecondary` reach 4.5:1 and `trackexAccent` 3:1 on `surfaceBase` and `surfaceRaised`.
2. **Type and layout tokens.** Files: `Sources/TrackexUI/DesignSystem/TeslatlasPremiumUI.swift`. Done: `TTType`, `TTLayout` and `TTRadius` match the tables (no `.rounded`, tabular figures where listed, the new tokens present).
3. **Route colour tokens in the renderer.** Files: new `Sources/TrackexUI/DesignSystem/TTRoute.swift`, `Sources/TrackexUI/Map/Render/GlowRenderCore.swift`, `Sources/TrackexUI/Map/GlowOverlay.swift`, `Sources/TrackexUI/Map/MapSpeedLegend.swift`, `App/iOS/Day/DayRoot.swift` (day style), `Tests/TrackexUITests/Render/**`. Done: the renderer and legend hold no colour literal and no glow constant; the speed colour follows the five stops on the square-root scale (a test checks the colour at 0, walking, cycling, 50 km/h and 130 km/h); the legend ticks sit at their ramp positions; `ZoneClip` still passes.
4. **Dark-only appearance.** Files: `App/iOS/Info.plist` (`UIUserInterfaceStyle` Dark; watchOS is dark already). Done: the iPhone app renders dark with the device in light mode (simulator check).
5. **Design lint covers render colours and bare fonts.** Files: `scripts/lint-design.sh` and its test. Done: the lint also fails on `CGColor(` colour literals and on bare text-style fonts (`.font(.headline)` and the like) outside the design system, with a seeded failing case each; the tree passes after tasks 3, 11 and 12.
6. **Map-rooted navigation without a tab bar.** Files: `App/iOS/Shell/RootView.swift` (ios-shell, outside its finished writer chain, so this needs the lead's change control), `App/iOS/Map/**`. Done: the map is the root of one `NavigationStack`; the menu button reaches Zones, Import, Sync and Settings; no tab bar shows; Settings keeps its rows and the Diagnostics entry.
7. **Floating map chrome, period pill and time strip.** Files: `Sources/TrackexUI/Map/MapControls.swift` (split into pill, round buttons and strip), `Sources/TrackexUI/Map/MapModel.swift` (year and month distance totals from the days list), `Sources/TrackexUI/Map/MapSpeedLegend.swift`, `Tests/TrackexUITests/Map/**`, `AppUITests/**` (identifier moves). Done: the map matches `mockups/map.html`; the strip chooses all time, a year, a month and a day and redraws from the cache; `tools/e2e/ui-test.sh` passes with the moved identifiers.
8. **Status dot and Sync sheet.** Files: new `Sources/TrackexUI/Map/MapStatusDot.swift`, a Sync sheet view in `App/iOS/Shell/**` (it reads `AppModel.outboxStatus`, the history staleness and the notification answer), `App/iOS/Map/**`. Done: the dot is hidden, amber or red exactly per the map section, with a unit test of that state mapping; the sheet matches `mockups/sync.html`.
9. **Stop banner on the map.** Files: `App/iOS/Map/**`, `App/iOS/Shell/Permissions.swift` (expose the current location authorisation and accuracy). Done: with Location set to While Using, off, or precise location off, the map shows the banner with the right cause and Fix; it disappears when tracking runs; simulator check for While Using and off.
10. **Day view as a full map with a figures strip.** Files: `App/iOS/Day/**`, `Sources/TrackexUI/Charts/**`, `Tests/TrackexUITests/Charts/**`. Fold into M05-T04 if that task is still open. Done: matches `mockups/day.html` (collapsed, expanded, cached); previous and next day step through days with history; delete-this-day behaves as M05-T04 requires.
11. **Zones screen restyle.** Files: `App/iOS/Zones/**`. Done: dark muted map, amber rings, hint chip, restyled panel and purge result line as in `mockups/zones.html`; long press, radius range and purge offer unchanged.
12. **Import, Settings, pairing and onboarding restyle.** Files: `App/iOS/Import/ImportView.swift`, `App/iOS/Shell/SettingsScreen.swift`, `App/iOS/Shell/Onboarding.swift`, `App/iOS/Shell/Pairing.swift`, `App/iOS/Shell/Permissions.swift` (view parts only). Done: matches `mockups/screens.html`; no bare system fonts remain; behaviour unchanged.
13. **Minimal watch screen.** Files: `App/Watch/UI/**`. Done: matches `mockups/watch.html` for every state in the watch table; no scrolling on a 49 mm simulator; the four M04-T04 facts and the control remain.
14. **Glyph-first complication.** Files: `App/WatchWidget/**`. Done: circular, corner, rectangular and inline families show the glyph per state as in `mockups/watch.html`, the glyph is `widgetAccentable`, and the colour mapping matches the watch screen.

Order: 1 to 5 first (tokens and lint), then 6 before 7, 8 and 9; 10 to 14 after 1 to 3 and independent of each other.
