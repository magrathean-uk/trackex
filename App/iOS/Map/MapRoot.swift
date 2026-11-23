import SwiftUI
import UIKit
import TrackexCore
import TrackexUI

/// The all-time map screen and the root of the shell's one `NavigationStack`. A tapped route pushes the
/// `DayFeature` entry for its day; coming back reads the history again, so a day deleted there is gone
/// from the map. The menu button opens Zones, Import, Sync and Settings through `openMapMenuItem`; the
/// status dot top left opens Sync the same way. While Location is not Always and precise, the stop banner
/// sits under the top row (above the bottom right buttons while the time strip is open) and the status
/// dot is red. The overlay draws with
/// `GlowRenderCore` itself rather than `environment.renderer`, which the shell still fills with a
/// stand-in that draws nothing.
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
            MapControls(model: model) {
                if let cause = stopCause {
                    MapStopBanner(cause: cause) { PermissionRequester.openSystemSettings() }
                }
            }
                .padding(.horizontal, TTSpace.screenPadding)
                .padding(.top, TTLayout.mapPillTop)
            if model.colourBySpeed {
                VStack {
                    Spacer()
                    MapSpeedLegend()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(TTSpace.screenPadding)
                        .padding(.bottom, TTLayout.mapAttributionClearance)
                }
            }
            status
        }
        .overlay(alignment: .topLeading) {
            MapStatusDot(state: dotState) { openMenuItem(.sync) }
                .padding(.horizontal, TTLayout.mapEdgeInset)
                .padding(.top, TTLayout.mapChromeTop)
        }
        .overlay(alignment: .bottomTrailing) {
            menu.padding(TTLayout.mapEdgeInset)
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

    private var dotState: MapStatusDotState {
        MapStatusDotState(MapStatusInputs(
            outbox: shellStatus.outbox, history: model.displayedFreshness,
            notificationsAllowed: shellStatus.notificationsAllowed, trackingRuns: trackingRuns))
    }

    /// Tracking runs only with Location set to Always and precise; the stop banner names the cause.
    private func readTracking() {
        location = PermissionRequester.currentLocationSetting()
    }

    private var trackingRuns: Bool { location?.allowsTracking ?? true }

    private var stopCause: MapStopCause? { location.flatMap(MapStopCause.init) }

    /// Shown over the empty map: the design's caption, or a note that the first points are still on the phone.
    private var emptyCaption: String {
        (shellStatus.outbox?.pendingPoints ?? 0) > 0
            ? "Your first points are waiting to upload."
            : "No routes yet. Trackex records as you move."
    }

    private var menu: some View {
        Menu {
            ForEach(MapMenuItem.allCases) { item in
                Button { openMenuItem(item) } label: { Label(item.title, systemImage: item.systemImage) }
                    .accessibilityIdentifier("map.menu.\(item.rawValue)")
            }
        } label: {
            Image(systemName: "ellipsis")
                .foregroundStyle(Color.textPrimary)
                .frame(width: TTLayout.floatingButton, height: TTLayout.floatingButton)
                .background(TTUI.barSurface, in: Circle())
                .overlay { Circle().stroke(TTUI.hairline, lineWidth: 0.5) }
        }
        .accessibilityLabel("Menu")
        .accessibilityIdentifier("map.menu")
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
