import SwiftUI
import TrackexCore
import TrackexUI
import TrackexWatchSync

/// A page one level below Status.
enum StatusPage: Hashable {
    case upload, watch, hub, diagnostics
}

/// Status (docs/design/mockups/status.html), the sheet the map's trailing bar cell opens. It replaces the
/// Sync sheet and the Settings screen: the headline from the shared `StatusHeadline` priority with its one
/// action, the four upload readings, then Upload details, Watch, Zones, Import and Hub, and the build line
/// whose five taps open Diagnostics. Zones and Import close Status and push onto the map's stack.
struct StatusSheet: View {
    let model: AppModel
    let history: HistoryFreshness?
    /// Closes Status and opens Zones or Import on the map's stack.
    let open: (MapMenuItem) -> Void
    let done: () -> Void
    @Binding var detent: PresentationDetent
    @State private var path: [StatusPage] = []
    /// Read when the sheet is made, so the first frame already shows whether tracking runs.
    @State private var location: LocationSetting? = PermissionRequester.currentLocationSetting()
    @State private var showPairing = false
    @State private var taps = 0
    @State private var watchSummary = StatusWatchSummary.load()
    @Environment(\.scenePhase) private var scenePhase

    private var inputs: StatusInputs {
        StatusInputs(
            outbox: model.outboxStatus, history: history, location: location, pairingLoss: model.router.pairingLoss,
            notificationsAllowed: model.notificationAnswer != .refused)
    }

    var body: some View {
        NavigationStack(path: $path) {
            root
                .navigationTitle("Status")
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: StatusPage.self) { page in
                    switch page {
                    case .upload: StatusUploadDetail(model: model, history: history)
                    case .watch: FeatureHost.entry(WatchFeature.self, model.environment)
                    case .hub: StatusHubDetail(model: model)
                    case .diagnostics: DiagnosticsScreen(model: model)
                    }
                }
        }
        .onChange(of: path) { _, pages in
            if !pages.isEmpty { detent = .large }  // a child page opens at the large detent
        }
        .pairingSheet(isPresented: $showPairing, model: model)
        .task {
            location = PermissionRequester.currentLocationSetting()
            await model.refreshNotificationAnswer()
            await model.router.refresh()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            location = PermissionRequester.currentLocationSetting()
            watchSummary = StatusWatchSummary.load()
            Task { await model.refreshNotificationAnswer() }
        }
        .onReceive(NotificationCenter.default.publisher(for: ReceivedWatchContextStore.didChange)) { _ in
            watchSummary = StatusWatchSummary.load()
        }
    }

    private var root: some View {
        let headline = StatusHeadline(inputs)
        return ScrollView {
            VStack(alignment: .leading, spacing: TTSpace.s) {
                header
                StatusHeadlineBlock(
                    headline: headline, caption: caption(for: headline),
                    action: headlineAction(for: headline))
                if model.notificationAnswer == .refused, headline.cause != .notificationsOff {
                    NotificationsBanner()
                        .padding(TTSpace.m)
                        .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
                }
                StatusMetrics(status: model.outboxStatus)
                links(headline: headline)
                buildLine
            }
            .padding(.horizontal, TTSpace.l)
            .padding(.bottom, TTSpace.sheetBottomPadding)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(Color.surfaceBase)
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                headerTitle
                Spacer(minLength: TTSpace.s)
                doneButton
            }
            VStack(alignment: .leading, spacing: 0) {
                headerTitle
                doneButton
            }
        }
        .frame(minHeight: TTLayout.minimumTapTarget)
        .padding(.top, TTSpace.s)
    }

    private var headerTitle: some View {
        Text("Status")
            .font(TTType.cardTitle)
            .foregroundStyle(Color.textPrimary)
            .accessibilityAddTraits(.isHeader)
    }

    private var doneButton: some View {
        Button("Done", action: done)
            .font(TTType.bodyEmphasized)
            .foregroundStyle(Color.trackexAccent)
            .ttMinimumTapTarget()
            .accessibilityIdentifier("status.done")
    }

    /// The line under the headline: the full cause, what the pairing needs, why alerts matter, or the last upload.
    private func caption(for headline: StatusHeadline) -> String {
        switch headline.cause {
        case .trackingStopped: inputs.stopCause?.message ?? SyncText.notSetUp
        case .pairingLost: model.router.pairingLoss?.cardText ?? SyncText.lastUpload(model.outboxStatus)
        case .notificationsOff: NotificationsBanner.explanation
        default: SyncText.lastUpload(model.outboxStatus)
        }
    }

    private func headlineAction(for headline: StatusHeadline) -> StatusHeadlineBlock.Action? {
        switch headline.cause {
        case .trackingStopped:
            StatusHeadlineBlock.Action(title: "Open Settings", identifier: "sync.openSettings") {
                PermissionRequester.openSystemSettings()
            }
        case .pairingLost:
            StatusHeadlineBlock.Action(title: "Pair", identifier: "sync.pair") { showPairing = true }
        case .notificationsOff:
            StatusHeadlineBlock.Action(title: "Open Settings", identifier: "status.notificationsSettings") {
                PermissionRequester.openSystemSettings()
            }
        default: nil
        }
    }

    /// Upload details, Watch, Zones, Import and Hub on one raised surface.
    private func links(headline: StatusHeadline) -> some View {
        VStack(spacing: 0) {
            StatusLinkRow(
                title: "Upload details", summary: SyncText.uploadSummary(model.outboxStatus, history: history),
                warning: SyncText.hasHeldBack(model.outboxStatus)
            ) { path.append(.upload) }
            .accessibilityIdentifier("status.upload")
            StatusDivider()
            StatusLinkRow(title: "Watch", summary: watchSummary) { path.append(.watch) }
                .accessibilityIdentifier("status.watch")
            StatusDivider()
            StatusLinkRow(title: MapMenuItem.zones.title, summary: nil) { open(.zones) }
                .accessibilityIdentifier("map.menu.zones")
            StatusDivider()
            StatusLinkRow(title: MapMenuItem.importData.title, summary: nil) { open(.importData) }
                .accessibilityIdentifier("map.menu.importData")
            StatusDivider()
            HStack(spacing: 0) {
                StatusLinkRow(
                    title: "Hub", summary: SettingsText.pairing(model.router.pairing, loss: model.router.pairingLoss)
                ) { path.append(.hub) }
                .accessibilityIdentifier("status.hub")
                // A lapsed pairing that is not the headline still offers Pair beside the Hub summary.
                if model.router.pairingLoss != nil, headline.cause != .pairingLost {
                    Button("Pair") { showPairing = true }
                        .font(TTType.bodyEmphasized)
                        .foregroundStyle(Color.trackexAccent)
                        .padding(.trailing, TTSpace.m)
                        .ttMinimumTapTarget()
                        .accessibilityIdentifier("sync.pair")
                }
            }
        }
        .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
    }

    /// "build N": five taps, or the VoiceOver action, open Diagnostics.
    private var buildLine: some View {
        Text("build \(model.identity.buildNumber)")
            .font(TTType.footnote)
            .foregroundStyle(Color.textTertiary)
            .frame(maxWidth: .infinity, minHeight: TTLayout.minimumTapTarget)
            .contentShape(Rectangle())
            .onTapGesture {
                taps += 1
                if taps >= 5 {
                    taps = 0
                    path.append(.diagnostics)
                }
            }
            .accessibilityAction(named: "Open diagnostics") { path.append(.diagnostics) }
            .accessibilityIdentifier("status.build")
    }
}

/// The headline: one glyph and one line for the leading condition, its caption, and at most one action.
struct StatusHeadlineBlock: View {
    struct Action {
        let title: String
        let identifier: String
        let perform: () -> Void
    }

    let headline: StatusHeadline
    let caption: String
    let action: Action?

    var body: some View {
        VStack(alignment: .leading, spacing: TTSpace.s) {
            HStack(alignment: .firstTextBaseline, spacing: TTSpace.m) {
                Image(systemName: headline.symbol)
                    .font(TTType.metricSecondaryValue)
                    .foregroundStyle(headline.colour)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(headline.title)
                        .font(TTType.bannerTitle)
                        .foregroundStyle(Color.textPrimary)
                    Text(caption)
                        .font(TTType.caption)
                        .foregroundStyle(Color.textSecondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("sync.headline")
            if let action {
                Button(action.title, action: action.perform)
                    .buttonStyle(CapsuleButtonStyle(kind: .control, height: TTLayout.minimumTapTarget))
                    .accessibilityIdentifier(action.identifier)
            }
        }
        .padding(.vertical, TTSpace.xs)
    }
}
