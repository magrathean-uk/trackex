import SwiftUI
import TrackexCore
import TrackexImport
import TrackexUI

/// The day screen the map pushes for a tapped route. It reads the day the map set in the
/// environment and shows its route, figures and speed chart, with delete-this-day.
struct DayRoot: View {
    let environment: AppEnvironment
    @Environment(\.openedDay) private var openedDay

    var body: some View {
        if let day = openedDay {
            DayScreen(day: day, environment: environment).id(day)
        } else {
            ContentUnavailableView("No day selected", systemImage: "calendar")
        }
    }
}

/// The day as a full map: the route fills the screen, a pill steps between days with history,
/// and a floating strip holds the figures and expands to the speed chart and delete.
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
    @State private var expanded = false
    @State private var scrubX: Double?
    @State private var gpx = GPXExportJob()
    /// The strip's measured height once it has settled; the map's bottom clearance follows it.
    @State private var settledStripHeight = DayLayout.collapsedStripHeight
    @State private var settleTask: Task<Void, Never>?
    @State private var handleHeight: CGFloat = 0
    @State private var screenHeight: CGFloat = 0
    @Environment(\.dismiss) private var dismiss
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
                DayMapView(day: model.day, lines: model.lines, clipCircles: model.clipCircles, chromeInsets: chromeInsets)
                    .ignoresSafeArea()
                    .accessibilityLabel("Route of the day")
                    .accessibilityIdentifier("day.route")
            }
            switch model.phase {
            case .loading:
                ProgressView()
            case let .failed(message):
                ContentUnavailableView {
                    Label("No day", systemImage: "calendar.badge.exclamationmark")
                } description: {
                    Text(message)
                } actions: {
                    Button("Try again") { Task { await model.load() } }
                    // Offline and never cached: the day can still be deleted by its date.
                    if model.canDelete {
                        Button("Delete this day", role: .destructive) { model.askToDelete() }
                            .accessibilityIdentifier("day.delete.unread")
                    }
                }
            case .ready:
                if model.dayIsGone { deletedPanel }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height + $0.safeAreaInsets.top + $0.safeAreaInsets.bottom } action: {
            screenHeight = $0
        }
        .overlay(alignment: .top) { topChrome }
        .overlay(alignment: .bottom) {
            if model.phase == .ready, !model.dayIsGone { strip }
        }
        .toolbar(.hidden, for: .navigationBar)
        .alert(
            "Delete this day?",
            isPresented: Binding(get: { model.deletion == .confirming }, set: { _ in })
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
        .dayGPXExport(gpx, day: model.day, allowed: model.canExport)
        .onChange(of: model.deletion) { _, state in
            if state == .confirmed { dismiss() }
        }
    }

    /// The map's fitting insets: below the top chrome and above the strip at its measured size.
    private var chromeInsets: UIEdgeInsets {
        UIEdgeInsets(
            top: DayLayout.topClearance, left: DayLayout.sideClearance,
            bottom: DayStripLayout.clearance(stripHeight: settledStripHeight), right: DayLayout.sideClearance)
    }

    /// Records the strip's height after it stops changing, so the map is not refitted on every frame
    /// of the expand animation.
    private func settleStrip(_ height: CGFloat) {
        settleTask?.cancel()
        settleTask = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            settledStripHeight = height
        }
    }

    private var topChrome: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .foregroundStyle(Color.textPrimary)
                    .frame(width: TTLayout.floatingButton, height: TTLayout.floatingButton)
            }
            .ttFloatingSurface(in: Circle())
            .accessibilityLabel("Back to map")
            .accessibilityIdentifier("day.back")
            Spacer()
            pill
            Spacer()
            Color.clear.frame(width: TTLayout.floatingButton, height: TTLayout.floatingButton)
        }
        .padding(.horizontal, TTLayout.mapEdgeInset)
        .padding(.top, TTLayout.mapChromeTop)
    }

    private var pill: some View {
        HStack(spacing: TTSpace.s) {
            stepButton("chevron.left", label: "Previous day", target: model.previousDay, id: "day.previous")
            Text(TTDateText.dayTitle(model.day))
                .font(TTType.mapPill)
                .fixedSize(horizontal: false, vertical: true)  // wraps at large text sizes, never truncates
            stepButton("chevron.right", label: "Next day", target: model.nextDay, id: "day.next")
        }
        .padding(.horizontal, TTSpace.s)
        .frame(minHeight: TTLayout.pillHeight)  // grows with the date at large text sizes
        .ttFloatingSurface(in: Capsule())
        .accessibilityIdentifier("day.pill")
    }

    /// The chevron's layout width (as on the map's pill); its tap area is wider.
    private static let stepWidth: CGFloat = 32

    private func stepButton(_ symbol: String, label: String, target: LocalDay?, id: String) -> some View {
        Button {
            if let target { step(target) }
        } label: {
            Image(systemName: symbol)
                .foregroundStyle(target == nil ? Color.textTertiary : Color.textPrimary)
                .frame(width: Self.stepWidth)
                .frame(minHeight: TTLayout.pillHeight)
                // The tap area is the 44 pt minimum but overflows the layout, so the pill hugs its title.
                .contentShape(Rectangle().inset(by: (Self.stepWidth - TTLayout.minimumTapTarget) / 2))
        }
        .disabled(target == nil)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    // MARK: Strip

    private var strip: some View {
        VStack(spacing: TTSpace.m) {
            handle
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { handleHeight = $0 }
            if expanded { scrollingBody }
        }
        .padding(.horizontal, TTSpace.screenPadding)
        .padding(.top, TTSpace.s)
        .padding(.bottom, TTSpace.l)
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { settleStrip($0) }
        .ttFloatingSurface(in: RoundedRectangle(cornerRadius: TTRadius.floating, style: .continuous))
        .padding(.horizontal, TTLayout.dayStripSideInset)
        .padding(.bottom, TTLayout.dayStripBottomInset)
        .ignoresSafeArea(edges: .bottom)
        .accessibilityElement(children: .contain)
    }

    /// Grabber, notices and figures: the only part that expands or collapses the strip.
    private var handle: some View {
        VStack(spacing: TTSpace.m) {
            Capsule().fill(Color.textTertiary).frame(width: 36, height: 5)
                .accessibilityElement()
                .accessibilityLabel(expanded ? "Collapse day details" : "Expand day details")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { toggleExpanded() }
            if model.fromCache {
                let cause = model.cacheCause ?? .unreachable
                Label(cause.dayCaption, systemImage: cause.symbolName)
                    .font(TTType.caption).foregroundStyle(Color.textSecondary)
                    .accessibilityIdentifier("day.cached")
            }
            if let banner = model.deletionBanner {
                Text(banner).font(TTType.caption).foregroundStyle(Color.statusError)
            }
            DayFigureGrid(stats: model.stats, expanded: expanded)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { toggleExpanded() }
        .gesture(DragGesture(minimumDistance: 12).onEnded { drag in
            withAnimation(TTMotion.swapCurve) { expanded = drag.translation.height < 0 }
        })
        // The figures stay separate VoiceOver elements; only the grabber is the expand button.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("day.strip")
    }

    private func toggleExpanded() {
        withAnimation(TTMotion.swapCurve) { expanded.toggle() }
    }

    /// The expanded body at its natural height, or scrolling inside what the screen leaves for it.
    private var scrollingBody: some View {
        ViewThatFits(in: .vertical) {
            DayExpandedBody(model: model, scrubX: $scrubX, gpx: gpx)
            ScrollView { DayExpandedBody(model: model, scrubX: $scrubX, gpx: gpx) }
                .scrollBounceBehavior(.basedOnSize)
                .accessibilityIdentifier("day.stripScroll")
        }
        .frame(maxHeight: DayStripLayout.maxBodyHeight(
            screenHeight: screenHeight, handleHeight: handleHeight, topClearance: DayLayout.topClearance))
    }

    private var deletedPanel: some View {
        VStack(spacing: TTSpace.l) {
            Image(systemName: "trash").font(TTType.heroSymbol).foregroundStyle(.secondary)
            Text("Day deleted from this phone").font(TTType.cardTitle)
            if let banner = model.deletionBanner {
                Text(banner)
                    .font(TTType.bodyText)
                    .foregroundStyle(model.deletion == .confirmed ? Color.statusOK : .secondary)
                    .accessibilityIdentifier("day.deletion.status")
            }
            Button("Back to map") { dismiss() }.buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Space the floating chrome takes, measured from the screen edges, so the route is fitted clear of it.
private enum DayLayout {
    static let topClearance: CGFloat = 120
    static let sideClearance: CGFloat = 32
    /// The collapsed strip's height before it is measured.
    static let collapsedStripHeight: CGFloat = 120
}

private extension View {
    /// The one sanctioned material behind floating map chrome.
    func ttFloatingSurface<S: Shape>(in shape: S) -> some View {
        background(TTUI.barSurface, in: shape).overlay { shape.stroke(TTUI.hairline, lineWidth: 0.5) }
    }
}
