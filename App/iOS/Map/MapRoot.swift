import SwiftUI
import UIKit
import TrackexCore
import TrackexUI

/// The pure all-time map (docs/design/DESIGN.md, "Pure Map"), the root of the Map tab's `NavigationStack`:
/// every clipped, speed-coloured route edge to edge under the status area and the tab bar, with no bar,
/// filter, strip, legend, speed switch or banner. A tapped route pushes the `DayFeature` entry for its day;
/// coming back reads the history again, so a day deleted there is gone. Loading, failure and emptiness are
/// spoken as the map's accessibility value; Days owns their visible states and the speed key lives in
/// Settings > About the map. The overlay draws with `GlowRenderCore` itself rather than
/// `environment.renderer`, which the shell still fills with a stand-in that draws nothing.
struct MapRoot: View {
    let environment: AppEnvironment
    @State private var model: MapModel
    @Environment(\.mapShellStatus) private var shellStatus
    @Environment(\.reportHistoryFreshness) private var reportFreshness
    @Environment(\.scenePhase) private var scenePhase

    init(environment: AppEnvironment) {
        self.environment = environment
        let model = MapModel(history: environment.history, zones: environment.zones)
        model.colourBySpeed = true  // speed colour is permanent (build 13)
        _model = State(initialValue: model)
    }

    var body: some View {
        GlowMapView(model: model, renderer: GlowRenderCore(), spokenState: accessibilityValue)
            .ignoresSafeArea()
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(item: $model.openedDay) { day in
                FeatureHost.entry(DayFeature.self, environment)
                    .environment(\.openedDay, day)
                    .toolbar(.hidden, for: .tabBar)
            }
            .onChange(of: model.openedDay) { previous, current in
                // A day may have been deleted there: read again at once. One reload runs at a time, so this
                // and the foreground refresh below never double the requests.
                if previous != nil, current == nil { Task { await model.reloadIfStale(maxAge: 0) } }
            }
            .task { await model.load() }
            .task { await model.followZones() }
            .onAppear { Task { await model.reloadIfStale() } }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { model.trimForBackground() }
                guard phase == .active else { return }
                Task { await model.reloadIfStale() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                model.trimForBackground()
            }
            .onReceive(NotificationCenter.default.publisher(for: HistoryChanges.didChange)) { _ in
                // Days pulled to refresh or a day was deleted from another tab: read the geometry again.
                Task { await model.reloadIfStale(maxAge: 0) }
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

    /// Loading, failed, empty, saved history or the number of recorded days, for VoiceOver and the UI tests.
    private var accessibilityValue: String {
        switch model.phase {
        case .loading: return "Loading history"
        case .failed: return "History could not be loaded"
        case .ready:
            let count = model.allDays.count
            if count == 0 { return "No recorded days" }
            let days = count == 1 ? "1 recorded day" : "\(count) recorded days"
            return model.isStale ? "\(days), saved history" : days
        }
    }
}

/// Posted when a view changed or retried the history (Days refresh, a deletion from Days or Settings), so
/// every mounted reader of the history reads it again.
enum HistoryChanges {
    static let didChange = Notification.Name("trackex.historyDidChange")

    @MainActor static func post() { NotificationCenter.default.post(name: didChange, object: nil) }
}
