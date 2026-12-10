import SwiftUI
import TrackexCore
import TrackexImport
import TrackexUI

/// Day details (`day.detailsSheet`, docs/design/mockups/day.html): one scrolling column with the facts
/// card, the four readings as metric tiles, "Speed over time" in a card with its scrubber, readout and
/// Slow/Fast ramp, then Export GPX (the one primary action) and Delete this day.
/// The delete confirmation and the share sheet are presented from here, because
/// the day screen underneath cannot present while this sheet is up.
struct DayDetailsSheet: View {
    let model: DayModel
    let gpx: GPXExportJob
    let done: () -> Void
    @State private var scrubX: Double?
    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MagraSpace.sectionSpacing) {
                header
                if model.fromCache { facts }
                DayFigureGrid(stats: model.stats)
                chart
                actions
                if let banner = model.deletionBanner {
                    Text(banner)
                        .font(MagraType.caption)
                        .foregroundStyle(MagraColor.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, MagraSpace.screenPadding)
            .padding(.bottom, MagraSpace.sheetBottomPadding)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(MagraColor.ground)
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
        .dayGPXExport(gpx, day: model.day, allowed: exportAllowed, rulesRevision: model.latestRulesRevision)
    }

    private var header: some View {
        HStack {
            Text("Day details")
                .font(MagraType.cardTitle)
                .foregroundStyle(MagraColor.text)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: MagraSpace.s)
            Button("Done", action: done)
                .font(MagraType.bodyEmphasized)
                .buttonStyle(MagraLinkButtonStyle())
                .trackexMinimumTapTarget()
                .accessibilityIdentifier("day.detailsDone")
        }
        .padding(.top, MagraSpace.s)
    }

    /// The facts card, only for a saved copy: the date is already on the bar above (N6).
    private var facts: some View {
        MagraCard(padding: 0) {
            factRow("Data", "Saved copy")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("day.facts")
    }

    private func factRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: MagraSpace.m) {
            Text(label).font(MagraType.body).foregroundStyle(MagraColor.text2)
            Spacer(minLength: MagraSpace.s)
            Text(value).font(MagraType.bodyEmphasized).foregroundStyle(MagraColor.text)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, MagraSpace.m)
        .padding(.horizontal, MagraSpace.cardPadding)
        .frame(minHeight: MagraLayout.rowMinHeight)
        .accessibilityElement(children: .combine)
    }

    private var chart: some View {
        MagraCard {
            VStack(alignment: .leading, spacing: MagraSpace.s) {
                Text("Speed over time").font(MagraType.cardTitle).foregroundStyle(MagraColor.text)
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
                    .font(TrackexType.stripLabel).foregroundStyle(MagraColor.text2)
                    TrackexSeriesCanvas(model: chart, height: 140, scrubX: $scrubX)
                    // The map's five-band key: the strip with its edge speeds, then each band and the amber line.
                    SpeedBandKeyWell()
                } else {
                    Text("No speed was recorded for this day.")
                        .font(MagraType.body).foregroundStyle(MagraColor.text2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // The line carries the route's speed colours, which are set for the dark map, so the chart card is the
        // same dark instrument in both appearances, like the key below it.
        .environment(\.colorScheme, model.chart == nil ? colorScheme : .dark)
    }

    private var unitLabel: some View {
        Text(verbatim: "Speed, " + DayFormat.speedUnit(locale: locale))
    }

    private func readout(_ chart: TrackexSeriesCanvas.Model) -> some View {
        // N6: the reading shows while a finger is on the chart; at rest the line keeps its height free of help text.
        let reading = scrubX.flatMap { chart.readout?($0) }
        return Text(reading ?? " ")
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityHidden(true)
    }

    /// No GPX of the sample ever leaves the phone (item 12G), so it can never be imported as real history.
    private var exportAllowed: Bool { model.canExport && !DemoMode.isOnNow }

    private var actions: some View {
        VStack(spacing: MagraSpace.s) {
            if exportAllowed, !model.points.isEmpty {
                Button {
                    gpx.start(
                        day: model.day, points: model.points,
                        rules: { [model] in
                            let rules = try await model.currentClipRules()
                            return GPXExportRules(
                                clipCircles: rules.circles, purgedAreas: rules.purgedAreas, revision: rules.revision)
                        },
                        revisionNow: { [model] in model.rulesRevisionNow() },
                        allowed: { [model] in model.canExport && !DemoMode.isOnNow })
                } label: {
                    Label("Export GPX", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(TrackexPrimaryButtonStyle())
                .accessibilityLabel("Export this day as GPX")
                .accessibilityIdentifier("day.exportGPX")
            }
            Button { model.askToDelete() } label: {
                Label("Delete This Day", systemImage: "trash")
                    .frame(maxWidth: .infinity, minHeight: MagraLayout.minimumTapTarget)
            }
            .buttonStyle(MagraSecondaryButtonStyle())
            .disabled(!model.canDelete)
            .accessibilityIdentifier("day.delete")
        }
    }
}
