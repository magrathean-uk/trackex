# Magra SwiftUI starter

One multiplatform SwiftUI app on the `MagraUI` kit: iPhone and iPad (iOS 17+) and Mac (macOS 14+), Swift 6 language mode, Swift 6.4 or later (Xcode 27), no dependencies beyond SwiftUI and Swift Charts. Use it when an agent is told "use magra" for an Apple app.

## Start a product

1. Use `scripts/adopt <product> --surface apple` (or `both`): it copies this folder to `apple/` and `app/MagraUI` to `magra/app/MagraUI`, and writes `packages.MagraUI.path` in `project.yml` to match (`../magra/app/MagraUI`). Copying by hand: keep that path pointing at `app/MagraUI`, and record the magra source commit in the product's README.
2. Configure in **`magra.config.json`**, never in Swift: `name`, `accent` (light and dark pair), `sections` (the destinations, in order), `topics` (name, hue, icon) and `showsOnboarding`. `Sources/MagraConfig.swift` is generated from it (`scripts/adopt <product> --regenerate-swift`; `magra.config.md` has the mapping) and `scripts/check` fails when they disagree. `magra.config.json` in this folder is the sample's source.
3. Generate and open the project (the `.xcodeproj` is generated and not committed):

```sh
xcodegen generate
open MagraStarter.xcodeproj
```

4. Replace `SampleData.swift` with the product's data source. Keep the shapes: findings state what changed and against what; missing values stay nil and read "Unavailable"; uncertain readings are flagged, not dropped.

Command-line builds (derived data outside the repository):

```sh
xcodebuild -project MagraStarter.xcodeproj -scheme MagraStarter -destination 'generic/platform=iOS Simulator' -derivedDataPath "$CLEAN_DEV_BUILDS/magra-starter" build
xcodebuild -project MagraStarter.xcodeproj -scheme MagraStarter -destination 'platform=macOS' -derivedDataPath "$CLEAN_DEV_BUILDS/magra-starter" build
```

## What is in it

| File | Screen |
|---|---|
| `MagraStarterApp.swift` | The app, accent check (debug), and one destinations list driving a `TabView` on compact width and a `NavigationSplitView` sidebar on regular width and Mac |
| `OverviewScreen.swift` | Tab page: metric grid with topic labels and named comparisons, an Insights section whose rows open the insight page, a ledger section |
| `InsightScreen.swift` | Single-topic insight page: topic wash, hero (original visual, finding, basis, trust), summary chips, trend chart, facts |
| `SettingsScreen.swift` | The platform's Settings idiom: grouped form, system tile icons |
| `OnboardingScreen.swift` | Optional first run: one floating glass secondary control (Skip), one primary button (Continue) |
| `FixturesScreen.swift` | Acceptance fixture: long names, large values, "Unavailable", a failed read with Try Again, the loading swap, an empty chart |

Rules the screens follow are in `docs/08-app-leg.md` (app leg, topic colours, insight pattern, chips, charts) and `docs/09-app-swiftui-kit.md` (the kit API).

## Screenshots and launch arguments

`-magraStart <section id>` opens a section, `-magraSkipOnboarding YES` suppresses the first-run sheet and `-magraScrollTo <anchor>` opens a long screen at a section (`names`, `values`, `reads` on Fixtures; `chart` on the insight page). With a booted simulator:

```sh
xcrun simctl install booted "$CLEAN_DEV_BUILDS/magra-starter/Build/Products/Debug-iphonesimulator/MagraStarter.app"
xcrun simctl ui booted appearance dark
xcrun simctl ui booted content_size accessibility-extra-extra-extra-large
xcrun simctl launch booted uk.magrathean.magra.starter -magraStart fixtures -magraSkipOnboarding YES
xcrun simctl io booted screenshot fixtures.png
```

`screenshots/` holds the reference renders: iPhone Overview and insight page in both appearances, iPhone Fixtures at the largest accessibility size, and the iPad sidebar.
