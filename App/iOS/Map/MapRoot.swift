import SwiftUI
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
    @State private var freshness: HistoryFreshnessBox
    @State private var location: LocationSetting?
    /// How far the banner moves down while the offline note shows under the pill.
    @ScaledMetric(relativeTo: .caption) private var staleClearance = TTSpace.l * 2
    @Environment(\.openMapMenuItem) private var openMenuItem
    @Environment(\.mapShellStatus) private var shellStatus
    @Environment(\.reportHistoryFreshness) private var reportFreshness
    @Environment(\.scenePhase) private var scenePhase

    init(environment: AppEnvironment) {
        self.environment = environment
        let freshness = HistoryFreshnessBox()
        _freshness = State(initialValue: freshness)
        let history = HistoryFreshnessRecorder(base: environment.history, box: freshness)
        _model = State(initialValue: MapModel(history: history, zones: environment.zones))
    }

    var body: some View {
        ZStack(alignment: .top) {
            GlowMapView(model: model, renderer: GlowRenderCore())
                .ignoresSafeArea()
            MapControls(model: model)
                .padding(.horizontal, TTSpace.screenPadding)
                .padding(.top, TTLayout.mapPillTop)
            if model.colourBySpeed {
                VStack {
                    Spacer()
                    MapSpeedLegend()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(TTSpace.screenPadding)
                }
            }
            status
            if let cause = stopCause {
                MapStopBanner(cause: cause) { PermissionRequester.openSystemSettings() }
                    .padding(.horizontal, TTLayout.mapEdgeInset)
                    .padding(model.isStripOpen ? .bottom : .top, bannerInset)
                    .frame(maxHeight: .infinity, alignment: model.isStripOpen ? .bottom : .top)
            }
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
            guard phase == .active else { return }
            readTracking()
            Task { await model.reloadIfStale() }
        }
        .onChange(of: shellStatus.outbox?.lastUploadAt) {
            // New points reached the hub: show them, without waiting for the next foreground.
            guard scenePhase == .active else { return }
            Task { await model.reloadIfStale(maxAge: 0) }
        }
        .onChange(of: freshness.value, initial: true) { _, value in reportFreshness(value) }
    }

    private var dotState: MapStatusDotState {
        MapStatusDotState(MapStatusInputs(
            outbox: shellStatus.outbox, history: freshness.value,
            notificationsAllowed: shellStatus.notificationsAllowed, trackingRuns: trackingRuns))
    }

    /// Tracking runs only with Location set to Always and precise; the stop banner names the cause.
    private func readTracking() {
        location = PermissionRequester.currentLocationSetting()
    }

    private var trackingRuns: Bool { location?.allowsTracking ?? true }

    private var stopCause: MapStopCause? { location.flatMap(MapStopCause.init) }

    /// Under the status dot and the pill, and under the offline note when it shows. While the time strip
    /// is open it takes the top, so the banner stays and moves above the speed and menu buttons instead.
    private var bannerInset: CGFloat {
        if model.isStripOpen {
            return TTLayout.mapEdgeInset + (TTLayout.floatingButton + TTSpace.s) * 2
        }
        return TTLayout.mapChromeTop + TTLayout.floatingButton + TTSpace.s + (model.isStale ? staleClearance : 0)
    }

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
