import SwiftUI
import TrackexCore
import TrackexTracking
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
    @State private var resetPreflight = ResetPreflight(phone: .unavailable)
    @State private var taps = 0
    @State private var watchSummary = StatusWatchSummary.load()
    @State private var watchBatchesWaiting: Int?
    @State private var watchReads = CoalescedReload()
    @State private var zoneCount: Int?
    @State private var zoneReads = CoalescedReload()
    @State private var backgroundRefresh = BackgroundRefresh.current
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    private var stopCause: MapStopCause? {
        MapStopCause.current(location: location, runtimeStopped: model.runtimeStopped)
    }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                Section {
                    TrackingCard(state: trackingState, fix: fix)
                        .id(Self.headerID)
                    // A stop has its own cause and Fix; nothing records in sample data.
                    if stopCause == nil, !model.services.demo.isOn, BackgroundRefreshNote.isShown(backgroundRefresh) {
                        BackgroundRefreshNote(setting: backgroundRefresh)
                    }
                }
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
            .onChange(of: headerRequest) { proxy.scrollTo(Self.headerID, anchor: .top) }
        }
        .accessibilityIdentifier("settings.list")
        .navigationTitle("Settings")
        .toolbarTitleDisplayMode(.inlineLarge)
        .navigationDestination(for: SettingsPage.self) { page in destination(page) }
        .pairingSheet(isPresented: $showPairing, model: model)
        .alert("Reset Trackex?", isPresented: $confirmsReset) {
            Button("Reset Trackex", role: .destructive) { ShellLauncher.shared.resetTrackex() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(resetPreflight.message)
        }
        .task {
            refresh()
            await model.refreshNotificationAnswer()
            await model.router.refresh()
        }
        // Again after pairing: until then there was no hub to ask.
        .task(id: model.router.isPaired) { await readHistory() }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            refresh()
            Task { await readHistory() }
            Task { await model.refreshNotificationAnswer() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.backgroundRefreshStatusDidChangeNotification)) { _ in
            backgroundRefresh = BackgroundRefresh.current
        }
        .onReceive(NotificationCenter.default.publisher(for: ReceivedWatchContextStore.didChange)) { _ in
            watchSummary = StatusWatchSummary.load()
            readWatchBatches()
        }
        // A commit of watch batches moves the phone's acknowledged sequence without a new watch context, and a batch
        // the zones drop entirely does not change the outbox either.
        .onReceive(NotificationCenter.default.publisher(for: PhoneWatchReceiver.didAcknowledge)) { _ in
            watchSummary = StatusWatchSummary.load()
            readWatchBatches()
        }
        .onChange(of: model.outboxStatus) { readWatchBatches() }
        .onAppear { readZoneCount() }
        // Zones that came back from a backup while Settings was open.
        .onChange(of: model.zonesSettled) { readZoneCount() }
    }

    private static let headerID = "settings.header"

    private func refresh() {
        backgroundRefresh = BackgroundRefresh.current
        watchSummary = StatusWatchSummary.load()
        readWatchBatches()
        model.refreshRuntimeStop()
        Task { await model.refreshRuntimeStopChecked() }
    }

    /// Asked for on every event that can move the count; `CoalescedReload` keeps that to the reads needed.
    private func readWatchBatches() {
        let sink = model.environment.pointSink
        watchReads.request({ await StatusWatchSummary.batchesWaiting(sink: sink) }, publish: { watchBatchesWaiting = $0 })
    }

    /// Only while the map has not reported where its history came from (`HistoryCheck`).
    private func readHistory() async {
        guard model.router.isPaired, !model.services.demo.isOn else { return }
        await model.historyCheck.read(DaysUITest.history(model.environment.history))
    }

    /// On entry and on the way back from Zones. A read that fails says Unavailable, not the count before it.
    private func readZoneCount() {
        let zones = model.environment.zones
        zoneReads.request({ try? await zones.zones().count }, publish: { zoneCount = $0 })
    }

    // MARK: Sections

    private var tracking: some View {
        SettingsSection("Tracking") {
            SettingsRow(symbol: "applewatch", title: "Watch", value: watchSummary, page: .watch)
                .accessibilityIdentifier("settings.watch")
            SettingsRow(symbol: "circle.dashed", title: "Zones", value: zonesValue, page: .zones)
                .accessibilityIdentifier("settings.zones")
            if !model.zonesSettled {
                ZoneRestoreCard(
                    zones: model.environment.zones, addZones: { path.append(.zones) },
                    choose: { model.chooseWithoutZones(startWithoutZones: $0) }, doneAdding: { model.doneAddingZones() })
            }
            // Only while alerts are off or never asked (item 2): the tap asks, or opens the system settings.
            if StopAlertsText.showsRow(model.notificationAnswer) {
                SettingsRow(
                    symbol: model.notificationAnswer == .refused ? "bell.slash" : "bell", title: "Stop alerts",
                    value: StopAlertsText.value(model.notificationAnswer),
                    symbolTint: model.notificationAnswer == .refused ? MagraColor.warning : nil,
                    action: fixStopAlerts)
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
            SettingsRow(symbol: "heart", title: "Import Health", value: nil, page: .importData(.health))
                .accessibilityIdentifier("settings.importHealth")
            SettingsRow(symbol: "square.and.arrow.down", title: "Import GPX", value: nil, page: .importData(.files))
                .accessibilityIdentifier("settings.importGPX")
            SettingsRow(symbol: "square.and.arrow.up", title: "Export GPX", value: nil, page: .chooseDay(.export))
                .accessibilityIdentifier("settings.export")
            SettingsRow(symbol: "calendar.badge.minus", title: "Delete a day", value: nil, page: .chooseDay(.delete))
                .accessibilityIdentifier("settings.delete")
        }
    }

    private var advanced: some View {
        SettingsSection("Advanced") {
            #if DEBUG
            SettingsRow(symbol: "square.grid.2x2", title: "Magra fixtures", value: nil, page: .magraFixtures)
            #endif
            SettingsRow(symbol: "stethoscope", title: "Diagnostics", value: nil, page: .diagnostics)
                .accessibilityIdentifier("settings.diagnostics")
        }
    }

    private var about: some View {
        SettingsSection("About") {
            if BuildInfo.hidesVersionRow {
                EmptyView()
            } else if DiagnosticsAccess.isAvailable {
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
            SettingsRow(symbol: AboutSymbols.licences, title: "Licences", value: nil, page: .licences)
                .accessibilityIdentifier("settings.licences")
            // The published pages (docs/legal/app-store-urls.md) and the NOTICE source offer.
            SettingsRow(symbol: AboutSymbols.privacy, title: "Privacy", value: nil, external: true) { openURL(TrackexLegal.privacyURL) }
                .accessibilityHint("Opens the privacy notice in Safari")
                .accessibilityIdentifier("settings.privacy")
            SettingsRow(symbol: AboutSymbols.support, title: "Support", value: nil, external: true) { openURL(TrackexLegal.supportURL) }
                .accessibilityHint("Opens the support page in Safari")
                .accessibilityIdentifier("settings.support")
            SettingsRow(symbol: AboutSymbols.sourceCode, title: "Source code", value: nil, external: true) {
                openURL(TrackexLegal.sourceCodeURL)
            }
                .accessibilityHint("Opens the source code repository in Safari")
                .accessibilityIdentifier("settings.sourceCode")
        }
    }

    private var reset: some View {
        SettingsSection("Reset", footer: model.services.demo.isOn ? ResetPreflight.sampleScope : ResetPreflight.settingsScope) {
            SettingsRow(symbol: "trash", title: "Reset Trackex", value: nil, symbolTint: MagraColor.danger, role: .destructive) {
                Task {
                    resetPreflight = await ResetConfirmation.preflight(model: model)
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
                .onDisappear { readZoneCount() }
        case .diagnostics, .licences, .licence, .importData: plainDestination(page)
        case let .chooseDay(purpose):
            ChooseDayScreen(model: model, purpose: purpose)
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
            watchBatchesWaiting: watchBatchesWaiting, historyFailure: model.historyCheck.failure)
        return SettingsSection("Sync and hub") {
            SettingsRow(
                symbol: "link", title: "Hub",
                value: SettingsText.pairing(model.router.pairing, loss: model.router.pairingLoss),
                symbolTint: model.router.pairingLoss == nil && model.pairingEndsSoon == nil ? nil : MagraColor.warning,
                page: .hub)
            .accessibilityIdentifier("settings.hub")
            if model.router.pairingLoss != nil {
                Button("Pair") { showPairing = true }
                    .accessibilityIdentifier("sync.pair")
            }
            // A lost pairing is said once, on the Hub row with its Pair button; Upload details does not repeat it.
            let pairingLost = leading.cause == .pairingLost
            SettingsRow(
                symbol: "arrow.triangle.2.circlepath", title: "Upload details",
                value: pairingLost ? nil : SyncText.uploadRowValue(status, headline: leading),
                valueSymbol: leading.cause == .ok || pairingLost ? nil : leading.symbol,
                valueTint: leading.tone == .ok ? nil : leading.tone.magraColor, spoken: leading.title, page: .upload)
            .accessibilityIdentifier("settings.upload")
            if model.hubUnreachable {
                SettingsRowNote(text: SyncText.hubUnreachable(pairing: model.router.pairing), identifier: "settings.hubUnreachable")
            } else if model.hubAlerts.uploadsOverdue {
                SettingsRowNote(text: SyncText.uploadsOverdue, identifier: "settings.uploadsOverdue")
            }
        }
    }

    // MARK: Sample data

    /// Sample data's only Settings section besides About (docs/design/mockups/tabs.js, "sample-settings").
    var sampleHub: some View {
        SettingsSection("Leave Sample Data", footer: DemoText.connectExplanation) {
            SettingsRow(symbol: "link", title: DemoText.connect, value: nil, action: connectOwnHub)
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
        let live = model.trackingEvidence.live(engineRunning: model.services.engine.isRunning)
        let lastSaved = model.trackingEvidence.lastSavedAt
        if let stopCause {
            // A restart in progress, or one that got no location, shows its own state for a runtime stop. A
            // Location setting that blocks tracking stays Stopped: a restart cannot fix it.
            if stopCause == .paused, live == .starting || live == .restartStalled { return .live(live, lastSaved: lastSaved) }
            return .stopped(stopCause)
        }
        if !model.zonesSettled { return .restoring }
        if location == nil { return .checking }
        if model.zoneSleeping { return .sleeping }
        return .live(live, lastSaved: lastSaved)
    }

    /// A confirmed runtime stop re-arms tracking; Location never asked is requested; any other permission cause
    /// opens the system settings.
    var fix: () -> Void {
        // A stalled restart re-arms again; nothing else leaves a Fix on a card that is not stopped.
        let model = model
        let stalled = model.trackingEvidence.live(engineRunning: model.services.engine.isRunning) == .restartStalled
        let action = stopCause?.fixAction ?? (stalled ? MapStopCause.FixAction.rearm : nil)
        return {
            switch action {
            case .rearm?: Task { await model.rearmTracking() }
            case .requestLocation?: Task { await model.requestLocationAndStart() }
            case .openSystemSettings?, nil: PermissionRequester.openSystemSettings()
            }
        }
    }
}
