import SwiftUI
import TrackexCore
import TrackexUI

/// The Days tab (docs/design/DESIGN.md, "Days"): its own `NavigationStack`, the summary, then every recorded
/// date newest first, grouped by month. A row pushes the same Day the map opens; coming back reads the
/// history again, so a deleted day is gone here and on the map.
struct DaysRoot: View {
    let model: AppModel
    @State private var days: DaysModel
    @State private var path: [LocalDay] = []
    @Environment(\.scenePhase) private var scenePhase

    init(model: AppModel) {
        self.model = model
        _days = State(initialValue: DaysModel(model: model))
    }

    var body: some View {
        NavigationStack(path: $path) {
            DaysContent(
                days: days, showSummary: true, pendingPoints: model.outboxStatus?.pendingPoints ?? 0,
                open: { path.append($0) }, openHub: { model.settingsPagePending = .hub })
            .navigationTitle("Days")
            .navigationBarTitleDisplayMode(.large)
            .navigationDestination(for: LocalDay.self) { date in
                FeatureHost.entry(DayFeature.self, model.environment)
                    .environment(\.openedDay, date)
                    .environment(\.dayOrigin, .days)
                    .toolbar(.hidden, for: .tabBar)
            }
        }
        .task { await days.load() }
        .task { await days.followZones() }
        .onReceive(NotificationCenter.default.publisher(for: HistoryChanges.didChange)) { note in
            // A deletion anywhere (Map, Days, Settings, Zones) or a refresh on another tab, while mounted.
            guard HistoryChanges.concerns(note, reader: days) else { return }
            let target = HistoryChanges.deletion(in: note)
            Task { await days.historyChanged(deletion: target) }
        }
        .onChange(of: path) { previous, current in
            // Back from a Day, which may have been deleted: every reader, this one included, reads again.
            if current.count < previous.count { HistoryChanges.post() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await days.load() } }
        }
        .onChange(of: model.outboxStatus?.lastUploadAt) { Task { await days.load() } }
        // A deletion confirmed (or given up): "Updating" figures return with the next read.
        .onChange(of: model.outboxStatus?.pendingDeletions) { Task { await days.load() } }
        .onChange(of: ImportRuntime.shared(for: model.environment).model.finishedRuns) {
            Task { await days.load() }
        }
    }
}

/// Settings > Export GPX or Delete a day: the same rows and states as Days, without the summary. Choosing a
/// date opens that Day; only its own details start an export or a deletion.
struct ChooseDayScreen: View {
    let model: AppModel
    let purpose: ChooseDayPurpose
    let open: (LocalDay) -> Void
    @State private var days: DaysModel

    init(model: AppModel, purpose: ChooseDayPurpose, open: @escaping (LocalDay) -> Void) {
        self.model = model
        self.purpose = purpose
        self.open = open
        _days = State(initialValue: DaysModel(model: model))
    }

    var body: some View {
        DaysContent(days: days, showSummary: false, pendingPoints: model.outboxStatus?.pendingPoints ?? 0, open: open)
            .navigationTitle("Choose a day")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
            .task { await days.load() }
            .task { await days.followZones() }
            .onAppear { Task { await days.load() } }
            .onReceive(NotificationCenter.default.publisher(for: HistoryChanges.didChange)) { note in
                guard HistoryChanges.concerns(note, reader: days) else { return }
                let target = HistoryChanges.deletion(in: note)
                Task { await days.historyChanged(deletion: target) }
            }
            .accessibilityIdentifier(purpose == .export ? "settings.chooseDay.export" : "settings.chooseDay.delete")
    }
}

extension DaysModel {
    /// The app's Days data: its history (or the UI tests' stand-in), zones and deletions.
    convenience init(model: AppModel) {
        let environment = model.environment
        self.init(
            history: DaysUITest.history(environment.history), zones: environment.zones, deletions: environment.deletions,
            log: environment.diagnostics)
    }
}
