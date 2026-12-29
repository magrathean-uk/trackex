# Trackex design

The App Store design builds on the three-tab layout accepted for build 13. First run ends on Map. Days holds recorded dates and Settings holds tracking, hub and data controls. Open the [interactive tabs](mockups/tabs.html) or [route colour study](mockups/speed-study.html). The old first-run walkthrough, `mockups/onboarding.html`, is archived: its page order and installation text are out of date.

Every colour and font named here becomes a token in `Sources/TrackexUI/DesignSystem/` (colour sets in `Sources/TrackexUI/Resources/Colors.xcassets/`). Nothing outside that module names a colour or a font; `scripts/lint-design.sh` enforces it. The hex values below are the token values, written once here and once in the colour sets; the mockups read the same values from `docs/design/mockups/tokens.css`.

## magra

Trackex adopts the magra design system's app leg (`magra/app/MagraUI`, recorded in `magra.lock`; the product accent and config in `magra.config.json`, generated into `apple/Sources/MagraConfig.swift`). TrackexUI re-exports MagraUI on iOS and macOS; on watchOS the same token names (`MagraSpace`, `MagraRadius`, `MagraLayout`, `MagraOpacity`, `MagraDuration`, `MagraType`) resolve to the mirror in `WatchDesignTokens.swift`, which the tests check against the kit. Product-only tokens are `Trackex*` (`TrackexType`, `TrackexLayout`, `TrackexOpacity`, `TrackexRoute`, `TrackexMotion`). The accent pair is #AA5A00 light and #FFA845 dark: the light value is the lightest of Trackex's orange hue and saturation that passes `MagraAccent.contrastProblems`. It inks tints, links and plain text actions. The filled primary is not magra's (`MagraPrimaryButtonStyle` puts white ink on the light accent, a brown fill beside the amber icon): Trackex uses the system's prominent glass button (`trackexPrimaryAction()`), tinted `trackexAccent` #FFA845 with `onFill` ink in both appearances (9.8:1), at the large control size and full width (N3, 9 Dec 2026; native controls, 16 Dec 2026). Every other control is the system's own; see "Native system chrome". `scripts/magra-check.sh` runs the kit's checker and fails on any finding in the live app.

The copies are never edited here. The gate compares each file with the hash `magra.lock` recorded for it (`scripts/check-magra-lock.py`), which needs no kit. The kit itself is not public, so the maintainer updates the copies: from a checkout of the kit, `scripts/adopt <trackex checkout> --surface apple` copies it again and rewrites `magra.lock`, and `--regenerate-swift` renews `MagraConfig.swift` alone after a change to `magra.config.json`. Then run `MAGRA_KIT=<kit checkout> scripts/magra-check.sh`. Of `MagraConfig.swift` the app uses only the accent; the other files in `apple/` are the kit's starter, which Trackex does not build.

## Decisions

| topic | decision |
|---|---|
| Mood | Night instrument: near-black surfaces, neutral greys, one warm amber that is both the route glow and the app accent. Route colour carries speed and visit intensity on the muted map. |
| Appearance | The iPhone app follows the device appearance (magra, December 2026); the map's cartography and the pairing camera stay dark. The Watch is dark, as watchOS is. |
| All-time routes | Speed colour is permanent. Use five fixed bands for known segment speeds, amber for unknown speed and the existing glow intensity for visits. |
| Tab bar | Native bottom Liquid Glass TabView on iPhone. Map, Days, Settings. Remember the selected tab. |
| Pure map | Full-bleed all-time history under the tab bar. Keep native gestures and attribution. Omit locate-me. |
| Base map | Neutral veil over muted dark cartography. Routes, labels and attribution retain their contrast. |
| Days | Newest first, grouped by calendar month, with clipped route thumbnails, three day figures, period totals and three all-time records. |
| Settings | A tracking header followed by inset groups modelled on Tesatlas. The Watch and upload rows show short states. Pairing, restore and imports each have a named home. |
| Stop alert | One Settings tab badge and the existing notification. The stopped header owns the reason and Fix. |
| Removed | Map period picker, previous/next, time strip, speed switch, inline stop banner, ellipsis and Status sheet. |
| Day view | Both Map and Days open the same Day. Previous/Next still step through recorded days here. Day details owns export and confirmed deletion. |
| Zones and deleted areas | Clip at their edges. Only the Zones editor draws zone rings. |

| Zones editing | Full-height map with a content-sized list or editor at the foot. One Add zone here control marks the placement workflow. |
| Numbers | SF Pro text styles with tabular figures and local units. |
| Watch app | Glyph beside state word, two lines of context and one full-width tracking control. |
| Complication | Glyph first: the glyph's shape carries the state, so it reads in Wayfinder's red night mode. |

## Principles

1. **Give the route the screen.** On Map, the system tab bar is the only app navigation.
2. **One colour means one thing.** Amber is the route and the accent. Status colours (pending, error, OK) appear only where a status is being reported. Speed colours encode speed on routes, thumbnails and legends.
3. **Keep recovery findable.** A confirmed stop badges Settings. Queue, connection and watch conditions have their own labelled rows.

4. **Never outline a private place.** Zones and deleted areas leave no mark on the map or the day view; routes simply end.
5. **State by shape and word, not colour alone.** Every status carries a glyph and a label, so it survives colour blindness, Reduce Transparency and the watch's monochrome night mode.
6. **Numbers are instruments.** Tabular figures, units always shown, system distance and speed units throughout. The UK uses miles and mph.
7. **Buttons in title case, everything else in sentence case** (HIG; N2, 9 Dec 2026): "Get Started", "Choose GPX Files", "Scan QR Code"; rows, captions, headings and alerts' messages in sentence case. Status words say what happened in plain words: "Not heard from yet", "Not sent", "Paired"; "Armed" and "Re-arm" stay, the guides use them.

## Colour tokens

Names are the Swift `Color` static names in `ColorPalette.swift` and the colour set names in `Colors.xcassets` (UpperCamelCase). A name that starts with `MagraColor` is a role of the magra kit (light / dark): the iPhone screens draw their ground, cards and states in those, and they have no colour set here. The mockups keep the surface and status values they were drawn with. Native surfaces, text, separators and status roles resolve by appearance. The route, its speed bands and the filled amber primary keep their registered colours.

### Surfaces and text

| token | colour set | hex | use |
|---|---|---|---|
| `MagraColor.ground` | none, system grouped background | `#F2F2F7` / `#000000` | app background, list background |
| `MagraColor.card` | none, system secondary grouped background | `#FFFFFF` / `#1C1C1E` | cards, list rows, panels, sheets |
| `surfaceRaised` | `SurfaceRaised` | `#131518` | the veil over the base map |
| `mapBackdrop` | `MapBackdrop` | `#0B0D10` | behind the map before tiles load, day view placeholder |
| `textPrimary` | `TextPrimary` | `#F2F3F5` | titles, values |
| `textSecondary` | `TextSecondary` | `#A1A5AD` | labels, captions (7.3:1 on `surfaceRaised`) |
| `textTertiary` | `TextTertiary` | `#868B93` | hints, disabled, axis labels; never for essential text (5.3:1 on `surfaceRaised`) |
| `hairline` | `Hairline` | `#FFFFFF` at 8 % | separators, floating-surface border |

Floating surfaces over a map (Day notices, the speed key, Show My Routes, the Map notices and Pair card, the Zones panel and Add Zone Here) are the system's regular Liquid Glass (`trackexFloatingSurface`, `trackexFloatingAction()`), in the dark environment because the cartography is always dark. The system adapts the glass to Reduce Transparency and Increase Contrast; the UI tests' `-trackexUITestReduceTransparency` draws `MagraColor.card` instead.

### Accent, route and status

| token | colour set | hex | use |
|---|---|---|---|
| `trackexAccent` | `TrackexAccent` | `#FFA845` | the accent: primary buttons, selected chips, active toggles, zone rings, watch tracking glyph (9.5:1 on `surfaceRaised`) |
| `onFill` | `OnFill` | `#17100A` | text and glyphs on the filled amber action |
| `routeGlow` | `RouteGlow` | `#FF9E33` | unknown-speed route colour, drawn by `GlowRenderCore` like every band: core in normal blending, halo in its own layer under the halo ceiling ("Route blending and width") |
| `MagraColor.warning` | none, kit role | `#8C5200` / `#FFB847` | something waits: unsent points, pending deletion, cached map, notifications off |
| `MagraColor.danger` | none, kit role | `#B81C17` / `#FF736B` | tracking stopped, held-back points, re-arm needed, reported errors, destructive actions |
| `MagraColor.success` | none, kit role | `#038008` / `#5BD88A` | confirmed healthy tracking and sync in Settings, confirmed zone purge and Health background import on |
| `MagraColor.info` | none, kit role | `#1F6F86` / `#7CC7DC` | tracking that is starting, waiting for a position or asleep in a zone |

The four states and `MagraColor.text2` keep at least 4.5:1 on `MagraColor.ground` and `MagraColor.card` in both appearances (`DesignSystemTests`).

Zone rings on the Zones screen: stroke `trackexAccent`, fill `trackexAccent` at `TrackexOpacity.light` (selected or draft: `MagraOpacity.medium` fill and the thicker stroke).

### Speed bands

Keep the five existing token names and replace their values together. Both appearances use the same hex because the cartography is always dark. Each stretch uses its mean speed. Classify the unrounded SI value once with `TrackexRoute.band(for:)`. A boundary belongs to the faster band. Missing, negative or non-finite speed uses `routeGlow`. The mode words describe typical speeds. They make no claim about the activity recorded.

| Typical speed | Token | Light / dark hex | km/h | Contrast on mapBackdrop | on surfaceRaised | on #2B2F36 road |
|---|---|---|---|---:|---:|---:|
| Walk | `speedRamp0` | `#92A2FF` | 0 to <7 | 3.59 | 3.54 | 3.02 |
| Run | `speedRamp1` | `#F29BBF` | 7 to <15 | 4.00 | 3.94 | 3.33 |
| Cycle | `speedRamp2` | `#45D593` | 15 to <35 | 4.29 | 4.21 | 3.56 |
| Drive | `speedRamp3` | `#AEDEFF` | 35 to <90 | 5.38 | 5.28 | 4.43 |
| Fast | `speedRamp4` | `#D8F47B` | 90 and over | 6.11 | 5.98 | 4.99 |

Contrast ratios use 60% core colour composited in sRGB over each background, then linearised for relative luminance. This conservative calculation uses the core alone. Keep the design system’s 0.6 minimum core alpha, visit-weighted brightness and halo; how they combine is in "Route blending and width" below. Faster bands increase in luminance. Use the named glyph and numerical range as additional cues, particularly at bright crossings. Amber remains exclusive to unknown speed on the route. The icon keeps its original gradient as a brand mark.

| Full-severity simulation | Walk | Run | Cycle | Drive | Fast | Unknown | Accent |
|---|---|---|---|---|---|---|---|
| Protanopia | 81ADFF | A4ACC0 | D3C58F | D0DDFF | FFE870 | BCA720 | C4AF38 |
| Deuteranopia | 78A4FD | BABABD | C0B897 | C5D4FE | FDE882 | D3BD34 | D9C347 |
| Tritanopia | 6DB5C4 | FF98A8 | 00D4C4 | 94E6E9 | E2E9D8 | FF8889 | FF9493 |

These are simulated opaque sRGB swatches, using the Machado full-severity matrices in linear RGB. Pink and amber are closest under tritanopia. The expanded key pairs amber with a plain line and “No speed recorded”. Compare the mixed route in each simulation, a single visit, repeated visits and an overzoomed crossing in the [colour study](mockups/speed-study.html). Compared with build 13, keep the brighter core on repeated visits, including in tiles; the halo is dropped at overview zoom (M7, below). At overzoom use butt caps on adjoining tile spans so internal endpoints do not accumulate bright dots. Tile, vector, thumbnail, Day route and chart all resolve the same band before drawing.

### Route blending and width

Rules for the all-time map, local lines and hub tiles alike (B4, M8; 9 Dec 2026). One colour means one thing, so overlap never invents a colour:

- **Cores blend normally, in a fixed order.** Unknown speed first, then the bands slow to fast, so the faster band is on top where routes cross; within a band the dimmer visit bucket first. The order holds across tile edges (every drawn tile's cores are drawn band by band).
- **Visits set brightness within a band.** Visits fall into four buckets, 1, 2 to 3, 4 to 9 and 10 or more, with core alpha 0.6, 0.75, 0.9 and 1 (`TrackexRoute.visitBucketAlphas`). Lines of one band stacked any number of times reach that band's colour and never pass it. Tiles take visits from the segment weight; local lines from `visits`, and repeated local lines also compound towards the band colour.
- **Halos pile up under a ceiling.** Halos are drawn in band order in a layer of their own laid on the map at `TrackexRoute.haloCeiling` (0.5). A single halo keeps its alpha (core x 0.4); a pile of them saturates to its band's colour at half strength and never goes white. Before this the sample city centre turned into a white knot; a halo-only additive sum (tried first, as the review suggested) still clamped stacked halos to a grey fringe around the commute, so the halos pile up source-over inside the layer and only the layer's ceiling bounds them.
- **Constant on-screen width by zoom tier** (M7, A3; `TrackexRoute.allTimeStroke`, MapKit zoom): overview below 11, 1.5 pt core and no halo; region 11 to below 13, 2 pt core with a 2.5x halo; city 13 and up, 2.5 pt core with a 3x halo. Below zoom 11 a phone shows about 25 km or more across, labels are town and road names, and a 5 to 7.5 pt halo merges neighbouring routes into a band that covers their glyphs; the thin core alone keeps names readable. The Day route keeps its 2.5 pt core and 3x halo.

The [colour study](mockups/speed-study.html) shows the crossing at one visit, at 10 or more, overzoomed and at overview.

### Retired tokens

The Teslatlas names go: `drivingBlue`, `chargingGreen`, `dcChargeRed`, `chartChargingGreen`, `chartDCChargeRed`, `idleGray`, `cautionAmber`, `errorRed`, `successGreen`. Mapping for the sweep: `cautionAmber` to `statusPending`, `errorRed` to `statusError`, `successGreen` to `statusOK`, `idleGray` to `textTertiary`, `drivingBlue` and `trackexAccent` to the new `trackexAccent`. `TrackexSeriesRole` keeps only `.motion` (`trackexAccent`) and `.idle` (`textTertiary`); the energy and rate roles are Tesla-only. `BackgroundGradient` becomes a flat `surfaceBase`. `Color.surfaceBase`, `cardFill`, `secondaryFill` and `systemBackground` map to `surfaceBase`, `surfaceRaised`, `surfaceControl` and `surfaceBase`. The kit's roles have since replaced most of these: `surfaceBase` is `MagraColor.ground`, `statusPending`, `statusError` and `statusOK` are `MagraColor.warning`, `danger` and `success`, and `surfaceControl`, `trackexActionInk` and `onErrorFill` went with the hand-drawn controls that used them.

## Type tokens

SF Pro (the system font) only, always a text style so Dynamic Type works. Every token that shows numbers adds `.monospacedDigit()`. Names are magra's `MagraType` statics where the kit has the style, otherwise `TrackexType` statics in `TrackexTokens.swift`.

| token | style | change |
|---|---|---|
| `pageTitle` | largeTitle bold | unchanged |
| `section` | title2 bold | unchanged |
| `sheetTitle` | title bold | unchanged |
| `cardTitle` | headline semibold | unchanged |
| `metricValue` | title2 semibold, tabular | was rounded |
| `metricSecondaryValue` | title3 semibold, tabular | was rounded |
| `label` | subheadline medium | unchanged |
| `bodyText` | body medium | unchanged |
| `caption` | caption medium, tabular | adds tabular |
| `footnote` | caption medium | authored help and footer |
| `code` | caption monospaced | unchanged |
| `mapPill` | subheadline semibold, tabular | date on Day and title on Zones |
| `stripLabel` | caption semibold, tabular | authored map legend and time strip |
| `axisLabel` | caption2 semibold, tabular | numerical chart ticks |
| `watchGlyph` | title2 semibold | new: watch state glyph |

The Watch state word, caption and control use magra type through the watchOS mirror (`MagraType.section`, `caption` with tabular digits, `bodyEmphasized`). Complication text uses `MagraType.cardTitle` (rectangular title), `MagraType.footnote` and the system defaults for inline and corner slots.

## Space, shape and motion

Default sizes below are points at the system Large text size. New tokens go in the existing design system. Bars measure their children before choosing a layout.

| Token | Value | Application |
|---|---|---|
| `TrackexLayout.compactBarHeight` | 36 pt | Minimum *drawn* single-line bar height. Centre its background in a layout row at least 44 pt high. |
| `TrackexLayout.dayThumbnail` | 52 pt | New. Square thumbnail in a Days row, with 8 pt clear inset for the route. |
| `TrackexOpacity.mapVeil` | 0.50 | Composite the existing neutral `surfaceRaised` (#131518) at 50% over base cartography. |
| `TrackexLayout.zonePeekRows` | 3 | Maximum number of full rows in the resting list before it scrolls. |

Use existing `mapChromeTop` (3 pt below the top safe area), `mapEdgeInset` (12 pt either side), `minimumTapTarget` (44 pt), `MagraRadius.card` (10 pt continuous) and `MagraSpace` (4/8/12/16/20 pt). Floating map surfaces are Liquid Glass with no border of their own. Single-line bars have capsule ends, multiline surfaces have the 10 pt card corner. Neighbouring targets occupy distinct layout cells of at least 44 × 44 pt. Allocate the cells before drawing the background. The unused 4 pt above and below a 36 pt bar belong to those cells. All interactive rows, chips, slider, close controls and watch control obey the same minimum. Figures are read-only and can sit closer together.

### Base cartography

Apply the muted, flat standard MapKit configuration to all three maps in dark appearance. Exclude POIs and traffic. Draw a world-covering, uniform fill at the roads overlay level, below the glow overlay in drawing order. On Zones put the same fill below all circles and the user annotation. Use only the two tokens in the veil recipe above. For each sRGB component the intended swatch is 0.5 × base + 0.5 × surfaceRaised. This halves land-cover chroma and preserves road hierarchy. The layer has no outline, accessibility element or gesture. Keep MapKit labels and attribution above it. Keep it installed across pan, zoom and tab changes, including an empty map. Maintain one veil per map. Reduce Transparency affects controls only. Compare the same fixture viewport with park, water, road and a single-visit route. The glow, speed ramp and zone strokes use their full source colours above the veil.

## Native magra-v1 crosswalk

Reference the magra-v1 Apple app leg and design kit at Magrathean source `98c3d566`. The app role names in this table map to the existing Trackex SwiftUI design system.

| Magra app role or value | Trackex definition | Platform use |
|---|---|---|
| Ground, card and label | `MagraColor.ground`, `card`, `text`, `text2` | The kit's own roles on the iPhone, its dark values in the Watch colour sets on the Watch. `TabView`, system sheets and alerts use Apple rendering. |
| Product accent, on-accent, danger | `trackexAccent`, `onFill`, the accent pair in `magra.config.json`, `MagraColor.danger` | Amber primary action, readable plain action and a danger ink. The map and speed key keep the established geographic palette. |
| Captions and helper text at 12 pt | `TrackexType.caption`, `footnote`, `stripLabel`, `MagraType.caption` on the Watch | Scalable system caption styles. Chart axis ticks use `axisLabel`. Watch complications, Apple tab labels and system controls use their platform type styles. |
| 4 pt grid, 10 pt corner, 44 pt target, 48 pt action | `TrackexSpace`, `MagraRadius.card`, `MagraLayout.minimumTapTarget` and `MagraLayout.buttonHeight` | Welcome and Watch use the shared app corner. System map offsets, chart strokes and the Map legend's 16 pt floating shape have their own roles. |
| Acknowledge, swap, value and reduced motion | `TrackexMotionDuration`, `TrackexMotion` | Keep the native interaction curves for existing actions and the 120 ms fade for Reduce Motion. |

Palette check across the three opaque neutral surfaces in both appearances found at least 4.83:1 for ink, 5.49:1 for error text and 6.31:1 for plain amber action text. Filled amber is 9.81:1. The danger action uses light ink in a light context and dark ink in a dark context. Check translucency, Dynamic Type, the system chrome and each affected interaction in the integrated screenshot run.

## Native system chrome

Since 16 December 2026 the iPhone and Watch apps use the platform's own components for chrome and controls (iOS 27 and watchOS 27 SDK, deployment target unchanged at 26.4), following Apple's Human Interface Guidelines for Liquid Glass, buttons, toolbars, lists and sheets:

- Navigation is `NavigationStack` with the system bars, back control and toolbar items. No screen draws its own bar background (`toolbarBackground`); the system's glass and scroll edge effect separate the bars from content.
- Lists and settings pages are native `List` and `Section` with `LabeledContent` and `Label` rows, `NavigationLink(value:)` for destinations, section headers and footers for notes, and `ContentUnavailableView` and `ProgressView` for empty, failed and loading states. The magra cards, rows, dividers, meters and skeletons are no longer used on these screens.
- Buttons are system styles: `trackexPrimaryAction()` (prominent glass in `trackexAccent`), `trackexSecondaryAction()` (bordered), `trackexFloatingAction()` (glass, over a map), list buttons and borderless text buttons. Sheets use the system close button and their own glass background.
- Liquid Glass stays in the control layer (HIG "Materials"): bars, buttons and the controls floating over the map. Content (lists, the chart, onboarding facts) keeps standard surfaces.
- No button is a hand-made shape: no corner radius, background or padding stands in for a system button style or size.

Kept custom, because the system has no equivalent: the route speed key on the map (an expanding legend; a plain-style button on system glass), the Days route thumbnails (a drawn image on the dark map colour with the card corner), the dark speed-chart row in Day details (the band colours only read on dark), the Welcome logo (the app icon's own mask), the live QR viewfinder (camera preview clipped to the card corner), the first-run page slide with its edge swipe (the pages are one view, not a pushed stack) and the debug-only magra fixtures screen.

## Screens

### Tab bar and navigation

After onboarding present one native `TabView(selection:)` with three `Tab(_:systemImage:value:)` entries, in this order. Each has its own navigation stack. Use the existing iOS 26.4 target in `project.yml`. The system supplies the current Liquid Glass shape, material, safe-area margins, selected capsule, text scaling and hit regions. The mock-up approximates the expanded appearance at Large. Its drawn height is illustrative.

| Title | SF Symbol | Tab button identifier |
|---|---|---|
| Map | `map` | `tab.map` |
| Days | `calendar` | `tab.days` |
| Settings | `gearshape` | `tab.settings` |

Use `trackexAccent` for the selection. System text, icon shape and selected trait identify the current tab. Minimum target 44 × 44 pt. Use `.tabBarMinimizeBehavior(.onScrollDown)` on the scrolling Days and Settings roots. Upward scrolling re-expands it. Map stays expanded while panning or zooming. Retain native accessibility behaviour, including the large-content viewer, and let the system adapt the bar to AX5 and Reduce Transparency. On custom surfaces use the opaque fallback specified below.

First launch selects Map. Persist the last user-selected tab across relaunch (stable string values, unknown values fall back to Map). Changing tabs preserves camera, list scroll and navigation context while mounted. Hide the tab bar on pushed Day, Zones and their modal sheets to preserve their controls and attribution. Settings list destinations otherwise use system navigation and Back. On return restore focus to the invoking route, list row or disclosure. If that row has been deleted, use the next visible day or the Days heading. An explicit notification action takes precedence over restored navigation.

### Pure Map

Show all available clipped history edge to edge, including under the status area and native tab bar. Pan and pinch to explore. Tap a visible route to push Day on Map’s stack. Back restores the same camera. Keep the existing zoom-level handover and visit glow. Colour each line by its mean speed, using amber for unknown speed. No locate-me control on the history map. When no route is in view (the view left the history's box, or every tile under it is known to be empty), a small "Show My Routes" capsule (`map.showRoutes`, `mapPill` text with a route glyph, floating dark surface, 44 pt high) sits bottom trailing level with the speed key and frames the whole history as the first fit does (A2). It never shows the owner's position. Above the local budget (12,000 coarsest-level vertices, `MapTileMode`) the routes come from hub tiles only (M1): while tiles are held back for a deletion the hub has not confirmed the map draws today and the pending points and says "Your routes come back once the hub confirms the latest change." (`map.routesHeld`); with the hub unreachable it draws the tiles it has. While recording is held for unsettled zones the map says "Recording is on hold until your zones are set up. Settings has the details." (`map.recordingHeld`), under any history notice. Leave a safe, unobscured position for MapKit attribution and Legal, including at narrow widths. Fit history using the actual bar and safe-area insets. Panning the map leaves the tab bar in place.

The route speed key is the only persistent custom control on the paired Map. The muted base map stays visible while loading or empty. After a completed read, show the paired map's empty, failed or saved-history notice above the routes. A failed read has a labelled Try again action. Sample mode and the pair card supply their own content. Give `map.view` an accessibility value for loading, failed, empty, saved history or number of recorded days. While routes are held for a deletion the hub has not confirmed, the value is “Routes waiting for the hub to confirm the latest change”. Days provides a fully labelled alternative to selecting geometry. Pull to refresh in Days retries both history reads, including failed map geometry when the day index has loaded. Expose the same Refresh action to VoiceOver. Returning to Map shows recovered geometry. Pairing and zone restore live in Settings and remain reachable from onboarding.

**On-map speed key** (`map.speedLegend`). Anchor bottom-leading 12 pt inside the safe area, above the measured tab bar. Reserve a separate attribution and Legal row below the key using the MapKit layout margins. Keep both clear at narrow widths and after rotation or text-size changes. Show the key when loading, empty, paired, unpaired or using sample data. Pan and zoom outside the control.

At Large the collapsed capsule is about 174 pt wide. “Route speed”, the local unit and disclosure sit above five equal-width swatches with boundary labels at their joins. Metric labels are 7, 15, 35, 90. UK/US labels are approximately 4, 9, 22, 56 mph. Unit conversion and rounding affect the display only. Tap the entire 44 pt minimum button to expand in place. The header stays available for collapse. Show “Typical speeds”, five glyph/name/range rows, an amber line labelled “No speed recorded” and “Brighter routes have more visits.” VoiceOver announces the unit, expanded state, modes, boundaries and unknown-speed explanation. The key follows Dynamic Type up to AX3 (`MapSpeedLegend.typeSizeCap`, B7); the strip's labels row is as tall as one label, so nothing is cut. At AX sizes widen to the available space, stack range below mode, and scroll the key body within the space above attribution. Reduce Transparency uses opaque `surfaceRaised`. [Compact](mockups/tabs.html#map) · [Expanded](mockups/tabs.html#key) · [AX5](mockups/tabs.html#key-ax5).

### Days

One vertically scrolling inset list (`days.list`) on `MagraColor.ground`, title “Days” in the system large-title style. Use 16 pt side insets and 16 pt between groups. Read top to bottom, including the summary in the scroll. Opening a date pushes the existing Day on the current stack. There is no destructive gesture on a list row. A calendar button in the bar (`days.jump`, “Go to Date”, also in the Settings choosers) opens the system date picker over the range of recorded days and scrolls to the nearest one, the newer of two as near, and speaks its date.

**Summary** (`days.summary`). Two grouped-list sections. The first has “This month” and “This year”, each a `calendar` label with the total distance (`bodyEmphasized`, tabular) and the recorded-day count (`caption`) trailing. “Records” lists “Longest day” (greatest day distance), “Fastest” (highest known day top speed) and “Most days in a row” (longest series of consecutive recorded local dates), each with its own glyph, the short date as the label's subtitle and the value trailing. Show value and short date for the first two, count with “day” or “days” for the streak. In a tie show the most recent matching date. The summary is read-only. The system list stacks value under label where they do not fit.

Use the complete, paged, tombstone-filtered `HistoryReading.days(from:to:)` snapshot for rows, totals and records. Group unique `LocalDay` keys by civil month and year. “This” follows today in the device calendar/time zone, using the stored civil date for each entry. For a streak, advance by calendar date across month/year boundaries and daylight-saving changes. Sum unrounded distances, format at display time. An empty period in a valid snapshot has zero days and zero distance. Unknown metrics display a dash and speak “Not available”. Omit unknown speeds from fastest. Never present partial pages as all-time records. Recompute from the same snapshot after uploads, imports and local deletions.

**Day rows.** Heading “November 2026” (`cardTitle`, heading trait), then dates newest first. `days.row` on each whole navigation link, stable list identity by ISO civil day. Tests select a row by identifier and its full date label. At Large use 12 pt row insets, 8 pt vertical padding, a 52 pt thumbnail with card corners, 12 pt gap, date in `cardTitle` (“Tuesday 24 November”), then distance, duration and “Max” speed in `caption`, and a trailing system disclosure. Read as one button, e.g. “Tuesday 24 November 2026, distance 18.4 kilometres, duration 47 minutes, maximum speed 38 kilometres per hour”. Thumbnail and chevron are decorative. Wrap metrics only between readings. At AX sizes put the date above one labelled reading per line, omit the decorative thumbnail if it crowds the date. The row expands without clipping.

For each thumbnail, look up this day’s existing simplified day track by date. Use the same current zone and applicable tombstone clipping as Map, preserve segment breaks, fit visible fragments with 8 pt inset and keep their speed colours. Draw on `mapBackdrop` without tiles, place labels, markers or rings. On a privacy change discard stale thumbnails before redisplay. If a clip source or geometry is unavailable, leave the tile blank; the slashed pin is only for a day that was read and has no line to draw. Do not fetch a full Day per row or connect separate fragments to fill a tile. Rows and summaries remain usable while geometry loads.

| Data condition | Presentation and action |
|---|---|
| First load, no snapshot | `days.loading`: progress and “Loading days”. Hide the summary until populated. Subsequent refresh keeps known content visible. |
| Successful, current empty response | `days.empty`: calendar symbol, “No days yet”, “Recorded days will appear here.” If points are known to be waiting, use “Your first points are waiting to upload.” Hide summary and month headings. |
| Saved days | `days.saved`: compact glyph and cause above summary, “Showing saved days” and last fetched time. Rows, figures and records reflect that snapshot. An empty saved snapshot says “No saved days”. |
| No connection | Use “Offline” only when disconnection is known. An ambiguous transport failure uses “Hub unreachable”. With no saved response use `days.unavailable`, “Offline”, “No saved days on this iPhone.” Retain `days.retry`, “Try again”. |
| Hub unreachable | With cache, show “Hub unreachable” on the saved-days notice. Without cache show “Hub unreachable”, “Days could not be loaded.” Use `days.retry`. A slow first reply, or a hub that keeps moving on during the read, uses “Hub catching up”. Retain pairing-specific causes and link to Settings > Hub when pairing is required. A failure that is neither the connection nor the pairing says “Days unavailable”, or “Could not be refreshed” on the saved-days notice. |
| History withheld | `days.unavailable`, “History is held” and one sentence with the reason: the hub's recovery, no connection, or a pairing to renew, which links to Settings > Hub. No saved rows. |

Refresh when foregrounded, on history changes and on retry, and after uploads at most once a minute. A refresh reads again only the routes of the days that changed. Never substitute an empty success for an error. At AX5 title, status, timestamp, explanation and retry form a single scrolling column. Speak a change once when the result arrives.

### Day view

Use the same map treatment and clipping, with the speed-coloured day route. Back is the system navigation bar's glass back control, as on every other pushed screen (N1, 9 Dec 2026). The bar's title is the date (`day.pill`, `cardTitle`) with a single `caption` line under it, e.g. "42.7 km · 1 h 15 min · Max 118 km/h" (`day.summary`); where the line does not fit it keeps fewer whole readings, and Day details has all four. Announce Distance, Duration and Max speed individually with full units. A missing speed displays a dash and reads "Not available". The bottom toolbar holds Previous day and Next day (`day.previous`, `day.next`, `chevron.backward` and `chevron.forward`) grouped at its leading end and Day details (`day.details`, `chart.xyaxis.line`) at its trailing end, all system glass toolbar buttons. Day details covers the bottom toolbar at its medium height, so its own bar repeats the two steps at its leading end (`day.details.previous`, `day.details.next`). Use the actual neighbour list and keep boundary steps disabled. A cached day shows the existing cause glyph and `dayCaption` (`day.cached`), and a deletion its progress, on one glass notice under the navigation bar, only while there is something to say. Keep `day.route`.

The title stops growing at the system bar's own largest size. Fit the route to the exposed map between the two system bars (their safe-area insets) and any notice, plus 12 pt clearance. When details opens, fit once to the map above the settled detent if it has room for the route. Restore the pre-sheet camera on dismissal. Keep MapKit attribution in the exposed viewport while a medium sheet is open.

**Day details** (`day.detailsSheet`). Open at medium, large at accessibility sizes. A grouped list in its own navigation stack, titled with the date, with the previous and next day steps at its leading end, the system close button (`day.detailsDone`, `ButtonRole.close`) and native swipe dismissal; the sheet's own glass shows between the groups. From top to bottom:

1. A line on what the sheet shows (`day.facts`), only when it is not the hub's complete, current answer: a saved copy, only this iPhone's points, a failed refresh, points another source covers, a day being read or deleted, or why nothing is shown.
2. “Export GPX” (`day.exportGPX`, VoiceOver “Export this day as GPX”), only when export is allowed and points exist, never for sample data. Its footer says what the file shares. While the file is made it reads “Preparing GPX” and is disabled. Export uses the existing clipped data and system share sheet.
3. The four readings as label and value rows, each with its own glyph (Distance route, Duration clock, Max and Mean speed gauges). A missing speed reads “Unavailable” and VoiceOver says it is not available. With zones or deleted areas a footer says what the totals count (`day.figuresNote`).
4. “Speed over time”: the 140 pt scrub chart, whose readout shows only while a finger is on it (no permanent help text), its line coloured stretch by stretch with the five speed bands (principle 2), so the chart row is dark in both appearances like the key under it, with local units and the same five-band key as Map, or “No speed was recorded for this day.” Preserve chart accessibility.
5. “Delete This Day” (`day.delete`), the system's destructive button, in a group of its own. Its footer says that the whole date goes, and carries the deletion message.

The Settings chooser opens the Day with details already up; for “Delete a day” the delete group moves above Export. While the day is read, also again under new rules, the readings are left out and the chart group says “Reading this day”. While it is being deleted, or when it could not be read, the readings and the chart are both left out and the line at the top says why. No earlier figure or chart stays, for VoiceOver either. Confirm with an alert titled “Delete [date]?”, with Delete and Cancel, saying that the points are removed from this iPhone now and that the hub is asked to remove them too and confirms or refuses later. Cancel stays in details. Dismiss details as soon as local removal succeeds so the deletion panel is visible; its button goes back to the origin (Map, Days or the Settings date chooser). On hub confirmation pop to that origin. Refresh affected history and neighbours immediately after local removal. Keep the pending, unconfirmed and failed messages. When a deletion is set aside without confirmation (the hub refused it, or the phone could not send it safely), the panel says that the day was removed from this iPhone and that the hub has not confirmed the deletion, without saying what the hub holds. It also offers “Delete Again” (`day.delete.again`), which asks the same question again. A day that could not be read has no details button: its panel offers Try Again and, where deletion is allowed, “Delete This Day” (`day.delete.unread`).

**Trip marks** (A8). Each trip of the day carries one start mark, an open ring (near-white rim on a dark centre), and one end mark, a filled near-white square with a dark edge, about 9 pt across (`TrackexRoute.tripMark`, `tripMarkEdge`, `tripMarkRadius`). Shape, not colour, tells them apart; they read on every band colour. Consecutive speed stretches that meet are one trip. Principle 4: a mark that would reach into a zone or deleted area, with a margin of its own size, is not drawn, so a trip from home shows only its end.

**Scrubbed place.** While a finger is on the speed chart, one filled near-white disc with a dark edge, about 14 pt across (`TrackexRoute.tripMark`, `tripMarkEdge`), marks where that moment was. It goes when the finger lifts, never moves the camera, and by principle 4 is not drawn where any part of it would reach into a zone or deleted area.

### Settings

A native inset-grouped `List` (`settings.list`) under the large navigation title “Settings”: the tracking state as the first group, then Tracking, Sync and hub, Data, Advanced, About and a last group holding Reset Trackex. The system draws the groups, separators, row heights, insets and hit regions.

Each row is a `Label` (an SF Symbol in the accent, or a status tint for a glyph that reports a condition) in `LabeledContent` with a tabular secondary value. Destinations are `NavigationLink(value:)` rows with the system disclosure; rows that leave the app end in `arrow.up.forward` and carry the link trait; other actions are list buttons, the destructive one in the system's destructive style. Read-only rows are one label/value element. The system lays title and value side by side where they fit and stacks them otherwise, at every text size. Watch and Upload details keep each short status intact.

**Tracking card** (`settings.header`). The first group's first row: the state glyph and word (`MagraStatus` in its tone) as a label, then at most one line of explanation. Read state and explanation together (`settings.state`, or `settings.stopCause` while stopped), then the separate Fix control (`settings.fix`), the system's bordered button at the regular size (G, 24 Nov 2026: no big Fix button). Use a current phone engine and permission snapshot, refreshed on state change and foreground, independently of queue and watch status. The first matching state wins, in this order: sample data, a stop, zones not settled, Location not yet read, zone sleep, then what the engine has delivered. During a restart after a runtime stop, the “Starting” or “No location received” state replaces “Stopped”.

| Evidence | Symbol, copy and action |
|---|---|
| Sample data is on | `map`, the sample data title and explanation. |
| Known permission or confirmed runtime stop | `location.slash.fill` in `MagraColor.danger`, “Stopped”, then the exact cause, with Fix. See Stop alert. |
| Waiting for restored zones | `pause.circle`, “Recording on hold”, with no explanation. The restore card under the Zones row explains and offers the choices. |
| Location not yet read | Neutral `clock`, “Checking tracking”. |
| Confirmed zone sleep | `moon.fill` in `MagraColor.info`, “Sleeping in a zone”, “Recording resumes when you leave.” No name or position. |
| A point saved in this run | `location.fill` in `MagraColor.success`, “Recording”, with when the last point was saved. A normal stationary pause is healthy and need not raise an alert. |
| Restart asked, no fix yet | `arrow.triangle.2.circlepath` in `MagraColor.info`, “Starting”. |
| Running, no fix or nothing saved yet | `location` in `MagraColor.info`, “Waiting for a location” or “Location received”. |
| Restart got no location | `exclamationmark.triangle.fill` in `MagraColor.warning`, “No location received”, with Fix. |
| Engine not running | `pause.circle`, “Not started”. |

Unknown permission, outbox state, stale watch contact, an empty map or missing fixes alone cannot establish a stop or successful recording.

While Background App Refresh is off and nothing is stopped, a row under the card says so and that recording may not resume by itself (`settings.backgroundRefresh`), with “Open iPhone Settings” unless a profile or Screen Time has locked the switch. It is no stop and has no badge.

**Settings inventory.** Section order and destinations are fixed below. Preserve the live sources, wording, plural forms and eligibility checks used in the build 12 child screens. Each secondary issue keeps its own row when another needs attention.

| Group | Row, SF Symbol and identifier | Content and destination |
|---|---|---|
| Tracking | Watch · `applewatch` · `settings.watch` | Row shows state alone, e.g. “Armed”, or “Not heard from yet” before any word from a watch. Details shows State, “Last report”, “Last heard from watch” (any inbound contact), “Sent, not yet saved” with a note that recent points may still be on the watch, and what the watch is for. A long silence while it should be tracking, and a restart that needs Re-arm, each add a notice. Limit the 12-hour stale qualifier and warning to full tracking and zone sleep. A quiet armed watch is healthy. |
| Tracking | Zones · `circle.dashed` · `settings.zones` | Count, “Restoring” while restore is unsettled, or “Unavailable”. Open editor. While unsettled, the restore card under the row keeps `zones.restoring` and its Add Zones, Done Adding Zones (once a zone exists) and Start Without Zones actions. No Zones to Restore does the same as Start Without Zones, so only Diagnostics offers it. Keep onboarding and import gates. Saving a zone alone does not settle restore. |
| Tracking | Stop alerts · `bell` / `bell.slash` · `settings.stopAlerts` | Show “Not requested” while undetermined. Tap to request notifications. Show “Off” when refused. Tap to open system Settings. Hide the row when allowed. No intermediate page. |
| Sync and hub | Hub · `link` · `settings.hub` | “Paired” (no date: the pairing renews itself; “Pair again before [date]” only at its longest life), “Not paired”, expired or removed on the hub, or certificate changed. Hub details has the address (wrapping only after its separators, with a Copy control, `settings.copyAddress`), pairing state with the note “Renews while in use. Current term ends [date].” (no note at the longest life), Pair or Pair Again (`settings.pairAgain`), Test Connection while paired (`settings.testConnection`, the first-run checks and the time checked) and Unpair (`settings.unpair`, danger ink, confirmed, asks the hub to revoke this iPhone for at most 5 seconds, then forgets the pairing either way and says so when the hub did not confirm). The pairing sheet keeps invitation, scan, picture, paste, Not now and errors. Pair Again opens it at once and keeps the current pairing until a new one replaces it. Near the end of a pairing at its longest life the row takes the warning tint and Map shows the Pair Again card. When pairing is lost, also offer the direct Pair action (`sync.pair`) below the Hub row, including during other faults. |
| Sync and hub | Upload details · `arrow.triangle.2.circlepath` · `settings.upload` | The one sync row: the waiting, unsent and deletion counters and Last upload have no rows of their own (N7, 9 Dec 2026); the row shows the count it is about only when not zero (“12 waiting”, “3 not sent”, “1 deletion waiting”). Use “Not sent” for points or operations the hub did not accept, “Offline” for saved history after disconnection, “Waiting” for queued work (also points the watch has sent or sealed that this iPhone has not saved), “Checking” for unresolved state and “Up to date” only for current history with a known empty queue. A lost pairing shows no value here; the Hub row says it. Preserve issue priority and the cause glyph. VoiceOver and the details header use the full headline. A note below says when the hub is unreachable (`settings.hubUnreachable`) or uploads are overdue (`settings.uploadsOverdue`). |
| Data | Import Health · `heart` · `settings.importHealth` and Import GPX · `square.and.arrow.down` · `settings.importGPX` | Open the existing Import view focused on Apple Health or Files respectively. Permission, preview/confirm, concurrent progress, reports, undo and errors remain there. Selecting a disclosure starts no import. |
| Data | Export GPX · `square.and.arrow.up` · `settings.export` and Delete a day · `calendar.badge.minus` · `settings.delete` | Push “Export a day” or “Delete a day”. Group newest-first civil dates by month. Each text-only row has a date, trailing tabular distance in system units and a disclosure. Read the saved days index immediately and refresh it once. Respect pending deletions and tombstones. The chooser needs no track geometry, thumbnails, summary or speed. Tap opens Day with Day details up, for export or confirmed deletion. Back and Cancel preserve the chooser. [Delete chooser](mockups/tabs.html#choose). |
| Advanced | Diagnostics · `stethoscope` · `settings.diagnostics` | Hidden in App Store builds, including the Version row shortcut (five taps and the VoiceOver action “Open diagnostics”), route and Watch long press. Pilot builds retain the tools. Zones shows recovery guidance when its iCloud Keychain backup cannot be read. |
| About | Version · Licences · Privacy · Support · Source code | Version reads live identity. Licences opens the bundled reader. The last three rows open the published privacy, support and source destinations in Safari, so they end in `arrow.up.forward`, carry the link trait instead of a push chevron (N9) and have a VoiceOver hint saying that Safari opens. |
| Reset | Reset Trackex | A destructive row at the bottom, with confirmation. Erases the iPhone and Watch apps' data and returns to Welcome. The hub keeps its history. |

With sample data on, Settings holds only the tracking card, “Leave Sample Data” with “Connect your own hub” (`settings.connectHub`), About and Reset.

Upload details keeps Queue (operation and point counts), full Last upload, History source/timestamp/cause and Pending deletions. Retain separate unsent operations and points (“Points not sent”, “Operations not sent”), selectable hub reason codes, local retention and retry explanation. Retrying eligible points and refused import undos through “Send again” requeues them once. A held-back day or area deletion can coexist with zero held-back points and is never replayed: “Not confirmed on the hub” lists each day whose deletion was set aside, with a button that asks and then makes a new deletion (`sync.deleteRefusedDay`). “Send History Again” (`sync.sendHistoryAgain`, confirmed) queues every stored point once more for a hub that lost history; hide it for a hub with managed history. Automatic flushing continues. Use `settings.uploadDetail` and `settings.hubDetail` on the child screens. Keep `sync.sendAgain` and `settings.pairAgain` on their actions. Refresh outbox, displayed history, permission and pairing independently, retaining the other known values on each update. Opening Settings first after relaunch must work before Map has appeared: until the map has reported, Settings reads the day index itself for History.

#### Licences

Mirror the Tesatlas legal pages: plain text rows in one group, no pictures, icons, badges, hero headers or cards, and no intro sentence. Licences lists, in order, “Trackex licence” (subtitle AGPL-3.0-only), “Open-source components” and “Notices and attribution”, each with a chevron. Trackex licence shows LICENSE as reflowed body paragraphs. Notices and attribution shows NOTICE, then the generated third-party notices, exactly as written in `MagraType.code`, separated by a hairline. Load bundled text off the main thread and show selectable blocks as they enter the scrolling view.

The inventory contains app dependencies only, sorted by display name, one row each: package name, “Version x · SPDX” and a chevron. A package page has the version line, a Repository row that opens Safari and that package’s bundled licence as plain paragraphs, its own copyright included. Show the kit skeleton during a read and the failure in words with Try Again on a read failure. Keep Back available throughout. The release generator supplies the inventory and notices.

### Removed from the iPhone root

Remove MapBar, map-only date steps, MapPeriodFilter UI, time strip, distance bars, speed button and the plain-colour branch for known speeds. Remove the map Status control, map stop/restore/pairing overlays and the Status sheet presentation, including its detents and Done. Delete unused selection, strip focus, filter-fit and speed-mode state and obsolete `map.bar`, `map.period`, `map.strip.*`, `map.speed`, `map.stopBanner.*`, `map.menu.*`, `sync.sheet` and `status.*` selectors as their views move. Preserve day stepping, speed ramp/legend, all-history loading, cache freshness, zone clipping, attribution and test seams shared by surviving features.

### Zones

Full-height muted map behind a compact back/title bar ("Zones", or "Zone" during editing). Use the same insets and 44 pt back target. Keep the last-position start (about 1 km across), user location, 60 km camera ceiling, existing zone strokes (1.5 pt normal, 3 pt selected) and light/medium accent fills. Map attribution sits in the exposed map above the panel. No route history on this screen.

- **Idle.** A bottom panel (`zones.panel`) on Liquid Glass with the 10 pt card corner, 12 pt top padding, 16 pt sides and safe bottom padding. Size to a count heading and up to three name/radius list rows; tapping a row edits the zone in place, so a row has no disclosure. For more rows, scroll the list in place. At accessibility sizes the height cap is the space below the top bar, with each row free to grow and the radius wrapping below the name. With zero zones show only "No zones" in the panel. One system glass button, centred horizontally 8 pt above the panel, says "+ Add Zone Here" (`zones.addHere`) and is always enabled. Without a valid location or a user-moved centre a caption on a floating surface above it says "Move the map to the place first" (`zones.addHere.caption`), growing no further than the first accessibility text size. A non-interactive cross marks the centre of the *visible map between the bar and panel*. Convert that marked screen point to the draft location, including after panel resizing. Long press still adds at the pressed position. Tap an existing row to centre and edit. Keep swipe-to-delete and its confirmation.
- **Editing.** Replace the list with a content-sized editor (`zones.editor`), hide the add capsule and cross, keep the selected/draft ring centred in the visible map. Three groups separated by 8 pt: 44 pt minimum Name field, Radius with tabular value and adjustable slider (25 m to 5 km in 5 m steps, shown in the region's units through `ZoneRadiusText`, endpoint labels and `zoneRadiusSlider`; below 25 m a circle is inside GPS error, A12; zones saved earlier at 10 to 20 m stay valid), then Cancel / Save with equal minimum targets and, 16 pt apart below them, Delete Zone in the danger tint (N4). Use `zones.name`, `zones.cancel`, `zones.delete` and `zones.save` for the editor controls. Delete Zone shows only for a saved zone. Use the amber primary for Save, a trash glyph and the danger tint for Delete Zone and a native destructive confirmation. Preserve Cancel, in-flight Save disablement, validation and error feedback. An edit exits through Save or Cancel. Resizing the panel retains the draft.
- **Large type and keyboard.** Name and radius values wrap above their controls. Stack action buttons in order when they cannot fit across. Expand a short panel to the natural content height up to the space below the back bar, then scroll the list/editor. The keyboard reduces that space and scrolls the focused field into view. Keep Cancel and Save in the same scroll view. With the keyboard dismissed the resting panel shrinks to content again.
- **Purge and restore.** Retain "Delete or keep the points inside this zone?", its zone-specific explanation, hub consequence and Delete Points / Keep Points (Keep hides, Delete removes; #310). Ask it after a new zone and after a saved zone is made larger; an unanswered question returns on the next visit to Zones. Keep the separate zone-delete confirmation about retained points showing again. Show the actual purge result plus Done above the list (`zonePurgeResult`): clock and pending, check and local/hub counts on confirmation, warning and reason if held back or failed. The restoring-zones choices remain available during onboarding and under Settings > Tracking > Zones.

### Stop alert

- Notification: one per episode as now. Copy unchanged ("Tracking is off" for a permission cause, "Tracking has stopped" with "You are on the move but trackex is not recording. Tap to resume." for not running).
- Pre-armed "Tracking is off" (R1-ALERTS): while the phone records movement one notification stays pending ten minutes ahead, pushed by every usable fix (an open stay stores nothing but still pushes it) and removed at once on a pause, a zone sleep or Stop and exit. Location is checked on every wake (launch, foreground, unlock, authorisation change, location event, upload session, Health delivery); a Location alert that was not delivered is tried again on the next wake, and one made stale by access coming back is taken back and not shown in front.
- Known iOS limit (lead ruling): an app already paused or asleep in a zone has nothing pending. If Always is revoked or Location Services switched off while it is suspended and no later wake comes, no app code runs and nothing alerts until the next wake or the owner opens the app.
- In the app, a confirmed stop adds one native red “1” badge on `tab.settings`. The accessible tab value includes “Tracking stopped”. A stopped notification or a badge never exposes a zone name. Opening Settings leaves the badge present until recovery. Choosing badged Settings from a different root lands on the tracking header with Fix visible. A stop arriving while editing leaves the edit intact.
- Fix is `settings.fix` and the cause is `settings.stopCause`. Map permission causes to “Location is off”, “Location is set to While Using”, “Precise location is off” or “Location is not set up”. Fix opens the existing system settings action. A confirmed runtime stop reads “Recording is paused” and Fix calls the existing re-arm action. Refresh after returning to the foreground. Remove the badge and Fix on confirmed recovery or healthy zone sleep. Points that have waited a day for an unreachable hub badge Settings too, spoken as “Uploads are waiting”; a stop or a recording hold comes first. Other queue and connectivity faults and a refused notification permission never badge it.
- Deliver the existing notification action once. Keep tap-to-rearm or open system settings as appropriate. On return, if the stop persists, show Settings with the cause and Fix. A successful re-arm resumes the remembered context.

### Import

Opened from Settings > Data. A native inset-grouped list: Apple Health, then Files, each with its explanation as the section footer and its actions as list buttons; previews, progress, reports and recent imports as further sections.

- **Apple Health**: status row with glyph: `MagraColor.success` dot "Background import on"; not allowed: explanation and "Allow Health and Import". "Import Health Routes Now" once allowed. No filled primary on this screen (N8): every action is the secondary button style. Footnote "New workout routes are added automatically in the background."
- **Files**: the same card shape as Health: one line of explanation, then "Choose GPX Files" in the secondary style.
- **Running**: a determinate `trackexAccent` progress bar on the system's track; a Health import shows "120 of 640 workouts, 48,200 points" in `caption` tabular, a GPX file its points read and kept.
- **Results**: one section per import with the report rows as now, values tabular. Errors: `exclamationmark.triangle` in `MagraColor.danger`.

### First run

Follow Tesatlas’s route, header, progress and pinned action bar structure. Use eight progress segments for setup and the real Map tab as destination nine. On the portrait phone, reserve the safe top inset for Back and progress, then scroll the hero tile, page title, explanatory copy and grouped facts together. The hero, title and message are centred on every page; grouped facts keep their leading edge, and a fact row carries no glyph that repeats the hero. Pin the primary action (the system's prominent amber glass, `trackexPrimaryAction()`) and the borderless secondary action in a safe-area bar above the home indicator, which draws the system scroll edge effect under them. Back (`onboarding.back`) is the navigation bar's own glass button and the progress (`onboarding.progress`, the system's linear progress view) its title. The hero is a large hierarchical SF Symbol in the accent with no tile; grouped facts sit in the system's group box with dividers; text fields use the system's rounded style. The body yields height first. At large sizes let action titles grow. Use one accessibility label for progress (“Step 3 of 8”), focus the new heading and hide decorative symbols. Back and the progress stay put in one header while the whole page slides a full width under it: forward, the next page comes in from the trailing edge as the last one leaves by the leading edge; Back (the chevron or a swipe from the leading edge, which the page follows) the other way. The next progress segment fills as the page moves. With Reduce Motion the pages cross-fade. The first-run page never asks for Motion permission. The button before a system prompt is Continue, never Allow, with a line saying iOS asks next (Location, notifications); after a refusal the page names what is missing beside Open Settings and Continue Anyway, and says tracking stays off if the owner carries on (#289). On a short screen the hero shrinks, then goes, before any text or action moves; Welcome keeps its logo. The swipe and the slide are resolved from the leading edge, so a right-to-left language mirrors them.

| Page | Content and action |
|---|---|
| 1. Welcome | The app logo (the app icon's artwork) alone, centred; no map illustration. The title “Welcome to Trackex” and nothing else. “Get started” opens tracking. “Try with sample data” opens the sample map directly. |
| 2. Privacy | “Privacy”, before Location is asked. Self-hosting in one line, no Trackex account, zone backup via iCloud Keychain, and that the app sends anonymous crash reports and usage counts to Magrathean, never location or routes. A “Read the Privacy Notice” link opens the full notice without pairing. Excluded places are explained once, on page 7, not here. |
| 3. Tracking | Explain what the iPhone and Watch record and that Health workout routes can be imported. “Allow location” starts the While Using then Always system flow. Recheck precise access on return. Name any missing permission, offer Open Settings and keep “Continue anyway”. |
| 4. Hub setup | “Set up hub”, with no line about the kind of computer. Plain numbered steps: install Trackex Hub with one command (`pipx install trackex-hub`), run `trackex-hub setup`, which shows a pairing QR code, then scan it on the next page. The web guide offers a Mac app download and a Docker image instead. “Send Setup Link” opens the share sheet with the guide’s address. Nothing is copied or typed on the phone. “My Invitation Is Ready” and “Set Up Later” as before. |
| 5. Connect | Ask for camera access on Scan. The inline scanner card shows only while scanning; at rest the page hero is the one QR glyph. Paste and photo have equal standing as fallbacks, and no action shows twice: with no usable camera, Paste Invitation is the primary and only Choose Photo sits below. Show host and the first half (16 bytes) of the certificate fingerprint before the user confirms pairing. For an unrelated code, keep scanning. For an expired invitation, request a fresh one. If camera access is restricted, offer paste and photo. “Set Up Later” on 4 or 5 goes to “Places to leave out” on page 7 while the zones are not settled (without the Health offer; Back returns to page 4), then through the notification hand-off to Map with a Pair card. |
| 6. Connection test | Show reachable with matching fingerprint, pairing accepted, then history readable using an authenticated days read. Glyphs and words mark pending, success and the first failure. Distinguish a sleeping or unreachable hub, denied Local Network access, expired pairing and a failed history read. Retry a transient error. A failure that needs no new pairing also offers “Continue Anyway”. A fingerprint mismatch or a refused pairing offers “Back to Pairing” and “Try Again” instead. |
| 7. Health import | First settle “Places to leave out” through zone restore, adding zones and Done, or explicit Start Without Zones (the one way on without zones; “No Zones to Restore” is not offered beside it). Zone rows carry no glyph, since the hero already shows one. Only then offer the compact Health card and “Allow Health and Import” or “Skip for Now”. If Health is unavailable skip the offer, respecting any outstanding zone restore gate. |
| 8. Loading | Show the active stage, real elapsed time, and completed or waiting stages. Label history read, opted-in Health import, outbox drain and tile refresh when available. Use a fraction or progress bar only for a known total. For a long wait explain that history can finish in the background. On failure show the cause and Try again. Continue in the background stays available. On ready or background continuation, explain stop alerts, request notifications if undetermined and open Map regardless of the answer. This hand-off uses the same final segment. |
| 9. Map | Select Map in the accepted tab bar. Show the compact speed key and preserve gestures and attribution. On a deferred setup, keep “Set up hub” reachable. In sample mode show the “Sample data” chip. |

Save the current page and reconcile it with live permissions, pairing, zones and readiness on resume. Support Back on pages 2 through 7. Going back to Connect after successful pairing shows “Already paired” and Continue. Never consume an invitation twice. Persist sample mode with a fictional history along real San Jose streets and trails (walks, a run, bike rides, town drives and a highway trip) across all five bands. Sample tracking, uploads, Health access and zone backup stay off. “Connect your own hub” in Settings discards the sample context and returns to page 4.

A phone that finished first run before it could be told gets one system alert over the tabs, once: “Crash reports and usage counts”, with “Read the Privacy Notice” and “OK”. Either button settles it. It never shows over sample data, and finishing first run settles it too, because the Privacy page says the same.

Inspect the [deferred setup](mockups/tabs.html#unpaired) and [sample map](mockups/tabs.html#sample).

### Watch app

Below the system clock, use the 49 mm Ultra 2 safe area, 12 pt horizontal insets on the system's black watch background. The Watch is always dark and uses magra's dark roles (`WatchColorRoles`: text, text2, well, accent, onAccent, success, warning, danger, in the Watch* colour sets) and the `MagraType`/`MagraSpace` mirror. The state word is `MagraType.section`. Centre the glyph and word in a single baseline-aligned row, separated by 8 pt (`watch.state`). Use the table below for colour and action, with primary text for the secondary-tone word. In pilot builds, preserve the one-second hold on the state for diagnostics and expose it as a VoiceOver custom action. Give that gesture a minimum 44 pt target. Allow 8 pt before the captions and at least 8 pt before the bottom control. At default text size all content fits on one screen. If the state does not fit alongside the glyph, wrap the word then stack the glyph above it. Let both captions and the button label grow; use a single Crown-scrollable column when the full content exceeds the safe height. Keep the control in the scroll content in that case. Avoid forced single lines and scale-to-fit.

- One caption (`MagraType.caption` with tabular digits, `text2`), two short lines: the phone and the handover ("312 waiting · last 10:42", or "All handed over · 10:42"; nothing while there has been no hand-over to report). This keeps the four facts M04-T04 requires in the least space. The phone line claims only what the watch knows: "Phone with you" (a recent heartbeat), "Checking for phone" (the watch has asked the phone and waits for its answer), "Phone is elsewhere" (the watch is tracking after taking over and the phone is in touch again, but has not been heard from since the takeover, for example after it answered from far away; until a heartbeat from after the takeover), "Phone left behind" (the watch is tracking because the phone is out of touch), "Not heard from phone since 10:42" or "Not heard from phone" (quiet while the watch is not tracking: the phone may be in the next room). When the watch cannot record, the line is the fix instead: "Allow location in Settings", "Allow location to record" (the question was never answered), "Choose Always for background tracking" or "Turn on Precise Location". After a restart it is "Watch restarted. Not tracking."; when only the app ended in the background, "Open Trackex to resume tracking". While notifications are refused and nothing waits, the second line is "Allow notifications in Settings".
- One full-width system glass button at the bottom (`watch.control`, large control size) (`MagraType.bodyEmphasized`): Stop in the regular glass; "Turn On Tracking" (it arms the watch; the same name as the Action button shortcut and the nudge notification) in prominent glass tinted `accent` with `onAccent`; Re-arm in prominent glass tinted `danger` with `onAccent`. The system dims the glass for Always On.

| state | glyph | colour | word | control |
|---|---|---|---|---|
| full | `location.fill` | `accent` | Tracking | Stop |
| zoneSleep | `moon.fill` | `accent` | In a zone | Stop |
| dormant | `location` | `text2` | Armed | Stop |
| idle | `location.slash` | `warning` | Tracking off | Turn On Tracking |
| stopped | `location.slash` | `text2` | Stopped | Turn On Tracking |
| blocked (armed or tracking, location off, never answered, While Using only, or not precise) | `location.slash` | `danger` | Location off, Location not set, Location limited or Precise off | Stop |
| needsReArm | `exclamationmark.circle.fill` | `danger` | Paused (the complication says Re-arm) | Re-arm |

### Complication

Glyph first: the glyph shapes from the watch table carry the state, so the complication still reads when Wayfinder's night mode tints everything red. The glyph is `widgetAccentable`; its tint is the state colour (normally `accent`, `danger` for re-arm).

- **Circular**: the glyph alone, large.
- **Corner**: the glyph, with a curved label of the state, shortened where it is long (Zone, Off, Limited, Not set, Unknown). Never a count.
- **Rectangular**: glyph and state word on the first line (`MagraType.cardTitle`), a second line only when there is something to act on: the fix when the watch cannot record ("Allow location in Settings", "Allow location to record", "Choose Always", "Turn on Precise Location"), "Tap to restore tracking" after a restart, "Open Trackex to check" when the state is unknown, or "Points waiting". It never shows a count, because the face is not refreshed for each point, and it never repeats the phone line.
- **Inline**: "Trackex · Tracking".
- **After a restart** the complication looks again about every 15 minutes, without the app running. An armed or tracking state from an earlier boot reads "Re-arm". A boot time that moves while the app runs is a clock correction and is adopted, not shown as a restart.
- Tap opens the app as now.

## Day route speed colour

`GlowRenderCore` colours each line by its mean speed, and `TrackLine` carries only `meanSpeed` (DEC-017), so the seam types stay as they are. `DayRoute.lines` cuts each segment into stretches whose edges fall on the same speed band, one line per stretch with that stretch's mean speed; neighbouring stretches share their boundary point, so the route stays continuous and changes colour along its way (the walk periwinkle, the motorway stretch lime). The all-time map stays one line per segment.

## Accessibility and evidence

- Preserve native tab roles, selection and large-content viewer. Respect system accessibility choices for bar minimisation. App-defined controls have separate 44 × 44 pt minimum targets. Keep full labels, VoiceOver heading order, number/unit grouping and absolute spoken dates through AX5.
- With Reduce Transparency use the system’s accessible tab appearance and opaque `surfaceRaised` with a hairline wherever the app supplies material. With Reduce Motion use the native accessibility-aware tab transition and instant content updates or `TrackexMotion.fade`. Avoid animated camera refits, bouncing badges, auto-scroll animations and looping shimmer. Show static loading text.
- Capture fixtures at the same viewport for Map healthy and badged. Include attribution and distinct speed colours. Capture Days populated across months, empty, loading, offline with saved rows and unreachable without cache. Capture Settings recording, zone sleep, stopped with a second sync fault, and AX5 stopped with Fix and stacked rows reachable by scrolling. Capture system unit changes and the expanded map key, blocked uploads, Day details/deletion from both entry tabs and the opaque tab bar. Use synthetic geometry and dates throughout. See [tab compositions](mockups/tabs.html), [Day](mockups/day.html) and [Zones](mockups/zones.html).
