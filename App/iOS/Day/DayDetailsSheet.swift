import SwiftUI
import TrackexCore
import TrackexImport
import TrackexUI

/// Day details (`day.detailsSheet`, docs/design/mockups/day.html): one scrolling column with the four
/// readings, "Speed over time" with its scrubber, readout and Slow/Fast ramp, then Export GPX and Delete this
/// day as separate 44 pt rows. The delete confirmation and the share sheet are presented from here, because
/// the day screen underneath cannot present while this sheet is up.
struct DayDetailsSheet: View {
    let model: DayModel
    let gpx: GPXExportJob
    let done: () -> Void
    @State private var scrubX: Double?
    @Environment(\.locale) private var locale

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TTSpace.m) {
                header
                DayFigureGrid(stats: model.stats)
                chart
                actions
                if let banner = model.deletionBanner {
                    Text(banner)
                        .font(TTType.caption)
                        .foregroundStyle(Color.statusError)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, TTSpace.l)
            .padding(.bottom, TTSpace.sheetBottomPadding)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(Color.surfaceBase)
        .accessibilityIdentifier("day.detailsSheet")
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
        .dayGPXExport(gpx, day: model.day, allowed: exportAllowed)
    }

    private var header: some View {
        HStack {
            Text("Day details")
                .font(TTType.cardTitle)
                .foregroundStyle(Color.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: TTSpace.s)
            Button("Done", action: done)
                .font(TTType.bodyEmphasized)
                .foregroundStyle(Color.trackexAccent)
                .ttMinimumTapTarget()
                .accessibilityIdentifier("day.detailsDone")
        }
        .padding(.top, TTSpace.s)
    }

    private var chart: some View {
        VStack(alignment: .leading, spacing: TTSpace.s) {
            Text("Speed over time").font(TTType.cardTitle).foregroundStyle(Color.textPrimary)
            if let chart = model.chart {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        unitLabel
                        Spacer()
                        readout(chart)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        unitLabel
                        readout(chart)
                    }
                }
                .font(TTType.stripLabel).foregroundStyle(Color.textSecondary)
                TTSeriesCanvas(model: chart, height: 140, scrubX: $scrubX)
                HStack(spacing: TTSpace.s) {
                    Text("Slow")
                    LinearGradient(
                        colors: [.speedRamp0, .speedRamp1, .speedRamp2, .speedRamp3, .speedRamp4],
                        startPoint: .leading, endPoint: .trailing)
                        .frame(height: 4).clipShape(Capsule())
                    Text("Fast")
                }
                .font(TTType.stripLabel).foregroundStyle(Color.textTertiary)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Speed colours, slow to fast")
            } else {
                Text("No speed was recorded for this day.")
                    .font(TTType.bodyText).foregroundStyle(Color.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(stableFill: true)
    }

    private var unitLabel: some View {
        Text(verbatim: "Speed, " + DayFormat.speedUnit(locale: locale))
    }

    private func readout(_ chart: TTSeriesCanvas.Model) -> some View {
        Text(scrubX.flatMap { chart.readout?($0) } ?? "Drag across the chart to read it")
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityHidden(true)
    }

    /// No GPX of the sample ever leaves the phone (item 12G), so it can never be imported as real history.
    private var exportAllowed: Bool { model.canExport && !DemoMode.isOnNow }

    private var actions: some View {
        VStack(spacing: 0) {
            if exportAllowed, !model.points.isEmpty {
                actionRow("Export GPX", systemImage: "square.and.arrow.up") {
                    gpx.start(
                        day: model.day, points: model.points, clipCircles: model.clipCircles,
                        purgedAreas: model.purgedAreas, allowed: { [model] in model.canExport && !DemoMode.isOnNow })
                }
                .accessibilityLabel("Export this day as GPX")
                .accessibilityIdentifier("day.exportGPX")
                Rectangle().fill(Color.hairline).frame(height: 0.5).padding(.leading, TTSpace.m)
            }
            actionRow("Delete this day", systemImage: "trash") { model.askToDelete() }
                .disabled(!model.canDelete)
                .accessibilityIdentifier("day.delete")
        }
        .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
    }

    private func actionRow(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label {
                Text(title).font(TTType.rowTitle).foregroundStyle(Color.textPrimary)
            } icon: {
                Image(systemName: systemImage).foregroundStyle(Color.textPrimary)
            }
            .frame(maxWidth: .infinity, minHeight: TTLayout.minimumTapTarget, alignment: .leading)
            .padding(.horizontal, TTSpace.m)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
