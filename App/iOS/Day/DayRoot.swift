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

struct DayScreen: View {
    @State private var model: DayModel
    @Environment(\.dismiss) private var dismiss

    init(day: LocalDay, environment: AppEnvironment) {
        _model = State(initialValue: DayModel(day: day, history: environment.history, deletions: environment.deletions))
    }

    var body: some View {
        Group {
            if model.dayIsGone {
                deletedPanel
            } else {
                switch model.phase {
                case .loading:
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                case let .failed(message):
                    ContentUnavailableView {
                        Label("No day", systemImage: "calendar.badge.exclamationmark")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("Try again") { Task { await model.load() } }
                    }
                case .ready:
                    content
                }
            }
        }
        .navigationTitle(model.day.description)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.phase == .ready, !model.dayIsGone {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Delete this day", systemImage: "trash", role: .destructive) { model.askToDelete() }
                        .accessibilityIdentifier("day.delete")
                }
            }
        }
        .alert(
            "Delete this day?",
            isPresented: Binding(get: { model.deletion == .confirming }, set: { _ in })
        ) {
            Button("Delete", role: .destructive) { Task { await model.confirmDelete() } }
            Button("Cancel", role: .cancel) { model.cancelDelete() }
        } message: {
            Text("Every point of this day is removed from this phone and from the hub.")
        }
        .task { await model.load() }
        .onChange(of: model.deletion) { _, state in
            if state == .confirmed { dismiss() }
        }
    }

    private var content: some View {
        ScrollView {
            VStack(spacing: TTSpace.sectionSpacing) {
                if model.fromCache {
                    Text("Hub unreachable. Showing the saved day.")
                        .font(TTType.caption)
                        .foregroundStyle(.secondary)
                }
                if let banner = model.deletionBanner, !model.dayIsGone {
                    Text(banner).font(TTType.caption).foregroundStyle(Color.statusError)
                }
                DayRouteView(day: model.day, lines: model.lines, clipCircles: model.clipCircles)
                    .frame(height: 260)
                    .glassCard(padding: 0)
                    .accessibilityIdentifier("day.route")
                figures
                speedCard
            }
            .padding(TTSpace.screenPadding)
        }
        .background(TTUI.groupedBackground)
    }

    private var figures: some View {
        Grid(horizontalSpacing: TTSpace.m, verticalSpacing: TTSpace.m) {
            GridRow {
                figure("Distance", DayFormat.distance(model.stats.distanceMetres))
                figure("Duration", DayFormat.duration(model.stats.durationSeconds))
            }
            GridRow {
                figure("Max speed", DayFormat.speed(model.stats.maxSpeed))
                figure("Mean speed", DayFormat.speed(model.stats.meanSpeed))
            }
        }
    }

    private func figure(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: TTSpace.xs) {
            Text(title).font(TTType.label).foregroundStyle(.secondary)
            Text(value).font(TTType.metricValue)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard()
        .accessibilityElement(children: .combine)
    }

    private var speedCard: some View {
        VStack(alignment: .leading, spacing: TTSpace.s) {
            Text("Speed over time").font(TTType.cardTitle)
            if let chart = model.chart {
                TTSeriesCanvas(model: chart, height: 180)
                Text("Hours since the first point, speed in km/h")
                    .font(TTType.footnote).foregroundStyle(.secondary)
            } else {
                Text("No speed was recorded for this day.")
                    .font(TTType.bodyText).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard()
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
        .background(TTUI.groupedBackground)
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
