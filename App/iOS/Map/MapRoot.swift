import SwiftUI
import TrackexCore
import TrackexUI

/// The all-time map screen and the root of the shell's one `NavigationStack`. A tapped route pushes the
/// `DayFeature` entry for its day; coming back reads the history again, so a day deleted there is gone
/// from the map. The menu button opens Zones, Import, Sync and Settings through `openMapMenuItem`; the
/// status dot top left opens Sync the same way. The overlay draws with
/// `GlowRenderCore` itself rather than `environment.renderer`, which the shell still fills with a
/// stand-in that draws nothing.
struct MapRoot: View {
    let environment: AppEnvironment
    @State private var model: MapModel
    @State private var freshness: HistoryFreshnessBox
    @State private var trackingRuns = true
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
                .padding(.top, TTSpace.s)
            if model.colourBySpeed {
                VStack {
                    Spacer()
                    MapSpeedLegend()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(TTSpace.screenPadding)
                }
            }
            status
        }
        .overlay(alignment: .topLeading) {
            MapStatusDot(state: dotState) { openMenuItem(.sync) }
                .padding(TTLayout.mapEdgeInset)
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
            if previous != nil, current == nil { Task { await model.reload() } }
        }
        .task { await model.load() }
        .task { await model.followZones() }
        .onAppear { readTracking() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { readTracking() } }
        .onChange(of: freshness.value, initial: true) { _, value in reportFreshness(value) }
    }

    private var dotState: MapStatusDotState {
        MapStatusDotState(MapStatusInputs(
            outbox: shellStatus.outbox, history: freshness.value,
            notificationsAllowed: shellStatus.notificationsAllowed, trackingRuns: trackingRuns))
    }

    /// Tracking runs only with Location set to Always and precise, the causes the stop banner names.
    private func readTracking() {
        trackingRuns = environment.location.authorization() == .always
    }

    private var menu: some View {
        Menu {
            ForEach(MapMenuItem.allCases) { item in
                Button { openMenuItem(item) } label: { Label(item.title, systemImage: item.systemImage) }
                    .accessibilityIdentifier("map.menu.\(item.rawValue)")
            }
        } label: {
            Image(systemName: "ellipsis")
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
            EmptyView()
        }
    }
}
