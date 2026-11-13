import SwiftUI
import TrackexCore
import TrackexUI

/// The all-time map screen. A tapped route pushes the `DayFeature` entry for its day; coming back
/// reads the history again, so a day deleted there is gone from the map. The overlay draws with
/// `GlowRenderCore` itself rather than `environment.renderer`, which the shell still fills with a
/// stand-in that draws nothing.
struct MapRoot: View {
    let environment: AppEnvironment
    @State private var model: MapModel

    init(environment: AppEnvironment) {
        self.environment = environment
        _model = State(initialValue: MapModel(history: environment.history, zones: environment.zones))
    }

    var body: some View {
        NavigationStack {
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
        }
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
