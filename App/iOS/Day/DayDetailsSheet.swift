import SwiftUI
import TrackexCore
import TrackexImport
import TrackexUI

/// Day details (`day.detailsSheet`, docs/design/mockups/day.html): a grouped system list in its own navigation
/// stack, with the system close button, titled with the date. The coverage line (a saved copy, only this phone's
/// points, a failed refresh), Export GPX, the four readings, "Speed over time" with its scrubber, readout and the
/// speed key, then Delete This Day in a group of its own (#303). Opened to export, the export group comes first;
/// opened to delete, the delete group does. The delete confirmation and the share sheet are presented from here,
/// because the day screen underneath cannot present while this sheet is up.
struct DayDetailsSheet: View {
    let model: DayModel
    let gpx: GPXExportJob
    /// Steps to the previous or next day from the sheet's bar, as the Day's own toolbar does under it.
    let step: (LocalDay) -> Void
    let done: () -> Void
    /// What the Settings chooser asked for, if that is where the day was opened from.
    var purpose: ChooseDayPurpose?
    @State private var scrubX: Double?
    @Environment(\.locale) private var locale

    var body: some View {
        NavigationStack {
            List {
                if let line = coverage.coverage {
                    Section {
                        Label(line, systemImage: coverage.notFresh ? "exclamationmark.triangle" : "info.circle")
                            .foregroundStyle(MagraColor.text2)
                            .accessibilityIdentifier("day.facts")
                    }
                }
                if purpose == .delete { deleteSection }
                exportSection
                Section {
                    DayFigureRows(stats: model.stats)
                } footer: {
                    // What the totals count when zones or deleted areas filter the line the map draws (#306).
                    if let note = coverage.figuresNote { Text(note).accessibilityIdentifier("day.figuresNote") }
                }
                chart
                if purpose != .delete { deleteSection }
            }
            // The sheet's own glass shows between the groups at the medium height.
            .scrollContentBackground(.hidden)
            .navigationTitle(coverage.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    DayStepButton(model: model, direction: -1, step: step, identifier: "day.details.previous")
                    DayStepButton(model: model, direction: 1, step: step, identifier: "day.details.next")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close, action: done)
                        .accessibilityIdentifier("day.detailsDone")
                }
            }
        }
        .accessibilityIdentifier("day.detailsSheet")
        // The sheet's glass lies over the dark map in both appearances, so its text and controls are dark-mode ones.
        .preferredColorScheme(.dark)
        .alert(
            coverage.deleteConfirmTitle,
            isPresented: Binding(get: { model.deletion == .confirming }, set: { _ in })
        ) {
            // Synchronous: the state leaves `.confirming` inside the tap, so the question never comes back
            // and the deletion cannot be lost between the alert closing and a task starting.
            Button("Delete", role: .destructive) { model.confirmDelete() }
            Button("Cancel", role: .cancel) { model.cancelDelete() }
        } message: {
            Text(coverage.deleteConfirmMessage)
        }
        .dayGPXExport(gpx, day: model.day, allowed: exportAllowed, rulesRevision: model.latestRulesRevision)
    }

    private var chart: some View {
        Section("Speed over time") {
            if let chart = model.chart {
                VStack(alignment: .leading, spacing: MagraSpace.s) {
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
                }
                .padding(.vertical, MagraSpace.xs)
                // The line carries the route's speed colours, which are set for the dark map, so the chart is the
                // same dark instrument in both appearances, like the key below it.
                .environment(\.colorScheme, .dark)
                .listRowBackground(Color.mapBackdrop)
            } else if model.phase == .loading {
                // Another date is being read: never the old chart, and not a claim that nothing was recorded.
                ProgressView("Reading this day")
            } else {
                Text("No speed was recorded for this day.")
                    .foregroundStyle(MagraColor.text2)
            }
        }
    }

    private var unitLabel: some View {
        Text(verbatim: DayFormat.speedUnit(locale: locale))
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

    private var coverage: DayCoverage { model.coverage }

    /// Share the points available here. Progress while the file is made; a second tap cannot start another.
    @ViewBuilder private var exportSection: some View {
        if exportAllowed, !model.points.isEmpty {
            Section {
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
                    if gpx.busy {
                        HStack(spacing: MagraSpace.s) {
                            ProgressView()
                            Text("Preparing GPX")
                        }
                    } else {
                        Label("Export GPX", systemImage: "square.and.arrow.up")
                    }
                }
                .disabled(gpx.busy)
                .accessibilityLabel(gpx.busy ? "Preparing the GPX file" : "Export this day as GPX")
                .accessibilityIdentifier("day.exportGPX")
            } footer: {
                if let note = coverage.exportNote { Text(note) }
            }
        }
    }

    /// Deletion takes the whole date, so it sits apart from export and says so, readable or not.
    private var deleteSection: some View {
        Section {
            Button(role: .destructive) { model.askToDelete() } label: {
                Label("Delete This Day", systemImage: "trash")
            }
            .disabled(!model.canDelete)
            .accessibilityIdentifier("day.delete")
        } footer: {
            VStack(alignment: .leading, spacing: MagraSpace.xs) {
                Text(coverage.deleteNote)
                if let banner = model.deletionBanner {
                    Text(banner).foregroundStyle(MagraColor.danger)
                }
            }
        }
    }
}
