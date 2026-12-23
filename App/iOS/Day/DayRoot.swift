import SwiftUI
import TrackexCore
import TrackexImport
import TrackexUI

/// The day screen the map, Days and Settings > Choose a day push. It reads the day they set in the
/// environment and shows its route, figures and speed chart, with delete-this-day.
struct DayRoot: View {
    let environment: AppEnvironment
    @Environment(\.openedDay) private var openedDay

    var body: some View {
        if let day = openedDay {
            DayScreen(day: day, environment: environment).id(day)
        } else {
            ContentUnavailableView(
                "No day selected", systemImage: "calendar", description: Text("Choose a day from Days or the map."))
        }
    }
}

/// The day as a full map: the route fills the screen; the system navigation bar carries Back, the date and the
/// day's three readings, and the bottom toolbar the day steps and the chart button that opens Day details.
/// Stepping to another date changes the day inside one `DayMapScreen`, so Day details stays presented at the
/// detent it was at (#304).
struct DayScreen: View {
    let environment: AppEnvironment
    @State private var current: LocalDay

    init(day: LocalDay, environment: AppEnvironment) {
        self.environment = environment
        _current = State(initialValue: day)
    }

    var body: some View {
        DayMapScreen(day: current, environment: environment, step: { current = $0 })
    }
}

struct DayMapScreen: View {
    let day: LocalDay
    let environment: AppEnvironment
    @State private var model: DayModel
    @State private var showDetails = false
    /// Settings > Choose a day opens the Day with its details once it has loaded.
    @State private var openedDetailsForChooser = false
    @State private var detailsDetent: PresentationDetent = .medium
    @State private var gpx = GPXExportJob()
    /// The status notices' measured height under the navigation bar and the screen's safe areas (which hold
    /// both system bars); the route is fitted clear of them.
    @State private var noticeHeight: CGFloat = 0
    @State private var safeArea = EdgeInsets()
    /// Day details' height from the screen's bottom edge once it has settled; nil while it is closed.
    @State private var settledSheetHeight: CGFloat?
    @State private var settleTask: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dayOrigin) private var origin
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    let step: (LocalDay) -> Void

    init(day: LocalDay, environment: AppEnvironment, step: @escaping (LocalDay) -> Void) {
        self.day = day
        self.environment = environment
        self.step = step
        _model = State(initialValue: Self.makeModel(day, environment))
    }

    private static func makeModel(_ day: LocalDay, _ environment: AppEnvironment) -> DayModel {
        DayModel(
            day: day, history: environment.history, deletions: environment.deletions,
            diagnostics: environment.diagnostics)
    }

    /// Starts afresh for another date while the sheet stays up: a new model (so the old chart, route and neighbours
    /// are gone at once), and an export or scrub of the old date cannot carry across. Safe to call twice.
    private func showDay() {
        guard model.day != day else { return }
        gpx.cancel()
        gpx = GPXExportJob()
        let next = Self.makeModel(day, environment)
        next.unitsLocale = locale
        model = next
    }

    var body: some View {
        ZStack {
            Color.mapBackdrop.ignoresSafeArea()
            if model.phase == .ready, !model.dayIsGone {
                DayScrubbedMap(
                    model: model, chromeInsets: chromeInsets,
                    sheetHeight: showDetails ? settledSheetHeight : nil, animated: !reduceMotion)
                    .ignoresSafeArea()
                    .accessibilityLabel("Route of the day")
                    .accessibilityIdentifier("day.route")
            }
            switch model.phase {
            case .loading:
                ProgressView().environment(\.colorScheme, .dark)
            case let .failed(message):
                failedPanel(message)
            case .ready:
                if model.dayIsGone { deletedPanel }
            }
        }
        .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { safeArea = $0 }
        .overlay(alignment: .top) {
            DayNotices(model: model)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { noticeHeight = $0 }
                .padding(.horizontal, TrackexLayout.mapEdgeInset)
                .padding(.top, TrackexLayout.mapChromeTop)
        }
        .overlay(alignment: .topLeading) { if DemoMode.isOnNow { SampleDataDayChip(barHeight: noticeHeight) } }
        // N1: Back is the system's glass back control, as on every other pushed screen. The date and the readings
        // are the bar's title and subtitle. The day steps and Day details sit in a 44 pt row above the home
        // indicator: the system bottom toolbar reports a 36 pt cell, which is short of the 44 pt target.
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { DayToolbar(model: model) }
        .toolbarColorScheme(.dark, for: .navigationBar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            DayBottomBar(model: model, step: step, openDetails: openDetails)
        }
        .sheet(isPresented: $showDetails, onDismiss: { settledSheetHeight = nil }, content: {
            // Keyed on the date: its scrub and list position start afresh, while the sheet itself stays presented.
            DayDetailsSheet(model: model, gpx: gpx, step: step, done: { showDetails = false }, purpose: chooserPurpose)
                .id(model.day)
                .onGeometryChange(for: CGFloat.self) { $0.size.height + $0.safeAreaInsets.bottom } action: {
                    settleSheet($0)
                }
                .presentationDetents([.medium, .large], selection: $detailsDetent)
                .presentationDragIndicator(.visible)
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        })
        // A day that could not be read (offline, never cached) has no details sheet: its "Delete this day"
        // asks here. While details is up the sheet asks instead, because this screen cannot present then.
        .alert(
            model.coverage.deleteConfirmTitle,
            isPresented: Binding(get: { !showDetails && model.deletion == .confirming }, set: { _ in })
        ) {
            // Synchronous: the state leaves `.confirming` inside the tap, so the question never comes back
            // and the deletion cannot be lost between the alert closing and a task starting.
            Button("Delete", role: .destructive) { model.confirmDelete() }
            Button("Cancel", role: .cancel) { model.cancelDelete() }
        } message: {
            Text(model.coverage.deleteConfirmMessage)
        }
        .onChange(of: day) { showDay() }
        .task(id: day) {
            showDay()
            let current = model
            await current.load()
            await current.loadNeighbours()
        }
        // A zone or deletion written while the day is open redraws it under the new rules.
        .task(id: day) {
            showDay()
            await model.followRules()
        }
        // Tracking goes on in the background: back in the foreground, or after a history change, the figures
        // and the points a new export takes are read again (#177).
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await model.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: HistoryChanges.didChange)) { _ in
            Task { await model.refresh() }
        }
        // The chart follows the Distance units picker (the shell's locale) at once.
        .onChange(of: locale, initial: true) { _, current in model.unitsLocale = current }
        .onChange(of: model.phase) { _, phase in
            guard case .chooser = origin, phase == .ready, !openedDetailsForChooser else { return }
            openedDetailsForChooser = true
            detailsDetent = dynamicTypeSize.isAccessibilitySize ? .large : .medium
            showDetails = true
        }
        .onChange(of: model.dayIsGone) { _, gone in
            // Close details as soon as the phone has removed the day, so the deletion panel shows.
            if gone { showDetails = false }
        }
        .onChange(of: model.deletion) { _, state in
            if state == .confirmed { dismiss() }
        }
    }

    /// The map's fitting insets: below the measured bar and above the safe bottom, with 12 pt clearance.
    private var chromeInsets: UIEdgeInsets {
        UIEdgeInsets(
            top: safeArea.top + (noticeHeight > 0 ? TrackexLayout.mapChromeTop + noticeHeight : 0) + DayLayout.clearance,
            left: TrackexLayout.mapEdgeInset + DayLayout.clearance,
            bottom: safeArea.bottom + DayLayout.clearance,
            right: TrackexLayout.mapEdgeInset + DayLayout.clearance)
    }

    /// Records the sheet's height after it stops changing, so the map is fitted once per detent rather
    /// than on every frame of a drag.
    private func settleSheet(_ height: CGFloat) {
        settleTask?.cancel()
        settleTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            settledSheetHeight = height
        }
    }

    private var chooserPurpose: ChooseDayPurpose? {
        if case let .chooser(purpose) = origin { purpose } else { nil }
    }

    /// Day details opens at medium, large at the accessibility sizes.
    private func openDetails() {
        detailsDetent = dynamicTypeSize.isAccessibilitySize ? .large : .medium
        showDetails = true
    }

    /// A day that could not be read: unavailable content with Try Again, and, offline and never cached, the
    /// day can still be deleted by its date.
    private func failedPanel(_ message: String) -> some View {
        ContentUnavailableView {
            Label(model.cacheCause == .recoveryHeld ? "History is held" : "No day", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Try Again") { Task { await model.load() } }
                .trackexSecondaryAction()
            if model.canDelete {
                Button("Delete This Day", role: .destructive) { model.askToDelete() }
                    .trackexSecondaryAction()
                    .accessibilityIdentifier("day.delete.unread")
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private var deletedPanel: some View {
        ContentUnavailableView {
            Label("Day deleted from this phone", systemImage: "trash")
        } description: {
            if let banner = model.deletionBanner {
                Text(banner)
                    .foregroundStyle(model.deletion == .confirmed ? MagraColor.success : MagraColor.text2)
                    .accessibilityIdentifier("day.deletion.status")
            }
        } actions: {
            Button(origin.backTitle) { dismiss() }
                .trackexPrimaryAction()
            // Only a day the hub refused to delete: the question is asked again, and a yes makes a new deletion.
            if model.canDelete {
                Button("Delete Again", role: .destructive) { model.askToDelete() }
                    .trackexSecondaryAction()
                    .accessibilityIdentifier("day.delete.again")
            }
        }
        .environment(\.colorScheme, .dark)
    }
}

/// The Day's navigation bar (docs/design/DESIGN.md, "Day view"): the date and its three readings as the title.
struct DayToolbar: ToolbarContent {
    let model: DayModel

    var body: some ToolbarContent {
        ToolbarItem(placement: .principal) { DayTitle(model: model) }
    }
}

/// Previous day and Next day at the leading end, Day details at the trailing end. Each control is a 44 pt
/// glass button. Day details covers this row at its medium height, so the sheet's own bar repeats the steps.
struct DayBottomBar: View {
    let model: DayModel
    let step: (LocalDay) -> Void
    let openDetails: () -> Void

    var body: some View {
        HStack(spacing: MagraSpace.s) {
            DayStepButton(model: model, direction: -1, step: step, identifier: "day.previous")
                .buttonStyle(.glass)
            DayStepButton(model: model, direction: 1, step: step, identifier: "day.next")
                .buttonStyle(.glass)
            Spacer(minLength: MagraSpace.s)
            if model.phase == .ready, !model.dayIsGone {
                Button(action: openDetails) {
                    Image(systemName: "chart.xyaxis.line")
                        .frame(width: MagraLayout.minimumTapTarget, height: MagraLayout.minimumTapTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.glass)
                .tint(MagraColor.text)
                .accessibilityLabel("Day details")
                .accessibilityIdentifier("day.details")
            }
        }
        .padding(.horizontal, TrackexLayout.mapEdgeInset)
        .frame(minHeight: MagraLayout.minimumTapTarget)
        .environment(\.colorScheme, .dark)
    }
}

/// Previous day or Next day, disabled at the ends of the recorded days. The Day's bottom row and the Day
/// details sheet's bar both carry it.
struct DayStepButton: View {
    let model: DayModel
    let direction: Int
    let step: (LocalDay) -> Void
    let identifier: String

    var body: some View {
        let target = direction < 0 ? model.previousDay : model.nextDay
        Button {
            if let target { step(target) }
        } label: {
            Image(systemName: direction < 0 ? "chevron.backward" : "chevron.forward")
                .frame(width: MagraLayout.minimumTapTarget, height: MagraLayout.minimumTapTarget)
                .contentShape(Rectangle())
        }
        .disabled(target == nil)
        .accessibilityLabel(direction < 0 ? "Previous day" : "Next day")
        .accessibilityIdentifier(identifier)
    }
}

/// The navigation bar's title: the date, and under it "42.7 km · 1 h 15 min · Max 118 km/h", shortened to
/// fewer whole readings where the line does not fit (Day details has all of them). VoiceOver reads each
/// reading on its own with its full units.
struct DayTitle: View {
    let model: DayModel
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: 0) {
            Text(TrackexDateText.dayTitle(model.day))
                .font(MagraType.cardTitle)
                .foregroundStyle(MagraColor.text)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("day.pill")
            if model.phase == .ready, !model.dayIsGone {
                summary
            }
        }
        // Bar titles stop growing where the system's own do.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private var summary: some View {
        let figures = DayFigure.all(model.stats, includeMean: false, locale: locale)
        return ViewThatFits(in: .horizontal) {
            line(figures)
            line(Array(figures.prefix(2)))
            line(Array(figures.prefix(1)))
        }
        .font(TrackexType.caption)
        .foregroundStyle(MagraColor.text2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("day.summary")
    }

    private func line(_ figures: [DayFigure]) -> some View {
        HStack(spacing: MagraSpace.xs) {
            ForEach(Array(figures.enumerated()), id: \.element.id) { index, figure in
                if index > 0 {
                    Text(verbatim: "\u{00B7}").accessibilityHidden(true)
                }
                Text(figure.title == "Max speed" ? "Max \(figure.value)" : figure.value)
                    .accessibilityLabel(figure.title)
                    .accessibilityValue(figure.spoken)
            }
        }
        .fixedSize()
    }
}

/// Under the navigation bar, only while there is something to say: why a saved copy shows, and the deletion's
/// progress. A glass surface over the map; empty, it takes no room.
struct DayNotices: View {
    let model: DayModel

    var body: some View {
        if model.phase == .ready, !model.dayIsGone, model.fromCache || model.refreshFailed || model.deletionBanner != nil {
            VStack(spacing: MagraSpace.xs) {
                if model.fromCache {
                    let cause = model.cacheCause ?? .unreachable
                    Label(model.partial ? cause.partialDayCaption : cause.dayCaption, systemImage: cause.symbolName)
                        .font(TrackexType.caption).foregroundStyle(MagraColor.text2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("day.cached")
                }
                if model.refreshFailed {
                    Label("Showing what was read before. The latest refresh failed.", systemImage: "exclamationmark.triangle")
                        .font(TrackexType.caption).foregroundStyle(MagraColor.text2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("day.refreshFailed")
                }
                if let banner = model.deletionBanner {
                    Text(banner)
                        .font(TrackexType.caption).foregroundStyle(MagraColor.danger)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, MagraSpace.m)
            .padding(.vertical, MagraSpace.s)
            .frame(maxWidth: .infinity)
            .trackexFloatingSurface(RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
            .environment(\.colorScheme, .dark)
            .accessibilityElement(children: .contain)
        }
    }
}

/// Clearance kept between the fitted route and the chrome.
private enum DayLayout {
    static let clearance: CGFloat = MagraSpace.m
}
