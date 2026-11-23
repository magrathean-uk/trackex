import SwiftUI
import UIKit
import TrackexCore
import TrackexUI

/// The all-time map screen and the root of the shell's one `NavigationStack`. A tapped route pushes the
/// `DayFeature` entry for its day; coming back reads the history again, so a day deleted there is gone
/// from the map. The trailing cell of the map bar opens Status through `openMapMenuItem`; while an issue
/// other than a stop leads it shows that issue's glyph and short word. While Location is not Always and
/// precise, the stop row sits under the bar. Speed sits alone at the bottom trailing corner, its legend at
/// the bottom leading corner. The overlay draws with `GlowRenderCore` itself rather than
/// `environment.renderer`, which the shell still fills with a stand-in that draws nothing.
struct MapRoot: View {
    let environment: AppEnvironment
    @State private var model: MapModel
    @State private var location: LocationSetting?
    @Environment(\.openMapMenuItem) private var openMenuItem
    @Environment(\.mapShellStatus) private var shellStatus
    @Environment(\.reportHistoryFreshness) private var reportFreshness
    @Environment(\.scenePhase) private var scenePhase

    init(environment: AppEnvironment) {
        self.environment = environment
        _model = State(initialValue: MapModel(history: environment.history, zones: environment.zones))
    }

    var body: some View {
        ZStack(alignment: .top) {
            GlowMapView(model: model, renderer: GlowRenderCore())
                .ignoresSafeArea()
            status
            MapControls(model: model, status: {
                MapStatusCell(label: StatusButtonLabel(statusInputs)) {
                    model.isStripOpen = false  // Status opens over the map, not over an open strip
                    openMenuItem(.status)
                }
            }, below: {
                if let cause = stopCause {
                    MapStopBanner(cause: cause) { PermissionRequester.openSystemSettings() }
                }
            })
                .padding(.horizontal, TTLayout.mapEdgeInset)
                .padding(.top, TTLayout.mapChromeTop)
        }
        .overlay(alignment: .bottomLeading) {
            if model.colourBySpeed {
                MapSpeedLegend()
                    .padding(.leading, TTLayout.mapEdgeInset)
                    // Clear of the speed button at the trailing edge and of Apple's attribution below.
                    .padding(.trailing, TTLayout.floatingButton + TTLayout.mapEdgeInset + TTSpace.s)
                    .padding(.bottom, TTLayout.mapAttributionClearance)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            MapSpeedButton(isOn: $model.colourBySpeed)
                .padding(TTLayout.mapEdgeInset)
        }
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(item: $model.openedDay) { day in
            FeatureHost.entry(DayFeature.self, environment)
                .environment(\.openedDay, day)
        }
        .onChange(of: model.openedDay) { previous, current in
            // A day may have been deleted there: read again at once. One reload runs at a time, so this
            // and the foreground refresh below never double the requests.
            if previous != nil, current == nil { Task { await model.reloadIfStale(maxAge: 0) } }
        }
        .task { await model.load() }
        .task { await model.followZones() }
        .onAppear {
            readTracking()
            Task { await model.reloadIfStale() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { model.trimForBackground() }
            guard phase == .active else { return }
            readTracking()
            Task { await model.reloadIfStale() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            model.trimForBackground()
        }
        .onChange(of: shellStatus.outbox?.lastUploadAt) {
            // New points reached the hub: show them, without waiting for the next foreground.
            guard scenePhase == .active else { return }
            Task { await model.refreshAfterUpload() }
        }
        .onChange(of: ImportRuntime.shared(for: environment).model.finishedRuns) {
            // Any finished import run (Health from launch, background delivery or the button, or a file)
            // reads the history once; its upload ticks are coalesced above.
            Task { await model.refreshAfterImport() }
        }
        .onChange(of: model.displayedFreshness, initial: true) { _, value in reportFreshness(value) }
    }

    /// The one Status snapshot the bar cell reads; the stop row reads the same Location setting.
    private var statusInputs: StatusInputs {
        StatusInputs(
            outbox: shellStatus.outbox, history: model.displayedFreshness, location: location,
            pairingLoss: shellStatus.pairingLoss, notificationsAllowed: shellStatus.notificationsAllowed)
    }

    /// Tracking runs only with Location set to Always and precise; the stop row names the cause.
    private func readTracking() {
        location = PermissionRequester.currentLocationSetting()
    }

    private var stopCause: MapStopCause? { location.flatMap(MapStopCause.init) }

    /// Shown over the empty map: the design's caption, or a note that the first points are still on the phone.
    private var emptyCaption: String {
        (shellStatus.outbox?.pendingPoints ?? 0) > 0
            ? "Your first points are waiting to upload."
            : "No routes yet. Trackex records as you move."
    }

    @ViewBuilder private var status: some View {
        switch model.phase {
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .failed(message):
            ContentUnavailableView {
                Label("No history", systemImage: "map")
            } description: {
                Text(message)
            } actions: {
                Button("Try again") { Task { await model.reload() } }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready:
            if model.allDays.isEmpty {
                Text(emptyCaption)
                    .font(TTType.footnote)
                    .foregroundStyle(Color.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, TTSpace.screenPadding)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("map.empty")
            }
        }
    }
}

/// The trailing cell of the map bar (`map.menu`, "Status"): a neutral ellipsis while healthy, checking or
/// stopped, otherwise the leading issue's glyph in its tint and a short word in primary text. One tap opens
/// Status. The cell is at least 44 x 44 pt.
struct MapStatusCell: View {
    let label: StatusButtonLabel
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: TTSpace.xs) {
                Image(systemName: label.symbol)
                    .font(label.word == nil ? TTType.bodyEmphasized : TTType.caption)
                    .foregroundStyle(colour)
                if let word = label.word {
                    let text = Text(word)
                        .font(TTType.caption)
                        .foregroundStyle(Color.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    if label.isSavedCopy {
                        text.accessibilityIdentifier("map.stale")
                    } else {
                        text
                    }
                }
            }
            .padding(.horizontal, label.word == nil ? 0 : TTSpace.s)
            .frame(minWidth: TTLayout.minimumTapTarget, minHeight: TTLayout.minimumTapTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Status")
        .accessibilityValue(label.accessibilityValue)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("map.menu")
    }

    private var colour: Color {
        switch label.tone {
        case .ok, .neutral: .textPrimary
        case .pending: .statusPending
        case .error: .statusError
        }
    }
}
