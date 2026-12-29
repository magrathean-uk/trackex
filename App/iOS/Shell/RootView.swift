import SwiftUI
import TrackexCore
import TrackexUI

/// The app root: onboarding until it was finished, then the three tabs (docs/design/DESIGN.md, "Tab bar and
/// navigation"). A lost pairing never returns to onboarding: Settings > Hub offers Pair.
struct RootView: View {
    let model: AppModel
    @Environment(\.openURL) private var openURL

    var body: some View {
        switch model.router.route {
        case .loading:
            MagraColor.ground.ignoresSafeArea().overlay { ProgressView().accessibilityLabel("Loading Trackex") }
        case .onboarding:
            NavigationStack { OnboardingView(model: model, onTrySample: { await model.trySampleData() }) }
        case .main:
            MainTabs(model: model)
                .reportsNotice(
                    isPresented: ReportsNotice.isShown(
                        due: model.router.reportsNoticeDue, sampleData: model.services.demo.isOn),
                    openNotice: { openURL(TrackexLegal.privacyURL) },
                    settle: { model.router.settleReportsNotice() })
        }
    }
}

/// The three destinations, in this order. Stable raw values: the last chosen tab is stored under
/// `shell.selectedTab`, and an unknown value falls back to Map.
enum AppTab: String, Hashable, Sendable {
    case map, days, settings

    static let storageKey = "shell.selectedTab"
}

/// The badge on the Settings tab: one while tracking is stopped, recording is held for unsettled zones or points have
/// waited for an unreachable hub for a day.
enum SettingsBadge {
    static func count(stopCause: MapStopCause?, recordingHeld: Bool, uploadsOverdue: Bool = false) -> Int {
        stopCause != nil || recordingHeld || uploadsOverdue ? 1 : 0
    }

    static func accessibilityValue(stopCause: MapStopCause?, recordingHeld: Bool, uploadsOverdue: Bool = false) -> String {
        if stopCause != nil { return "Tracking stopped" }
        if recordingHeld { return "Recording on hold" }
        return uploadsOverdue ? "Uploads are waiting" : ""
    }
}

/// One native Liquid Glass `TabView` with a `NavigationStack` per tab, so each keeps its camera, scroll and
/// pushed screens while the others are chosen. A confirmed stop puts one red badge on Settings; choosing the
/// badged tab from another one lands on the tracking card with Fix in view.
private struct MainTabs: View {
    let model: AppModel
    @AppStorage(AppTab.storageKey) private var storedTab = AppTab.map.rawValue
    @State private var settingsPath: [SettingsPage] = []
    @State private var headerRequest = 0
    /// The height of the Pair card over the map, which the map's controls sit above (#298).
    @State private var pairCardInset: CGFloat = 0
    /// Read when the tabs are made, so the first frame already knows whether tracking is stopped.
    @State private var location: LocationSetting? = PermissionRequester.currentLocationSetting()
    @Environment(\.scenePhase) private var scenePhase

    /// Never in sample data: nothing records there, and its tracking card shows the sample, not a stop.
    private var stopCause: MapStopCause? {
        guard !model.services.demo.isOn else { return nil }
        return MapStopCause.current(location: location, runtimeStopped: model.runtimeStopped)
    }

    /// Recording is held for unsettled zones (a fresh install that skipped onboarding's zone page with "Set Up
    /// Later", DEC-062). Never in sample data, where nothing records.
    private var recordingHeld: Bool {
        !model.services.demo.isOn && !model.zonesSettled
    }

    private var uploadsOverdue: Bool {
        !model.services.demo.isOn && model.hubAlerts.uploadsOverdue
    }

    private var selection: Binding<AppTab> {
        Binding(
            get: { AppTab(rawValue: storedTab) ?? .map },
            set: { next in
                let previous = AppTab(rawValue: storedTab) ?? .map
                storedTab = next.rawValue
                // Settings badged for tracking, chosen from another tab: back to its root, at the tracking card.
                if next == .settings, previous != .settings, SettingsBadge.count(stopCause: stopCause, recordingHeld: recordingHeld) > 0 {
                    showTrackingCard()
                }
            })
    }

    /// Settings at its root, scrolled to the tracking card.
    private func showTrackingCard() {
        settingsPath = []
        headerRequest += 1
    }

    var body: some View {
        TabView(selection: selection) {
            Tab("Map", systemImage: "map", value: AppTab.map) {
                NavigationStack {
                    FeatureHost.entry(MapFeature.self, model.environment)
                        .environment(\.mapShellStatus, MapShellStatus(
                            outbox: model.outboxStatus, pairingLoss: model.router.pairingLoss,
                            isPaired: model.router.isPaired,
                            notificationsAllowed: model.notificationAnswer != .refused,
                            recordingHeld: recordingHeld))
                        .environment(\.reportHistoryFreshness, HistoryFreshnessAction { model.historyCheck.mapReports($0) })
                        .environment(\.mapPairCardInset, pairCardInset)
                        .overlay(alignment: .bottom) { MapPairCard(model: model) { pairCardInset = $0 } }
                }
            }
            .accessibilityIdentifier("tab.map")
            Tab("Days", systemImage: "calendar", value: AppTab.days) {
                DaysRoot(model: model)
            }
            .accessibilityIdentifier("tab.days")
            Tab("Settings", systemImage: "gearshape", value: AppTab.settings) {
                NavigationStack(path: $settingsPath) {
                    SettingsRoot(
                        model: model, history: model.historyCheck.freshness, location: location, path: $settingsPath,
                        headerRequest: headerRequest)
                }
            }
            .badge(SettingsBadge.count(
                stopCause: stopCause, recordingHeld: recordingHeld, uploadsOverdue: uploadsOverdue))
            .accessibilityValue(SettingsBadge.accessibilityValue(
                stopCause: stopCause, recordingHeld: recordingHeld, uploadsOverdue: uploadsOverdue))
            .accessibilityIdentifier("tab.settings")
        }
        .magraTabBarBehaviour()
        .onAppear { readLocation(.tabsShown) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { readLocation(.tabsActivated) }
        }
        // A stop notification tap: Settings at the tracking card, ahead of the restored tab and stack.
        .onChange(of: model.settingsFocusPending, initial: true) { _, pending in
            guard pending, model.takeSettingsFocus() else { return }
            storedTab = AppTab.settings.rawValue
            showTrackingCard()
        }
        // Another tab asked for a Settings page (Days: Settings > Hub).
        .onChange(of: model.settingsPagePending) { _, page in
            guard let page else { return }
            model.settingsPagePending = nil
            storedTab = AppTab.settings.rawValue
            settingsPath = [page]
        }
    }

    /// Tracking runs only with Location set to Always and precise, and stops at a confirmed runtime stop; the
    /// badge and the card read the same values.
    private func readLocation(_ event: PermissionRefresh) {
        location = PermissionRequester.currentLocationSetting()
        model.refreshRuntimeStop()
        let model = model
        Task { await event.run(checkStop: { await model.refreshRuntimeStopChecked() }) }
    }
}
