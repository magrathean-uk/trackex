import SwiftUI
import TrackexUI

/// "Speed over time" in Day details: the chart with its scrubber, readout and speed key. It holds the scrub position
/// itself, so a moving finger draws this group again and not the whole sheet, and tells the model the moment read, which
/// marks the place on the Day map above the sheet.
struct DaySpeedChart: View {
    let model: DayModel
    @State private var scrubX: Double?
    @Environment(\.locale) private var locale

    var body: some View {
        Section("Speed over time") {
            if model.readings == .reading {
                // Another date, or the same one under new rules, is being read: never the old chart, and not a claim
                // that nothing was recorded.
                ProgressView("Reading this day")
            } else if let chart = model.chart {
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
                .onChange(of: scrubX) { _, hours in model.scrub(to: hours) }
                // The sheet can close, or the row scroll away, with the finger still down.
                .onDisappear { model.scrub(to: nil) }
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
}
