import SwiftUI
import TrackexCore
import TrackexUI
import TrackexWatchSync

/// The four read-only readings on one raised surface (`status.metrics`): Waiting, Not sent, Deletions and
/// Last upload. One row of four, then 2 x 2, then labelled rows at accessibility sizes.
struct StatusMetrics: View {
    let status: OutboxStatus?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private struct Reading: Identifiable {
        let id: String
        let label: String
        let value: String
        let spoken: String
        let colour: Color
    }

    private var readings: [Reading] {
        let waiting = status?.pendingPoints
        let held = status?.quarantinedPoints
        let deletions = status?.pendingDeletions
        return [
            Reading(
                id: "status.waiting", label: "Waiting", value: SyncText.count(waiting),
                spoken: waiting.map(SyncText.points) ?? "Unknown", colour: tint(waiting, MagraColor.warning)),
            Reading(
                id: "status.heldBack", label: "Not sent", value: SyncText.count(held),
                spoken: held.map(SyncText.points) ?? "Unknown", colour: tint(held, MagraColor.danger)),
            Reading(
                id: "status.deletions", label: "Deletions", value: SyncText.count(deletions),
                spoken: deletions.map { $0 == 1 ? "1 deletion pending" : "\($0) deletions pending" } ?? "Unknown",
                colour: tint(deletions, MagraColor.warning)),
            Reading(
                id: "status.lastUpload", label: "Last upload", value: SyncText.lastUploadReading(status),
                spoken: SyncText.lastUploadSpoken(status), colour: MagraColor.text)
        ]
    }

    private func tint(_ count: Int?, _ colour: Color) -> Color {
        (count ?? 0) > 0 ? colour : MagraColor.text
    }

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                rows
            } else {
                ViewThatFits(in: .horizontal) {
                    oneRow
                    grid
                    rows
                }
            }
        }
        .background(MagraColor.card, in: RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("status.metrics")
    }

    private var oneRow: some View {
        HStack(spacing: 0) {
            ForEach(Array(readings.enumerated()), id: \.element.id) { index, reading in
                if index > 0 { Rectangle().fill(MagraColor.hairline).frame(width: MagraLayout.hairlineWidth) }
                cell(reading).fixedSize()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var grid: some View {
        Grid(horizontalSpacing: 0, verticalSpacing: 0) {
            ForEach(0..<2, id: \.self) { row in
                if row > 0 {
                    Rectangle().fill(MagraColor.hairline).frame(height: MagraLayout.hairlineWidth)
                        .gridCellUnsizedAxes(.horizontal)
                }
                GridRow {
                    cell(readings[row * 2]).frame(maxWidth: .infinity, alignment: .leading)
                    Rectangle().fill(MagraColor.hairline).frame(width: MagraLayout.hairlineWidth).gridCellUnsizedAxes(.vertical)
                    cell(readings[row * 2 + 1]).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(readings.enumerated()), id: \.element.id) { index, reading in
                if index > 0 { Rectangle().fill(MagraColor.hairline).frame(height: MagraLayout.hairlineWidth) }
                VStack(alignment: .leading, spacing: MagraSpace.stack) {
                    Text(reading.label).font(MagraType.caption).foregroundStyle(MagraColor.text2)
                    Text(reading.value).font(MagraType.metricSecondaryValue).foregroundStyle(reading.colour)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(MagraSpace.s)
                .modifier(ReadingAccessibility(reading: reading))
            }
        }
    }

    private func cell(_ reading: Reading) -> some View {
        VStack(alignment: .leading, spacing: MagraSpace.stack) {
            Text(reading.value).font(MagraType.metricSecondaryValue).foregroundStyle(reading.colour)
            Text(reading.label).font(MagraType.caption).foregroundStyle(MagraColor.text2)
        }
        .padding(MagraSpace.s)
        .modifier(ReadingAccessibility(reading: reading))
    }

    private struct ReadingAccessibility: ViewModifier {
        let reading: Reading

        func body(content: Content) -> some View {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(reading.label)
                .accessibilityValue(reading.spoken)
                .accessibilityIdentifier(reading.id)
        }
    }
}

/// One 44 pt disclosure row: title, optional summary and a chevron.
struct StatusLinkRow: View {
    let title: String
    let summary: String?
    var warning = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: MagraSpace.s) {
                Text(title).font(MagraType.bodyEmphasized).foregroundStyle(MagraColor.text)
                Spacer(minLength: MagraSpace.s)
                if warning {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(MagraType.caption)
                        .foregroundStyle(MagraColor.danger)
                        .accessibilityHidden(true)
                }
                if let summary {
                    Text(summary)
                        .font(MagraType.body.monospacedDigit())
                        .foregroundStyle(MagraColor.text2)
                        .multilineTextAlignment(.trailing)
                }
                Image(magra: .chevronRight)
                    .font(MagraType.caption)
                    .foregroundStyle(MagraColor.text3)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, MagraSpace.cardPadding)
            .padding(.vertical, MagraSpace.s)
            .frame(maxWidth: .infinity, minHeight: MagraLayout.rowMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(MagraPlainButtonStyle())
    }
}

/// A full-width hairline between rows in a card.
struct StatusDivider: View {
    var body: some View {
        Rectangle().fill(MagraColor.hairline).frame(height: MagraLayout.hairlineWidth)
    }
}

/// The Watch row's value from the last context the phone received: the state alone, so the row fits on one
/// line; the times are on the Watch page.
enum StatusWatchSummary {
    static func load(store: ReceivedWatchContextStore = ReceivedWatchContextStore()) -> String {
        guard let context = store.load() else { return "Not heard from yet" }
        return WatchPhoneStatus(context, ackedSeq: nil).rowText
    }

    /// Groups of points the watch has sent or sealed that this phone has not saved yet, as the Watch page counts
    /// them; nil with no word from a watch or when the phone's store cannot be read.
    static func batchesWaiting(
        store: ReceivedWatchContextStore = ReceivedWatchContextStore(), sink: any PointSink
    ) async -> Int? {
        guard let context = store.load() else { return nil }
        let acked = try? await sink.ackedSeq(installID: context.installID)
        return WatchPhoneStatus(context, ackedSeq: acked).batchesWaiting
    }
}
