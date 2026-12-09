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
            MagraEmptyState("No day selected", message: "Choose a day from Days or the map.", icon: .calendar)
                .padding(MagraSpace.screenPadding)
        }
    }
}

/// The day as a full map: the route fills the screen, one bar at the top carries Back, the day steps, the
/// date and the day's three readings, and a chart button opens Day details.
struct DayScreen: View {
    let environment: AppEnvironment
    @State private var current: LocalDay

    init(day: LocalDay, environment: AppEnvironment) {
        self.environment = environment
        _current = State(initialValue: day)
    }

    var body: some View {
        DayMapScreen(day: current, environment: environment, step: { current = $0 })
            .id(current)
    }
}

struct DayMapScreen: View {
    @State private var model: DayModel
    @State private var showDetails = false
    /// Settings > Choose a day opens the Day with its details once it has loaded.
    @State private var openedDetailsForChooser = false
    @State private var detailsDetent: PresentationDetent = .medium
    @State private var gpx = GPXExportJob()
    /// The bar's measured height and the screen's safe areas; the route is fitted clear of them.
    @State private var barHeight: CGFloat = DayLayout.estimatedBarHeight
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
        self.step = step
        _model = State(initialValue: DayModel(
            day: day, history: environment.history, deletions: environment.deletions,
            diagnostics: environment.diagnostics))
    }

    var body: some View {
        ZStack {
            Color.mapBackdrop.ignoresSafeArea()
            if model.phase == .ready, !model.dayIsGone {
                DayMapView(
                    day: model.day, lines: model.lines, clipCircles: model.clipCircles, chromeInsets: chromeInsets,
                    sheetHeight: showDetails ? settledSheetHeight : nil, animated: !reduceMotion)
                    .ignoresSafeArea()
                    .accessibilityLabel("Route of the day")
                    .accessibilityIdentifier("day.route")
            }
            switch model.phase {
            case .loading:
                MagraLoadingSwap(isLoading: true, height: 96) { EmptyView() }
                    .padding(.horizontal, MagraSpace.screenPadding)
            case let .failed(message):
                failedPanel(message)
            case .ready:
                if model.dayIsGone { deletedPanel }
            }
        }
        .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { safeArea = $0 }
        .overlay(alignment: .top) {
            DayBar(model: model, back: { dismiss() }, step: step)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { barHeight = $0 }
                .padding(.horizontal, TrackexLayout.mapEdgeInset)
                .padding(.top, TrackexLayout.mapChromeTop)
        }
        .overlay(alignment: .bottomTrailing) {
            if model.phase == .ready, !model.dayIsGone { detailsButton }
        }
        .overlay(alignment: .topLeading) { if DemoMode.isOnNow { SampleDataDayChip(barHeight: barHeight) } }
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showDetails, onDismiss: { settledSheetHeight = nil }, content: {
            DayDetailsSheet(model: model, gpx: gpx, done: { showDetails = false })
                .onGeometryChange(for: CGFloat.self) { $0.size.height + $0.safeAreaInsets.bottom } action: {
                    settleSheet($0)
                }
                .presentationDetents([.medium, .large], selection: $detailsDetent)
                .presentationDragIndicator(.visible)
                .presentationBackground(MagraColor.ground)
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        })
        // A day that could not be read (offline, never cached) has no details sheet: its "Delete this day"
        // asks here. While details is up the sheet asks instead, because this screen cannot present then.
        .alert(
            "Delete this day?",
            isPresented: Binding(get: { !showDetails && model.deletion == .confirming }, set: { _ in })
        ) {
            // Synchronous: the state leaves `.confirming` inside the tap, so the question never comes back
            // and the deletion cannot be lost between the alert closing and a task starting.
            Button("Delete", role: .destructive) { model.confirmDelete() }
            Button("Cancel", role: .cancel) { model.cancelDelete() }
        } message: {
            Text("Every point of this day is removed from this phone and from the hub.")
        }
        .task {
            await model.load()
            await model.loadNeighbours()
        }
        // A zone or deletion written while the day is open redraws it under the new rules.
        .task { await model.followRules() }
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
            top: safeArea.top + TrackexLayout.mapChromeTop + barHeight + DayLayout.clearance,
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

    /// The 44 pt chart button at the bottom trailing corner that opens Day details.
    private var detailsButton: some View {
        Button {
            detailsDetent = dynamicTypeSize.isAccessibilitySize ? .large : .medium
            showDetails = true
        } label: {
            Image(systemName: "chart.xyaxis.line")
                .font(MagraType.body)
                .foregroundStyle(MagraColor.text)
                .frame(width: TrackexLayout.floatingButton, height: TrackexLayout.floatingButton)
                .trackexFloatingSurface(Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .environment(\.colorScheme, .dark)
        .accessibilityLabel("Day details")
        .accessibilityIdentifier("day.details")
        .padding(TrackexLayout.mapEdgeInset)
    }

    /// A day that could not be read: the kit's error card with Try Again, and, offline and never cached, the
    /// day can still be deleted by its date.
    private func failedPanel(_ message: String) -> some View {
        VStack(spacing: MagraSpace.s) {
            MagraErrorState(
                model.cacheCause == .recoveryHeld ? "History is held" : "No day", message: message,
                retry: { Task { await model.load() } })
            if model.canDelete {
                Button { model.askToDelete() } label: {
                    Text("Delete this day").frame(maxWidth: .infinity, minHeight: MagraLayout.minimumTapTarget)
                }
                .buttonStyle(MagraSecondaryButtonStyle())
                .accessibilityIdentifier("day.delete.unread")
            }
        }
        .padding(.horizontal, MagraSpace.screenPadding)
    }

    private var deletedPanel: some View {
        MagraCard {
            VStack(alignment: .leading, spacing: MagraSpace.s) {
                Label("Day deleted from this phone", magra: .trash2).font(MagraType.cardTitle)
                if let banner = model.deletionBanner {
                    Text(banner)
                        .font(MagraType.body)
                        .foregroundStyle(model.deletion == .confirmed ? MagraColor.success : MagraColor.text2)
                        .accessibilityIdentifier("day.deletion.status")
                }
                Button(origin.backTitle) { dismiss() }
                    .buttonStyle(MagraPrimaryButtonStyle())
                    .padding(.top, MagraSpace.xs)
            }
        }
        .padding(.horizontal, MagraSpace.screenPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The day's one top surface (docs/design/DESIGN.md, "Day view"): Back, Previous day, the centred date and
/// Next day in a 44 pt row, then the three readings in one centred caption line (`day.summary`), and the
/// saved-copy cause under them. At accessibility sizes, or where it does not fit, the date comes first, the
/// three buttons share the next row and the readings wrap between whole readings.
struct DayBar: View {
    let model: DayModel
    let back: () -> Void
    let step: (LocalDay) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.locale) private var locale
    @Environment(\.dayOrigin) private var origin

    var body: some View {
        VStack(spacing: 0) {
            if dynamicTypeSize.isAccessibilitySize {
                stackedNavigation
            } else {
                ViewThatFits(in: .horizontal) {
                    oneRowNavigation
                    stackedNavigation
                }
            }
            if model.phase == .ready, !model.dayIsGone {
                summary
                    .padding(.top, MagraSpace.xs)
                    .padding(.horizontal, MagraSpace.s)
                if model.fromCache {
                    let cause = model.cacheCause ?? .unreachable
                    Label(model.partial ? cause.partialDayCaption : cause.dayCaption, systemImage: cause.symbolName)
                        .font(TrackexType.caption).foregroundStyle(MagraColor.text2)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, MagraSpace.xs)
                        .accessibilityIdentifier("day.cached")
                }
                if let banner = model.deletionBanner {
                    Text(banner)
                        .font(TrackexType.caption).foregroundStyle(MagraColor.danger)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, MagraSpace.xs)
                }
            }
        }
        .padding(.bottom, MagraSpace.s)
        .frame(maxWidth: .infinity)
        .trackexFloatingSurface(RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
    }

    private var oneRowNavigation: some View {
        HStack(spacing: 0) {
            backButton
            Spacer(minLength: 0)
            stepButton(-1)
            date.fixedSize()
            stepButton(1)
            Spacer(minLength: 0)
            // The date is centred on the bar: the same width as Back, at the trailing edge.
            Color.clear.frame(width: MagraLayout.minimumTapTarget, height: MagraLayout.minimumTapTarget)
                .accessibilityHidden(true)
        }
    }

    private var stackedNavigation: some View {
        VStack(spacing: 0) {
            date
                .frame(maxWidth: .infinity)
                .padding(.horizontal, MagraSpace.m)
                .padding(.top, MagraSpace.s)
            HStack(spacing: 0) {
                backButton
                Spacer(minLength: MagraSpace.s)
                stepButton(-1)
                stepButton(1)
            }
        }
    }

    private var date: some View {
        Text(TrackexDateText.dayTitle(model.day))
            .font(TrackexType.mapPill)
            .foregroundStyle(MagraColor.text)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)  // wraps at large text sizes, never truncates
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("day.pill")
    }

    private var backButton: some View {
        Button(action: back) {
            Image(systemName: "arrow.left")
                .font(MagraType.bodyEmphasized)
                .foregroundStyle(MagraColor.text)
                .frame(width: MagraLayout.minimumTapTarget, height: MagraLayout.minimumTapTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(origin.backTitle)  // Map, Days or the Settings date chooser
        .accessibilityIdentifier("day.back")
    }

    private func stepButton(_ direction: Int) -> some View {
        let target = direction < 0 ? model.previousDay : model.nextDay
        return Button {
            if let target { step(target) }
        } label: {
            Image(systemName: direction < 0 ? "chevron.left" : "chevron.right")
                .font(TrackexType.caption)
                .foregroundStyle(target == nil ? MagraColor.text3 : MagraColor.text)
                .frame(width: MagraLayout.minimumTapTarget, height: MagraLayout.minimumTapTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(target == nil)
        .accessibilityLabel(direction < 0 ? "Previous day" : "Next day")
        .accessibilityIdentifier(direction < 0 ? "day.previous" : "day.next")
    }

    /// "42.7 km · 1 h 15 min · Max 118 km/h" on one line where it fits, else one complete reading per line.
    /// VoiceOver reads each reading on its own with its full units.
    private var summary: some View {
        let figures = DayFigure.all(model.stats, includeMean: false, locale: locale)
        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                summaryColumn(figures)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: MagraSpace.xs) {
                        ForEach(Array(figures.enumerated()), id: \.element.id) { index, figure in
                            if index > 0 {
                                Text(verbatim: "\u{00B7}").accessibilityHidden(true)
                            }
                            reading(figure)
                        }
                    }
                    .fixedSize()
                    summaryColumn(figures)
                }
            }
        }
        .font(TrackexType.caption)
        .foregroundStyle(MagraColor.text2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("day.summary")
    }

    private func summaryColumn(_ figures: [DayFigure]) -> some View {
        VStack(spacing: 2) {
            ForEach(figures) { reading($0).fixedSize(horizontal: false, vertical: true) }
        }
        .multilineTextAlignment(.center)
    }

    private func reading(_ figure: DayFigure) -> some View {
        Text(figure.title == "Max speed" ? "Max \(figure.value)" : figure.value)
            .accessibilityLabel(figure.title)
            .accessibilityValue(figure.spoken)
    }
}

/// Clearance kept between the fitted route and the chrome.
private enum DayLayout {
    static let clearance: CGFloat = MagraSpace.m
    /// The bar's height before it is measured.
    static let estimatedBarHeight: CGFloat = 72
}
