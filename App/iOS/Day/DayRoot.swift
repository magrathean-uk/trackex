import SwiftUI
import TrackexCore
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
    @Environment(\.dismiss) private var dismiss
    let step: (LocalDay) -> Void

    init(day: LocalDay, environment: AppEnvironment, step: @escaping (LocalDay) -> Void) {
        self.step = step
        _model = State(initialValue: DayModel(day: day, history: environment.history, deletions: environment.deletions))
    }

    var body: some View {
        ZStack {
            Color.mapBackdrop.ignoresSafeArea()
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
                }
            case .ready:
                if model.dayIsGone {
                    deletedPanel
                } else {
                    DayRouteView(day: model.day, lines: model.lines, clipCircles: model.clipCircles)
                        .padding(.bottom, expanded ? DayLayout.expandedClearance : DayLayout.collapsedClearance)
                        .ignoresSafeArea()
                        .accessibilityIdentifier("day.route")
                }
            }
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
            Button("Delete", role: .destructive) { Task { await model.confirmDelete() } }
            Button("Cancel", role: .cancel) { model.cancelDelete() }
        } message: {
            Text("Every point of this day is removed from this phone and from the hub.")
        }
        .task {
            await model.load()
            await model.loadNeighbours()
        }
        .onChange(of: model.deletion) { _, state in
            if state == .confirmed { dismiss() }
        }
    }

    private var topChrome: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left").frame(width: TTLayout.floatingButton, height: TTLayout.floatingButton)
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
    }

    private var pill: some View {
        HStack(spacing: TTSpace.s) {
            stepButton("chevron.left", label: "Previous day", target: model.previousDay, id: "day.previous")
            Text(model.day.description).font(TTType.mapPill)
            stepButton("chevron.right", label: "Next day", target: model.nextDay, id: "day.next")
        }
        .padding(.horizontal, TTSpace.s)
        .frame(height: TTLayout.pillHeight)
        .ttFloatingSurface(in: Capsule())
        .accessibilityIdentifier("day.pill")
    }

    private func stepButton(_ symbol: String, label: String, target: LocalDay?, id: String) -> some View {
        Button {
            if let target { step(target) }
        } label: {
            Image(systemName: symbol).frame(width: TTLayout.minimumTapTarget, height: TTLayout.pillHeight)
        }
        .disabled(target == nil)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    // MARK: Strip

    private var strip: some View {
        VStack(spacing: TTSpace.m) {
            handle
            if expanded { expandedBody }
        }
        .padding(.horizontal, TTSpace.screenPadding)
        .padding(.top, TTSpace.s)
        .padding(.bottom, TTSpace.sheetBottomPadding)
        .frame(maxWidth: .infinity)
        .ttFloatingSurface(in: UnevenRoundedRectangle(topLeadingRadius: TTRadius.floating, topTrailingRadius: TTRadius.floating))
        .ignoresSafeArea(edges: .bottom)
        .accessibilityElement(children: .contain)
    }

    /// Grabber, notices and figures: the only part that expands or collapses the strip.
    private var handle: some View {
        VStack(spacing: TTSpace.m) {
            Capsule().fill(Color.textTertiary).frame(width: 36, height: 5)
            if model.fromCache {
                Label("Saved copy, hub unreachable", systemImage: "wifi.slash")
                    .font(TTType.caption).foregroundStyle(Color.textSecondary)
                    .accessibilityIdentifier("day.cached")
            }
            if let banner = model.deletionBanner {
                Text(banner).font(TTType.caption).foregroundStyle(Color.statusError)
            }
            HStack {
                figure("Distance", DayFormat.distance(model.stats.distanceMetres))
                figure("Duration", DayFormat.duration(model.stats.durationSeconds))
                figure("Max speed", DayFormat.speed(model.stats.maxSpeed))
                if expanded { figure("Mean speed", DayFormat.speed(model.stats.meanSpeed)) }
            }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(TTMotion.swapCurve) { expanded.toggle() } }
        .gesture(DragGesture(minimumDistance: 12).onEnded { drag in
            withAnimation(TTMotion.swapCurve) { expanded = drag.translation.height < 0 }
        })
        .accessibilityIdentifier("day.strip")
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(expanded ? "Collapse day details" : "Expand day details")
    }

    private var expandedBody: some View {
        VStack(alignment: .leading, spacing: TTSpace.m) {
            VStack(alignment: .leading, spacing: TTSpace.s) {
                Text("Speed over time").font(TTType.cardTitle)
                if let chart = model.chart {
                    TTSeriesCanvas(model: chart, height: 140)
                    HStack(spacing: TTSpace.s) {
                        Text("Slow")
                        LinearGradient(
                            colors: [.speedRamp0, .speedRamp1, .speedRamp2, .speedRamp3, .speedRamp4],
                            startPoint: .leading, endPoint: .trailing)
                            .frame(height: 4).clipShape(Capsule())
                        Text("Fast")
                    }
                    .font(TTType.stripLabel).foregroundStyle(Color.textTertiary)
                } else {
                    Text("No speed was recorded for this day.")
                        .font(TTType.bodyText).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard(stableFill: true)
            Button(role: .destructive) { model.askToDelete() } label: {
                Label("Delete this day", systemImage: "trash")
                    .font(TTType.bodyEmphasized)
                    .frame(maxWidth: .infinity, minHeight: TTLayout.buttonHeight)
            }
            .foregroundStyle(Color.statusError)
            .background(TTUI.secondaryFill, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
            .accessibilityIdentifier("day.delete")
        }
    }

    private func figure(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: TTSpace.xs) {
            Text(title).font(TTType.caption).foregroundStyle(Color.textSecondary)
            Text(value).font(expanded ? TTType.metricValue : TTType.metricSecondaryValue)
                .minimumScaleFactor(0.7).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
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

/// The day's route, drawn by `GlowRenderCore` with every clip circle cut out.
struct DayRouteView: View {
    let day: LocalDay
    let lines: [TrackLine]
    let clipCircles: [ZoneCircle]
    private let renderer = GlowRenderCore()

    var body: some View {
        Canvas { context, size in
            let coordinates = lines.flatMap(\.coordinates)
            guard let projection = DayRouteProjection(fitting: coordinates, in: size) else { return }
            context.withCGContext { cg in
                renderer.draw(
                    [DayTrack(date: day, lines: lines)],
                    in: cg, projection: projection, clipCircles: clipCircles,
                    style: GlowStyle(lineWidth: TTRoute.dayLineWidth, baseAlpha: TTRoute.dayBaseAlpha, colourBySpeed: true))
            }
        }
        .accessibilityLabel("Route of the day")
    }
}

/// Space the floating strip takes at the bottom, so the route is fitted above it.
private enum DayLayout {
    static let collapsedClearance: CGFloat = 150
    static let expandedClearance: CGFloat = 420
}

private extension View {
    /// The one sanctioned material behind floating map chrome.
    func ttFloatingSurface<S: Shape>(in shape: S) -> some View {
        background(TTUI.barSurface, in: shape).overlay { shape.stroke(TTUI.hairline, lineWidth: 0.5) }
    }
}
