import SwiftUI
import TrackexCore
import TrackexImport
import TrackexUI

/// The expanded day strip: the speed chart with its scrubber and legend, delete-this-day and the GPX export.
struct DayExpandedBody: View {
    let model: DayModel
    @Binding var scrubX: Double?
    let gpx: GPXExportJob

    var body: some View {
        VStack(alignment: .leading, spacing: TTSpace.m) {
            VStack(alignment: .leading, spacing: TTSpace.s) {
                Text("Speed over time").font(TTType.cardTitle)
                if let chart = model.chart {
                    HStack {
                        Text(verbatim: "Speed, " + DayFormat.speedUnit())
                        Spacer()
                        Text(scrubX.flatMap { chart.readout?($0) } ?? "Drag across the chart to read it")
                            .lineLimit(1)
                            .accessibilityHidden(true)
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
                } else {
                    Text("No speed was recorded for this day.")
                        .font(TTType.bodyText).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard(stableFill: true)
            HStack(spacing: TTSpace.s) {
                Button(role: .destructive) { model.askToDelete() } label: {
                    Label("Delete this day", systemImage: "trash")
                        .font(TTType.bodyEmphasized)
                        .frame(maxWidth: .infinity, minHeight: TTLayout.buttonHeight)
                }
                .foregroundStyle(Color.statusError)
                .background(TTUI.secondaryFill, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
                .disabled(model.deletion == .running)
                .accessibilityIdentifier("day.delete")
                if model.canExport, !model.points.isEmpty {
                    Button {
                        gpx.start(
                            day: model.day, points: model.points, clipCircles: model.clipCircles,
                            allowed: { [model] in model.canExport })
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(TTType.bodyEmphasized)
                            .foregroundStyle(Color.textPrimary)
                            .frame(width: TTLayout.buttonHeight, height: TTLayout.buttonHeight)
                    }
                    .background(TTUI.secondaryFill, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
                    .accessibilityLabel("Export this day as GPX")
                    .accessibilityIdentifier("day.exportGPX")
                }
            }
        }
    }
}
