import SwiftUI
import TrackexCore
import TrackexUI
import TrackexWatchSync

/// A destination on the Settings stack.
enum SettingsPage: Hashable {
    case upload, hub, watch, zones, diagnostics, licences
    #if DEBUG
    case magraFixtures
    #endif
    /// A page below Licences: the Trackex licence, the components and one package, or the notices.
    case licence(LicencesPage)
    /// The Import view, scrolled to Apple Health or Files.
    case importData(ImportFocus)
    /// "Choose a day" for Export GPX or Delete a day.
    case chooseDay(ChooseDayPurpose)
    /// A Day opened from the chooser.
    case day(LocalDay, ChooseDayPurpose)
}

enum ChooseDayPurpose: String, Hashable {
    case export, delete
}

/// Settings (docs/design/DESIGN.md, "Settings"): the tracking card, then Tracking, Sync and hub, Data,
/// Advanced and About on one scrolling page. It holds everything the build 12 Status sheet held: the upload
/// readings, Upload details, Watch, Hub and Pair, zone restore, imports and Diagnostics. Distances and speeds
/// follow the phone's region (item 4); Diagnostics shows only where `DiagnosticsAccess` allows it (item 6).
struct SettingsRoot: View {
    let model: AppModel
    let history: HistoryFreshness?
    let location: LocationSetting?
    @Binding var path: [SettingsPage]
    /// Bumped by the shell when badged Settings is chosen from another tab: scroll to the tracking card.
    let headerRequest: Int
    @State private var showPairing = false
    @State private var confirmsReset = false
    @State private var resetWaitingPoints = 0
    @State private var taps = 0
    @State private var watchSummary = StatusWatchSummary.load()
    @State private var watchBatchesWaiting: Int?
    @State private var watchReads = 0
    @State private var zoneCount: Int?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    private var stopCause: MapStopCause? {
        MapStopCause.current(location: location, runtimeStopped: model.runtimeStopped)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: MagraSpace.sectionSpacing) {
                    TrackingCard(state: trackingState, fix: fix)
                        .id(Self.headerID)
                    if model.services.demo.isOn {
                        // Sample data (item 12G): only the way out and About; nothing here records or uploads.
                        sampleHub
                    } else {
                        tracking
                        sync
                        data
                        if DiagnosticsAccess.isAvailable { advanced }
                    }
                    about
                    reset
                }
                .magraTabPage()
            }
            .onChange(of: headerRequest) { proxy.scrollTo(Self.headerID, anchor: .top) }
        }
        .background(MagraColor.ground)
        .accessibilityIdentifier("settings.list")
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.large)
        .navigationDestination(for: SettingsPage.self) { page in destination(page) }
        .pairingSheet(isPresented: $showPairing, model: model)
        .alert("Reset Trackex?", isPresented: $confirmsReset) {
            Button("Reset Trackex", role: .destructive) { ShellLauncher.shared.resetTrackex() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(ResetConfirmation.message(waitingPoints: resetWaitingPoints))
        }
        .task {
            refresh()
            await model.refreshNotificationAnswer()
            await model.router.refresh()
            await readZoneCount()
            await readWatchBatches()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            refresh()
            Task { await model.refreshNotificationAnswer() }
        }
        .onReceive(NotificationCenter.default.publisher(for: ReceivedWatchContextStore.didChange)) { _ in
            watchSummary = StatusWatchSummary.load()
            Task { await readWatchBatches() }
        }
        // A commit of watch batches moves the phone's acknowledged sequence without a new watch context, and a batch
        // the zones drop entirely does not change the outbox either.
        .onReceive(NotificationCenter.default.publisher(for: PhoneWatchReceiver.didAcknowledge)) { _ in
            Task { await readWatchBatches() }
        }
        .onChange(of: model.outboxStatus) { Task { await readWatchBatches() } }
        .onAppear { Task { await readZoneCount() } }
    }

    private static let headerID = "settings.header"

    private func refresh() {
        watchSummary = StatusWatchSummary.load()
        Task { await readWatchBatches() }
        model.refreshRuntimeStop()
        Task { await model.refreshRuntimeStopChecked() }
    }

    /// Only the latest read publishes, so one that waited on the store never overwrites a newer count.
    private func readWatchBatches() async {
        watchReads += 1
        let read = watchReads
        let count = await StatusWatchSummary.batchesWaiting(sink: model.environment.pointSink)
        guard read == watchReads else { return }
        watchBatchesWaiting = count
    }

    private func readZoneCount() async {
        zoneCount = try? await model.environment.zones.zones().count
    }

    // MARK: Sections

    private var tracking: some View {
        SettingsSection("Tracking") {
            SettingsRow(symbol: "applewatch", title: "Watch", value: watchSummary) { path.append(.watch) }
                .accessibilityIdentifier("settings.watch")
            SettingsDivider()
            SettingsRow(symbol: "circle.dashed", title: "Zones", value: zonesValue) { path.append(.zones) }
                .accessibilityIdentifier("settings.zones")
            if !model.zonesSettled {
                ZoneRestoreCard(
                    zones: model.environment.zones, addZones: { path.append(.zones) },
                    choose: { model.chooseWithoutZones(startWithoutZones: $0) }, doneAdding: { model.doneAddingZones() })
                    .padding(.horizontal, MagraSpace.cardPadding)
                    .padding(.bottom, MagraSpace.m)
            }
            // Only while alerts are off or never asked (item 2): the tap asks, or opens the system settings.
            if StopAlertsText.showsRow(model.notificationAnswer) {
                SettingsDivider()
                SettingsRow(
                    symbol: model.notificationAnswer == .refused ? "bell.slash" : "bell", title: "Stop alerts",
                    value: StopAlertsText.value(model.notificationAnswer),
                    symbolTint: model.notificationAnswer == .refused ? MagraColor.warning : nil
                ) { fixStopAlerts() }
                .accessibilityIdentifier("settings.stopAlerts")
            }
        }
    }

    private func fixStopAlerts() {
        guard model.notificationAnswer == .notAsked else {
            PermissionRequester.openSystemSettings()
            return
        }
        let model = model
        Task {
            _ = await model.permissions.requestNotifications()
            await model.refreshNotificationAnswer()
        }
    }

    private var zonesValue: String {
        // "Restoring", not the restore card's own title right under this row.
        if !model.zonesSettled { return "Restoring" }
        guard let zoneCount else { return "Unavailable" }
        return zoneCount == 1 ? "1 zone" : "\(zoneCount) zones"
    }

    private var data: some View {
        SettingsSection("Data") {
            SettingsRow(symbol: "heart", title: "Import Health", value: nil) {
                path.append(.importData(.health))
            }
                .accessibilityIdentifier("settings.importHealth")
            SettingsDivider()
            SettingsRow(symbol: "square.and.arrow.down", title: "Import GPX", value: nil) {
                path.append(.importData(.files))
            }
                .accessibilityIdentifier("settings.importGPX")
            SettingsDivider()
            SettingsRow(symbol: "square.and.arrow.up", title: "Export GPX", value: nil) {
                path.append(.chooseDay(.export))
            }
            .accessibilityIdentifier("settings.export")
            SettingsDivider()
            SettingsRow(symbol: "calendar.badge.minus", title: "Delete a day", value: nil) { path.append(.chooseDay(.delete)) }
                .accessibilityIdentifier("settings.delete")
        }
    }

    private var advanced: some View {
        SettingsSection("Advanced") {
            #if DEBUG
            SettingsRow(symbol: "square.grid.2x2", title: "Magra fixtures", value: nil) { path.append(.magraFixtures) }
            SettingsDivider()
            #endif
            SettingsRow(symbol: "stethoscope", title: "Diagnostics", value: nil) { path.append(.diagnostics) }
                .accessibilityIdentifier("settings.diagnostics")
        }
    }

    private var about: some View {
        SettingsSection("About") {
            if DiagnosticsAccess.isAvailable {
                // Five taps and the accessibility action are aliases of the Diagnostics row.
                build
                    .contentShape(Rectangle())
                    .onTapGesture {
                        taps += 1
                        if taps >= 5 {
                            taps = 0
                            path.append(.diagnostics)
                        }
                    }
                    .accessibilityAction(named: "Open diagnostics") { path.append(.diagnostics) }
            } else {
                build
            }
            SettingsDivider()
            SettingsRow(symbol: AboutSymbols.licences, title: "Licences", value: nil) { path.append(.licences) }
                .accessibilityIdentifier("settings.licences")
            SettingsDivider()
            // The published pages (docs/legal/app-store-urls.md) and the NOTICE source offer.
            SettingsRow(symbol: AboutSymbols.privacy, title: "Privacy", value: nil, external: true) { openURL(TrackexLegal.privacyURL) }
                .accessibilityHint("Opens the privacy notice in Safari")
                .accessibilityIdentifier("settings.privacy")
            SettingsDivider()
            SettingsRow(symbol: AboutSymbols.support, title: "Support", value: nil, external: true) { openURL(TrackexLegal.supportURL) }
                .accessibilityHint("Opens the support page in Safari")
                .accessibilityIdentifier("settings.support")
            SettingsDivider()
            SettingsRow(symbol: AboutSymbols.sourceCode, title: "Source code", value: nil, external: true) {
                openURL(TrackexLegal.sourceCodeURL)
            }
                .accessibilityHint("Opens the source code repository in Safari")
                .accessibilityIdentifier("settings.sourceCode")
        }
    }

    private var reset: some View {
        SettingsSection("Reset") {
            SettingsRow(symbol: "trash", title: "Reset Trackex", value: nil, symbolTint: MagraColor.danger, role: .destructive) {
                Task {
                    resetWaitingPoints = await ResetConfirmation.waitingPoints(model: model)
                    confirmsReset = true
                }
            }
            .accessibilityIdentifier("settings.reset")
        }
    }

    private var build: some View {
        SettingsReading(
            symbol: AboutSymbols.version, title: "Version", value: BuildInfo.versionText,
            spoken: "Version \(BuildInfo.versionText)", identifier: "settings.build")
    }

    // MARK: Destinations

    /// The destinations that need nothing from the stack.
    @ViewBuilder private func plainDestination(_ page: SettingsPage) -> some View {
        switch page {
        case .diagnostics: if DiagnosticsAccess.isAvailable { DiagnosticsScreen(model: model) }
        case .licences: LicencesScreen()
        case let .licence(page): LicencesDestination(page: page)
        case let .importData(focus):
            FeatureHost.entry(ImportFeature.self, model.environment).environment(\.importFocus, focus)
        default: EmptyView()
        }
    }

    @ViewBuilder private func destination(_ page: SettingsPage) -> some View {
        switch page {
        #if DEBUG
        case .magraFixtures: MagraFixturesScreen(title: "Magra fixtures")
        #endif
        case .upload: StatusUploadDetail(model: model, history: history, watchBatchesWaiting: watchBatchesWaiting)
        case .hub: StatusHubDetail(model: model)
        case .watch: FeatureHost.entry(WatchFeature.self, model.environment)
        case .zones:
            FeatureHost.entry(ZonesFeature.self, model.environment)
                .toolbar(.hidden, for: .tabBar)
                .onDisappear { Task { await readZoneCount() } }
        case .diagnostics, .licences, .licence, .importData: plainDestination(page)
        case let .chooseDay(purpose):
            ChooseDayScreen(model: model, purpose: purpose) { path.append(.day($0, purpose)) }
        case let .day(date, purpose):
            FeatureHost.entry(DayFeature.self, model.environment)
                .environment(\.openedDay, date)
                .environment(\.dayOrigin, .chooser(purpose))
                .toolbar(.hidden, for: .tabBar)
        }
    }
}

extension SettingsRoot {
    // MARK: Sync and hub

    private var sync: some View {
        let status = model.outboxStatus
        let leading = StatusHeadline(
            status, history: history, trackingKnown: true, pairingLoss: model.router.pairingLoss,
            watchBatchesWaiting: watchBatchesWaiting)
        return SettingsSection("Sync and hub") {
            SettingsRow(
                symbol: "link", title: "Hub",
                value: SettingsText.pairing(model.router.pairing, loss: model.router.pairingLoss),
                symbolTint: model.router.pairingLoss == nil ? nil : MagraColor.warning
            ) { path.append(.hub) }
            .accessibilityIdentifier("settings.hub")
            if model.router.pairingLoss != nil {
                Button("Pair") { showPairing = true }
                    .buttonStyle(MagraLinkButtonStyle())
                    .font(MagraType.bodyEmphasized)
                    .frame(maxWidth: .infinity, minHeight: MagraLayout.minimumTapTarget, alignment: .leading)
                    .padding(.leading, MagraSpace.cardPadding + MagraLayout.settingsTile + MagraSpace.m)
                    .accessibilityIdentifier("sync.pair")
            }
            SettingsDivider()
            // A lost pairing is said once, on the Hub row with its Pair button; Upload details does not repeat it.
            let pairingLost = leading.cause == .pairingLost
            SettingsRow(
                symbol: "arrow.triangle.2.circlepath", title: "Upload details",
                value: pairingLost ? nil : SyncText.uploadRowValue(status, headline: leading),
                valueSymbol: leading.cause == .ok || pairingLost ? nil : leading.symbol,
                valueTint: leading.tone == .ok ? nil : leading.tone.magraColor, spoken: leading.title
            ) { path.append(.upload) }
            .accessibilityIdentifier("settings.upload")
            if model.hubUnreachable { SettingsRowNote(text: SyncText.hubUnreachable, identifier: "settings.hubUnreachable") }
        }
    }

    // MARK: Sample data

    /// Sample data's only Settings section besides About (docs/design/mockups/tabs.js, "sample-settings").
    var sampleHub: some View {
        SettingsSection("Hub") {
            SettingsRow(symbol: "link", title: DemoText.connect, value: nil) { connectOwnHub() }
                .accessibilityIdentifier("settings.connectHub")
        }
    }

    /// Leaves sample data; the shell shows onboarding's hub setup, or, without its hand-over, Hub offers Pair.
    private func connectOwnHub() {
        guard !model.services.demo.leave() else { return }
        path = [.hub]
    }

    // MARK: Tracking card

    var trackingState: TrackingCard.State {
        if model.services.demo.isOn { return .sample }
        if let stopCause { return .stopped(stopCause) }
        if !model.zonesSettled { return .restoring }
        if location == nil { return .checking }
        if model.zoneSleeping { return .sleeping }
        return .recording
    }

    /// A confirmed runtime stop re-arms tracking; Location never asked is requested; any other permission cause
    /// opens the system settings.
    var fix: () -> Void {
        let model = model, action = stopCause?.fixAction
        return {
            switch action {
            case .rearm?: Task { await model.rearmTracking() }
            case .requestLocation?: Task { await model.requestLocationAndStart() }
            case .openSystemSettings?, nil: PermissionRequester.openSystemSettings()
            }
        }
    }
}

enum StopAlertsText {
    /// The Stop alerts row shows only while alerts are off or were never asked; allowed or unknown hides it.
    static func showsRow(_ answer: PermissionAnswer?) -> Bool {
        answer == .refused || answer == .notAsked
    }

    static func value(_ answer: PermissionAnswer?) -> String {
        switch answer {
        case .granted?, .limited?: "Allowed"
        case .refused?: "Off"
        case .notAsked?: "Not requested"
        case nil: "Unavailable"
        }
    }
}
