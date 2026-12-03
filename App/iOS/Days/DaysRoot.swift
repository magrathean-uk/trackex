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
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { if model.services.demo.isOn { SampleDataLabel() } }
            }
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

/// Settings > Export GPX or Delete a day ("Export a day", "Delete a day"): every date newest first, grouped by
/// month, as text rows of date and distance. It reads only the day index (saved copy first, then the hub once),
/// with the same pending-deletion and tombstone rules as Days, and no tracks or thumbnails. Choosing a date
/// opens that Day; only its own details start an export or a deletion.
struct ChooseDayScreen: View {
    let model: AppModel
    let purpose: ChooseDayPurpose
    let open: (LocalDay) -> Void
    @State private var days: DaysModel

    init(model: AppModel, purpose: ChooseDayPurpose, open: @escaping (LocalDay) -> Void) {
        self.model = model
        self.purpose = purpose
        self.open = open
        _days = State(initialValue: DaysModel(model: model, listOnly: true))
    }

    var body: some View {
        DaysContent(
            days: days, showSummary: false, pendingPoints: model.outboxStatus?.pendingPoints ?? 0, textRows: true,
            open: open)
            .navigationTitle(purpose.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
            // One load per visit: the screen stays mounted under the Day it opens, and a deletion there reaches
            // it through `HistoryChanges`.
            .task { await days.load() }
            .onReceive(NotificationCenter.default.publisher(for: HistoryChanges.didChange)) { note in
                guard HistoryChanges.concerns(note, reader: days) else { return }
                let target = HistoryChanges.deletion(in: note)
                Task { await days.historyChanged(deletion: target) }
            }
            .accessibilityIdentifier(purpose == .export ? "settings.chooseDay.export" : "settings.chooseDay.delete")
    }
}

/// One date in the Settings chooser: the date, its distance trailing in tabular figures, and a disclosure; no
/// map drawing. Read as one button.
struct ChooseDayRow: View {
    let day: DaySummary
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Button(action: action) {
            HStack(spacing: MagraSpace.s) {
                if dynamicTypeSize.isAccessibilitySize {
                    // At accessibility sizes the distance goes under the date rather than squeezing it.
                    VStack(alignment: .leading, spacing: 2) {
                        date
                        distance
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    date
                    Spacer(minLength: MagraSpace.s)
                    distance
                }
                Image(systemName: "chevron.right")
                    .font(TrackexType.caption)
                    .foregroundStyle(Color.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, MagraSpace.l)
            .padding(.vertical, MagraSpace.s)
            .frame(minHeight: TrackexLayout.settingsRowMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.label(day))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("days.row")
    }

    private var date: some View {
        Text(DaysText.rowDate(day.date))
            .font(TrackexType.rowTitle)
            .foregroundStyle(Color.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var distance: some View {
        Text(Self.distance(day))
            .font(MagraType.label.monospacedDigit())
            .foregroundStyle(Color.textSecondary)
    }

    /// The trailing figure: the distance, or "Updating" while an area deletion is unconfirmed.
    static func distance(_ day: DaySummary, locale: Locale = .autoupdatingCurrent) -> String {
        day.figuresPending ? DaysText.updating : DaysText.distance(day.distanceMetres, locale: locale)
    }

    /// "Tuesday 24 November 2026, 18.4 kilometres", or the date and "Updating".
    static func label(_ day: DaySummary, locale: Locale = .autoupdatingCurrent) -> String {
        let figure = day.figuresPending ? DaysText.updating : DaysText.spokenDistance(day.distanceMetres, locale: locale)
        return "\(DaysText.fullDate(day.date)), \(figure)"
    }
}

extension ChooseDayPurpose {
    /// The chooser's title (docs/design/DESIGN.md, Settings > Data).
    var title: String {
        switch self {
        case .export: "Export a day"
        case .delete: "Delete a day"
        }
    }
}

extension DaysModel {
    /// The app's Days data: its history (or the UI tests' stand-in), zones and deletions.
    convenience init(model: AppModel, listOnly: Bool = false) {
        let environment = model.environment
        self.init(
            history: DaysUITest.history(environment.history), zones: SampleReaderZones.of(environment),
            deletions: environment.deletions,
            log: environment.diagnostics, listOnly: listOnly)
    }
}
