# Trackex design

Visual and interaction design for the iPhone app, the Apple Watch Ultra 2 app and its complication. The November 2026 compact layout builds on the palette, route rendering and tracker behaviour agreed with G on 13 November. Mockups: `docs/design/mockups/index.html` (open in a browser; no server needed).

Every colour and font named here becomes a token in `Sources/TrackexUI/DesignSystem/` (colour sets in `Sources/TrackexUI/Resources/Colors.xcassets/`). Nothing outside that module names a colour or a font; `scripts/lint-design.sh` enforces it. The hex values below are the token values, written once here and once in the colour sets; the mockups read the same values from `docs/design/mockups/tokens.css`.

## Decisions

| topic | decision |
|---|---|
| Mood | Night instrument: near-black surfaces, neutral greys, one warm amber that is both the route glow and the app accent. The routes are the only colour on the map. |
| Appearance | Dark only, phone and watch. No light palette. |
| All-time route colour | One amber glow, brightness by visit frequency (additive with a soft ceiling, so a busy route stays amber). |
| Speed colour | Perceptual warm ramp, violet to magenta to orange to pale yellow, on a square-root scale so walking, cycling, town and motorway speeds all separate. |
| Map chrome | One leading-aligned period bar with a trailing Status button. Speed is the only floating button at the foot. |
| Base map | A neutral veil over muted dark cartography damps land colour. Routes, symbols and attribution retain their original contrast. |
| Period navigation | A disclosure on the period opens the distance strip. Previous and next step within that period. |
| Zones and deleted areas | Clip routes at their edges. Draw zone rings only in the Zones editor. |
| Status and recovery | The ellipsis opens Status in one tap. Waiting or held-back data gives that button a glyph and short label. A stopped tracker gets a persistent cause and Fix directly under the bar. |
| Day view | Back, date and three tabular figures share the top surface. A chart button opens Day details. |
| Sync and Settings | Status owns the four upload readings. Upload details, Hub and Watch each sit one level below. Zones and Import open from Status. |
| Zones editing | Full-height map with a content-sized list or editor at the foot. One Add zone here control marks the placement workflow. |
| Numbers | SF Pro text styles with tabular figures and local units. |
| Watch app | Glyph beside state word, two lines of context and one full-width tracking control. |
| Complication | Glyph first: the glyph's shape carries the state, so it reads in Wayfinder's red night mode. |

## Principles

1. **The map is the product.** Chrome floats, is small and is translucent. Nothing sits permanently over the map that the map does not need.
2. **One colour means one thing.** Amber is the route and the accent. Status colours (pending, error, OK) appear only where a status is being reported. Speed colours appear only in speed mode and on the day route.
3. **Quiet when healthy, unmissable when broken.** A healthy app shows no status at all. Waiting data labels the Status button. A stopped tracker gets a persistent action row.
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

Floating surfaces (map and day bars, map buttons, time strip, legend and stop row) use `TTUI.barSurface`, which is `.regularMaterial` in the dark environment with a `hairline` border. With Reduce Transparency on it falls back to `surfaceRaised` at full opacity.

### Accent, route and status

| token | colour set | hex | use |
|---|---|---|---|
| `trackexAccent` | `TrackexAccent` | `#FFA845` | the accent: primary buttons, selected chips, active toggles, zone rings, watch tracking glyph (9.9:1 on `surfaceBase`) |
| `onFill` | `OnFill` | `#17100A` | text and glyphs on any accent or status fill |
| `routeGlow` | `RouteGlow` | `#FF9E33` | the all-time glow colour, drawn by `GlowRenderCore` with the `screen` blend (additive, soft ceiling) |
| `statusPending` | `StatusPending` | `#F4C452` | something waits: unsent points, pending deletion, cached map, notifications off |
| `statusError` | `StatusError` | `#FF6159` | tracking stopped, held-back points, re-arm needed, reported errors |
| `statusOK` | `StatusOK` | `#5FD49B` | "everything is on the hub" in Status, confirmed zone purge and Health background import on |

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
| `bannerTitle` | subheadline semibold | new: stop row and Status headline |
| `bannerBody` | footnote | new: stop banner cause line |
| `watchGlyph` | title2 semibold | new: watch state glyph |
| `watchState` | title3 semibold | new: watch state word |
| `watchCaption` | footnote, tabular | new: watch caption line |
| `watchControl` | body semibold | new: watch control label |

Widget and complication text uses `watchState` (rectangular title), `watchCaption` and the system defaults for inline and corner slots.

## Space, shape and motion

Default sizes below are points at the system Large text size. New tokens go in the existing design system. Bars measure their children before choosing a layout.

| Token | Value | Application |
|---|---|---|
| `TTLayout.compactBarHeight` | 36 pt | Minimum *drawn* single-line bar height. Centre its background in a layout row at least 44 pt high. |
| `TTLayout.barDivider` | 16 pt | Height of the vertical hairline before Status in a single row. Omit in a stacked layout. |
| `TTOpacity.mapVeil` | 0.50 | Composite the existing neutral `surfaceRaised` (#131518) at 50% over base cartography. |
| `TTLayout.zonePeekRows` | 3 | Maximum number of full rows in the resting list before it scrolls. |

Use existing `mapChromeTop` (3 pt below the top safe area), `mapEdgeInset` (12 pt either side), `floatingButton` and `minimumTapTarget` (44 pt), `TTRadius.floating` (16 pt) and `TTSpace` (4/8/12/16/20 pt). Bars use `TTUI.barSurface` and a 0.5 pt `hairline` border. Single-line bars have capsule ends, multiline surfaces have 16 pt corners. Neighbouring targets occupy distinct layout cells of at least 44 × 44 pt. Allocate the cells before drawing the background. The unused 4 pt above and below a 36 pt bar belong to those cells. All interactive rows, chips, slider, close controls and watch control obey the same minimum. Figures are read-only and can sit closer together.

### Base cartography

Apply the muted, flat standard MapKit configuration to all three maps in dark appearance. Exclude POIs and traffic. Draw a world-covering, uniform fill at the roads overlay level, below the glow overlay in drawing order. On Zones put the same fill below all circles and the user annotation. Use only the two tokens in the veil recipe above. For each sRGB component the intended swatch is 0.5 × base + 0.5 × surfaceRaised. This halves land-cover chroma and preserves road hierarchy. The layer has no outline, accessibility element or gesture. Keep MapKit labels and attribution above it. Keep it installed across filter, style, pan and zoom changes, including an empty map. Maintain one veil per map. Reduce Transparency affects controls only. Compare the same fixture viewport with park, water, road and a single-visit route. The glow, speed ramp and zone strokes use their full source colours above the veil.

## Screens

### All-time map

Full-bleed map at the root of the phone navigation stack. One top surface (`map.bar`) spans the width inside the insets. In reading order:

1. Previous (when applicable), a flexible leading-aligned period title and count, then Next. The full title/count area opens the strip. Use `mapPill` for "All time" or the localised period, `mapPillDetail` for "1,284 days", a small down chevron beside the title (up while open) and 8 pt between text groups. All time omits both step controls. At a boundary keep the corresponding step cell present and disabled. Retain `map.period`, `map.dayCount` as readable text, `map.previous`, `map.next` and the single-day VoiceOver action "Open day".
2. A divider, then `map.menu`, labelled "Status". Healthy or still checking shows only a neutral ellipsis. For a pending issue replace it with the headline glyph and "Waiting", "Saved copy", "Pair" or "Alerts off" according to the Status priority below. Show "Held back" for a held-back operation. Use the glyph tint for severity and primary text for the word. While saved history has waiting points, append the tabular count to "Saved copy" (e.g. "Saved copy · 12"). The accessibility value includes the full cause and count. Opening this button always goes directly to Status. During a stop the dedicated row carries the state and the Status button returns to its neutral ellipsis.
3. Try one line, then wrap the count below the period. If the complete title and controls still cannot fit, or at any accessibility size, give period and count the full width in a first row with 12 pt side padding. Wrap the full title, then the full count. Put previous/next together at the leading edge of a second row with Status trailing. Omit the pair at All time. An unusually long status word can wrap in its own cell. No shrinking, ellipsis in the date or hidden count.

**Stop row.** Stack directly after the bar with 4 pt between hit rows. Same insets, minimum 36 pt drawn, 8 pt horizontal padding. Show `location.slash.fill` in `statusError`, "Tracking stopped" (`bannerTitle`), a middot and the cause (`bannerBody`, secondary), then "Fix" in primary text on `surfaceControl`. Only the glyph carries a status tint. Allow the cause to move below the title, then Fix below the copy if necessary. The cause text comes from permissions: "Location is off", "Location is set to While Using", "Precise location is off" or "Location is not set up". Fix opens iOS Settings for permission changes. A confirmed runtime stop uses "Recording is paused" and the existing resume action when that signal is available. Never infer this from an empty route or a delayed upload. Refresh permissions on foreground. The row lasts for the episode and cannot be dismissed. Retain `map.stopBanner`, `map.stopBanner.cause`, `map.stopBanner.fix`. Keep the existing stop notification, once per episode, including its tap-to-resume behaviour.

**Time strip.** One vertical stack in this order: bar, stop row when present, strip. Give the strip an 8 pt gap, 12 pt internal padding, 16 pt corners. The stop row keeps its position when the strip opens. Use independently scrolling horizontal rows for All time and years, then twelve named months, then the localised calendar. Each selection filters immediately from cache. Selectable days have distance dots, selected chips/days have an amber outline and selected trait. Grey out unavailable dates. Year/month distances scale to the largest bar in that row (22 pt). Scroll the selection into view. When seven day targets with their scaled numerals cannot fit, use a vertical list of full localised dates for that month with the same availability and distance semantics. Keep `map.strip` and all `map.strip.*` identifiers. Tap period again, tap bare map, or use accessibility escape to close. An upward swipe closes from the strip's top edge only so scrolling a long calendar works. The first map tap closes without opening a day. Move VoiceOver focus to the current selection on opening and to period on closing.

**Vertical fit.** Reserve the bottom speed/legend hit region, home inset and attribution. Scroll the strip within the remaining height. If the wrapped stop row and bar would leave less than a 44 pt strip viewport, show the same stack as a full-height scroll surface within the safe areas, including period and Fix at the top. Closing the strip restores the map. When the strip is closed and top chrome alone exceeds available height, scroll that chrome within the available height.

**Lower map.** Speed (`map.speed`) stays 44 × 44 pt at bottom trailing, 12 pt inside the safe area. On uses accent fill, `onFill` glyph and selected trait. `map.speedLegend` at leading uses the existing 200 pt legend with 6 pt ramp and localised ticks. Keep the existing 28 pt vertical clearance above the safe bottom edge for attribution at leading. Stack legend above speed if they cannot share a row. Where enlarged ticks collide, put the values in a wrapping text list with units below the ramp. Use actual chrome bounds for route fit, cards and collision avoidance. The map pans through unused space. A route tap opens Day.

Keep `map.loading` (2 pt accent progress below the period), `map.stale` on the saved-copy text inside the Status button when that condition leads, `map.empty` ("No routes yet. Trackex records as you move." or "Your first points are waiting to upload."), first-load failure with Try again, pairing-loss card with Pair and Not now on the pairing sheet, and restoring-zones actions. Use the existing pairing-specific copy for never paired, expired/revoked or changed certificate. Restore and pairing cards stack above the measured bottom controls, scroll together if space is short, and resume after the strip closes. The strip takes priority over these cards while open.

### Day view

Use the same map treatment and clipping, with the speed-coloured day route. One 12 pt inset surface at the top: Back, Previous day, centred date (`mapPill`), Next day in a minimum 44 pt navigation row. Below it, a single centred `caption` line, e.g. "42.7 km · 1 h 15 min · Max 118 km/h", 4 pt below the navigation row, 8 pt bottom padding. Announce Distance, Duration and Max speed individually with full units. A missing speed displays a dash and reads "Not available". Use an `arrow.left` for Back and smaller chevrons for period steps. Use the actual neighbour list and keep boundary steps disabled. A cached day adds the existing cause glyph and `dayCaption` below the figures. Keep `day.back`, `day.pill`, `day.previous`, `day.next`, `day.route` and `day.cached`. New summary group `day.summary`.

At AX sizes or insufficient width put the wrapped date first, Back/Previous/Next on their own row, then the three figures wrapping between complete readings. Allow a vertical stack. Scroll the bar if necessary, keeping the chart control reachable. Fit the route to the exposed map using the measured bar and safe-area insets plus 12 pt clearance. At rest only the 44 pt `chart.xyaxis.line` button, labelled "Day details" (`day.details`), sits at bottom trailing. When details opens, fit once to the map above the settled detent if it has room for the route. Restore the pre-sheet camera on dismissal. Keep MapKit attribution in the exposed viewport while a medium sheet is open.

**Day details** (`day.detailsSheet`). Open at medium, large at accessibility sizes. Keep an explicit "Done" (`day.detailsDone`) and native swipe dismissal. Scroll one column. Use 16 pt side insets and 12 pt section gaps. Start with all four named readings including Mean speed (2 × 2, one column when labels/values need it), then "Speed over time", existing 140 pt scrub chart/readout, local units, axes and Slow/Fast ramp, or "No speed was recorded for this day." Preserve chart accessibility. Follow with "Export GPX" (`day.exportGPX`, only when export is allowed and points exist) and "Delete this day" (`day.delete`) as separate 44 pt rows. Use a trash glyph and primary text for the destructive row, native destructive styling in the confirmation. Export uses the existing clipped data and system share sheet. Confirm "Delete this day?" with "Every point of this day is removed from this phone and from the hub." Cancel stays in details. Keep local deletion, pending/held-back/failed messages and Back to map while pending. On hub confirmation return to the map. Dismiss details as soon as local removal succeeds so the existing deletion panel is visible. Change its Settings reference to "Upload details in Status". Preserve existing loading, no-day and retry states.

### Status (replaces Sync and Settings)

One tap on the trailing map button presents a sheet with a navigation stack on `surfaceBase`. Default medium, draggable to large, initially large at accessibility sizes. A 44 pt header contains "Status" and "Done" (`status.done`). Dismiss back to the current camera, period and speed selection. If the time strip was open, close it before presenting Status and restore focus to the Status button on dismissal. Use 16 pt side insets, 8 pt between sections and one scrolling body. A long header/action wraps, with the action beneath, then scrolls as content. Avoid an unscrollable column of pinned headers.

Use one shared priority decision for the map and sheet. First applicable **known** condition wins. Unknown values never imply zero or a successful upload. Each header pairs its glyph with these words:

| Order | State | Headline and treatment |
|---|---|---|
| 1 | Tracking stopped | `location.slash.fill` "Tracking stopped", error, full cause, Open Settings for permissions or Resume for a reported runtime stop. |
| 2 | Held-back points or other held-back operations | `exclamationmark.triangle.fill` "3 points held back" or "An upload was held back", error. |
| 3 | Pairing lost | `link.badge.plus` "Not paired", "Pairing expired" or "Hub certificate changed", pending, existing explanation and Pair. |
| 4 | Saved history | Existing cause glyph and phrase, including "Hub unreachable" or "Hub catching up", pending. |
| 5 | Waiting points, deletions, other operations (in that order) | `arrow.up.circle` "312 points waiting", "1 deletion waiting" or "Upload waiting", pending. |
| 6 | Notifications refused | `bell.slash` "Notifications are off", pending, existing explanation and Open Settings. |
| 7 | Unknown outbox or history | `arrow.triangle.2.circlepath` "Checking the outbox" or, for a known empty queue with no history response, "Nothing waiting to upload", neutral. Unknown permission state also stays neutral ("Checking tracking"). |
| 8 | Current hub history, known empty queue, tracking available | `checkmark.circle.fill` "Everything is on the hub", OK. |

Show a secondary issue at its natural location even when a higher priority issue owns the headline. Refused alerts get one explanation and Open Settings in Status if another issue leads. Lost pairing always shows on the Hub row. If pairing has lapsed and the headline has a different cause, put Pair beside the Hub summary (`sync.pair`); opening Hub also gives access to pairing. Do not repeat the headline's cause or action as a second card for the same issue.

| Placement | Contents and actions |
|---|---|
| Summary (`status.metrics`) | Four read-only cells on one `surfaceRaised` surface with internal hairlines: Waiting (points), Held back (points), Deletions (pending count), Last upload. Value `metricSecondaryValue`, label `caption`, 8 pt padding. Show local time today, short date earlier, "Never" if known never, dash if unknown. VoiceOver gives full date and time, unit, label and value. Show all four in order. Reflow to 2 × 2 when any cell cannot fit, then labelled single-column rows at AX sizes. |
| Upload details (`status.upload`) | Single 44 pt disclosure. Show a short summary such as "History updated 10:42" or "Held back" with the warning glyph. Its child shows Queue (items and points), full last upload, history timestamp/source, saved-copy cause including hub catching up vs unreachable vs lost pairing, and pending points/deletions explanations. Use existing SyncText and SettingsText formatters, pluralisation and unknown states. Show the count of held-back operations as well as held-back points when relevant, the reported hub reason codes verbatim and the existing local-retention and retry explanation. Leave codes selectable. A held-back deletion can coexist with zero held-back points. Send again requeues retryable points once. Held-back deletions stay listed with the reason and cannot be replayed. With only such deletions show the explanation without an enabled retry. Automatic flushing continues. |
| Watch (`status.watch`) | Last reported state and contact, e.g. "Armed · 10:42", or the no-contact text. Preserve the "last known" qualifier after 12 hours. Open the existing Watch screen with State, Last contact, Sent, not yet saved, outstanding group count/unknown, batches caveat, stale contact warning and restart/Re-arm instruction. |
| Zones and Import | 44 pt disclosures with existing `map.menu.zones` and `map.menu.importData`. Dismiss Status, then push the full-screen feature onto the map stack. Back returns to the map. Preserve direct onboarding/restore routes to Zones. |
| Hub (`status.hub`) | Show current pairing summary. Its child shows full Address, pairing state, expiry/max-lifetime warning, Pair or Pair again, confirmation before forgetting a valid pairing, errors, scanner and Not now. |
| Footer (`status.build`) | Existing "build N" in `footnote` with a 44 pt target. Five taps still opens Diagnostics with its existing identity, logs, exports and pilot controls. Provide the equivalent VoiceOver custom action "Open diagnostics". |

Keep `sync.sheet`, `sync.headline`, `sync.openSettings`, `sync.sendAgain`, `sync.pair` and `settings.pairAgain` on the surviving views/actions. Secondary pages within Status (Upload details, Watch, Hub, Diagnostics) use Back to Status. Opening a child expands to large. On return restore focus to its disclosure. Refresh on foreground and live model updates. Avoid duplicate upload rows in the navigation list.

Use `status.waiting`, `status.heldBack`, `status.deletions` and `status.lastUpload` on the four readings, `status.uploadDetail` and `status.hubDetail` on the child screens. The ellipsis, status substitution and stop row all read the same state snapshot. Reuse the current permission, freshness, pairing and outbox sources. Refreshing one source keeps the last known values of the others.

### Zones

Full-height muted map behind a compact back/title bar ("Zones", or "Zone" during editing). Use the same insets and 44 pt back target. Keep the last-position start (about 1 km across), user location, 60 km camera ceiling, existing zone strokes (1.5 pt normal, 3 pt selected) and light/medium accent fills. Map attribution sits in the exposed map above the panel. No route history on this screen.

- **Idle.** A bottom panel (`zones.panel`) on opaque `surfaceRaised` with 16 pt top corners, 12 pt top padding, 16 pt sides and safe bottom padding. Size to a count heading and up to three 44 pt name/radius rows with chevrons. For more rows, scroll the list in place. At accessibility sizes the height cap is the space below the top bar, with each row free to grow and the radius wrapping below the name. With zero zones show only "No zones" in the panel. One 36 pt capsule (44 pt hit area), centred horizontally 8 pt above the panel, says "+ Add zone here" (`zones.addHere`). Without a valid location or a user-moved centre show the disabled "Move the map to the place first". A non-interactive cross marks the centre of the *visible map between the bar and panel*. Convert that marked screen point to the draft location, including after panel resizing. Long press still adds at the pressed position. Tap an existing row to centre and edit. Keep swipe-to-delete and its confirmation.
- **Editing.** Replace the list with a content-sized editor (`zones.editor`), hide the add capsule and cross, keep the selected/draft ring centred in the visible map. Three groups separated by 8 pt: 44 pt minimum Name field, Radius with tabular value and adjustable slider (10 m to 5 km in 10 m steps, endpoint labels and `zoneRadiusSlider`), then Cancel / Delete / Save with equal minimum targets. Use `zones.name`, `zones.cancel`, `zones.delete` and `zones.save` for the editor controls. Delete is for an existing zone. Use accent fill for Save, a trash glyph for Delete and a native destructive confirmation. Preserve Cancel, in-flight Save disablement, validation and error feedback. An edit exits through Save or Cancel. Resizing the panel retains the draft.
- **Large type and keyboard.** Name and radius values wrap above their controls. Stack action buttons in order when they cannot fit across. Expand a short panel to the natural content height up to the space below the back bar, then scroll the list/editor. The keyboard reduces that space and scrolls the focused field into view. Keep Cancel and Save in the same scroll view. With the keyboard dismissed the resting panel shrinks to content again.
- **Purge and restore.** Retain "Remove points inside this zone?", its existing zone-specific explanation, hub consequence and Remove / Keep. Keep the separate zone-delete confirmation about retained points showing again. Show the actual purge result plus Done above the list (`zonePurgeResult`): clock and pending, check and local/hub counts on confirmation, warning and reason if held back or failed. The restoring-zones card and all its choices remain available from the root.

### Stop alert

- Notification: one per episode as now. Copy unchanged ("Tracking is off" for a permission cause, "Tracking has stopped" with "You are on the move but trackex is not recording. Tap to resume." for not running).
- Pre-armed "Tracking is off" (R1-ALERTS): while the phone records movement one notification stays pending ten minutes ahead, pushed by every usable fix (an open stay stores nothing but still pushes it) and removed at once on a pause, a zone sleep or Stop and exit. Location is checked on every wake (launch, foreground, unlock, authorisation change, location event, upload session, Health delivery); a Location alert that was not delivered is tried again on the next wake, and one made stale by access coming back is taken back and not shown in front.
- Known iOS limit (lead ruling): an app already paused or asleep in a zone has nothing pending. If Always is revoked or Location Services switched off while it is suspended and no later wake comes, no app code runs and nothing alerts until the next wake or the owner opens the app.
- In the app: the stop row under the map bar (see the map screen) and the Status headline, until tracking runs again. Opening the app from the notification tap re-arms as now; if a permission must change, Fix opens iOS Settings.

### Import

Opened from Status. Dark grouped list (`surfaceBase` background, `surfaceRaised` rows, `hairline` separators).

- **Apple Health**: status row with glyph: `statusOK` dot "Background import on"; not allowed: explanation and "Allow Health and import" (`trackexAccent` capsule). "Import Health routes now" as a plain accent text button. Footnote "New workout routes are added automatically in the background."
- **Files**: "Choose GPX files" (accent text button), footnote as now.
- **Running**: a determinate `trackexAccent` progress bar on `surfaceControl`; a Health import shows "120 of 640 workouts, 48,200 points" in `caption` tabular, a GPX file its points read and kept.
- **Results**: one section per import with the report rows as now, values tabular. Errors: `exclamationmark.triangle` in `statusError`.

### Pairing and onboarding

- Pairing: dark screen, the invitation field in `code`, Paste, Scan (live camera QR scan) and Picture (photo picker, the fallback where the camera cannot scan) as `surfaceControl` buttons, Pair as the accent capsule. Camera access is asked on the first Scan. The scanner accepts only a code that reads as a trackex invitation; any other QR code is ignored and a line under the camera says so. A camera restricted by Screen Time says that Settings cannot help. A pairing sheet also shows why pairing was lost and "Not now".
- Onboarding: one dark page per step. A large glyph in `trackexAccent` (`heroSymbol`: `location.fill`, `bell.badge.fill`, `link`, `heart.fill` for the Health import step), title (`pageTitle`), two or three lines of `bodyText` in `textSecondary`, one accent capsule button at `TTLayout.buttonHeight`, page dots at the bottom. The text scrolls at large sizes while the buttons stay in view. Four steps: Location (when it is not Always and precise, a note naming the cause and an Open Settings button; the step moves on by itself when Location is fixed), notifications, pairing (with "Not now"), then places to leave out (one plain line and a button to Zones) above the Health import. The phone asks for no Motion access: it records from location alone.
- The iPhone app is portrait only.

### Watch app

Below the system clock, use the 49 mm Ultra 2 safe area, 12 pt horizontal insets and `surfaceBase`. Centre the glyph and word in a single baseline-aligned row, separated by 8 pt (`watch.state`). Use the table below for colour and action, with primary text for the secondary-tone word. Preserve the one-second hold on the state for pilot diagnostics and expose it as a VoiceOver custom action. Give that gesture a minimum 44 pt target. Allow 8 pt before the captions and at least 8 pt before the bottom control. At default text size all content fits on one screen. If the state does not fit alongside the glyph, wrap the word then stack the glyph above it. Let both captions and the button label grow; use a single Crown-scrollable column when the full content exceeds the safe height. Keep the control in the scroll content in that case. Avoid forced single lines and scale-to-fit.

- One caption (`watchCaption`, `textSecondary`), two short lines: the phone and the handover ("312 waiting · last 10:42", or "All handed over · 10:42", or "Never handed over"). This keeps the four facts M04-T04 requires in the least space. The phone line claims only what the watch knows: "Phone with you" (a recent heartbeat), "Checking for phone" (the watch has asked the phone and waits for its answer), "Phone is elsewhere" (A is tracking after taking over and the phone is in touch again, but has not been heard from since the takeover, for example after it answered from far away; until a heartbeat from after the takeover), "Phone left behind" (A is tracking because the phone is out of touch), "No word from phone since 10:42" or "No word from phone" (quiet while the watch is not tracking: the phone may be in the next room). When the watch cannot record, the line is the fix instead: "Allow location in Settings" or "Turn on Precise Location".
- One full-width capsule control at the bottom (`watch.control`, at least 44 pt high, outlined with primary text in Always On) (`watchControl`): Stop on `surfaceControl` with `textPrimary`; "Turn on tracking" (starting under B, arming under A, the same name as the Action button shortcut and the nudge notification) on `trackexAccent` with `onFill`; Re-arm on `statusError` with `onFill`.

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

## Accessibility and evidence

- Use Dynamic Type through AX5, semantic text styles and tabular readings. Measure actual localised content. The compact bar height is a minimum for its background. Read each sheet in visual order and group label/unit/value as one reading. Give glyph-only controls an action name, disabled controls their native trait, and expandable controls their state.
- With Reduce Transparency use opaque `surfaceRaised` plus a hairline for floating surfaces. With Reduce Motion change bar, strip and sheet content in place or use `TTMotion.fade`. Disable sliding, animated camera refits and looping loading sweeps in this mode. Use a static loading line with a spoken loading state.
- Use the fixture compositions in [the mockup index](mockups/index.html) as capture targets. Compare map healthy, stopped, stopped with strip and AX5 bar at the same viewport. Include speed on to check the veil, legend and clipping. Capture Day at rest and in details, also AX5 with every figure and action reachable. Capture Status healthy and with overlapping faults, its Upload details, Zones empty/list/edit, and watch Not armed and Tracking. Use fixture history throughout.
