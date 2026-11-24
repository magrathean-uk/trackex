import SwiftUI
import TrackexCore
import TrackexUI
import TrackexWatchSync

/// The four read-only readings on one raised surface (`status.metrics`): Waiting, Held back, Deletions and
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
                spoken: waiting.map(SyncText.points) ?? "Unknown", colour: tint(waiting, .statusPending)),
            Reading(
                id: "status.heldBack", label: "Held back", value: SyncText.count(held),
                spoken: held.map(SyncText.points) ?? "Unknown", colour: tint(held, .statusError)),
            Reading(
                id: "status.deletions", label: "Deletions", value: SyncText.count(deletions),
                spoken: deletions.map { $0 == 1 ? "1 deletion pending" : "\($0) deletions pending" } ?? "Unknown",
                colour: tint(deletions, .statusPending)),
            Reading(
                id: "status.lastUpload", label: "Last upload", value: SyncText.lastUploadReading(status),
                spoken: SyncText.lastUploadSpoken(status), colour: .textPrimary)
        ]
    }

    private func tint(_ count: Int?, _ colour: Color) -> Color {
        (count ?? 0) > 0 ? colour : .textPrimary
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
        .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("status.metrics")
    }

    private var oneRow: some View {
        HStack(spacing: 0) {
            ForEach(Array(readings.enumerated()), id: \.element.id) { index, reading in
                if index > 0 { Rectangle().fill(Color.hairline).frame(width: 0.5) }
                cell(reading).fixedSize()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var grid: some View {
        Grid(horizontalSpacing: 0, verticalSpacing: 0) {
            ForEach(0..<2, id: \.self) { row in
                if row > 0 { Rectangle().fill(Color.hairline).frame(height: 0.5).gridCellUnsizedAxes(.horizontal) }
                GridRow {
                    cell(readings[row * 2]).frame(maxWidth: .infinity, alignment: .leading)
                    Rectangle().fill(Color.hairline).frame(width: 0.5).gridCellUnsizedAxes(.vertical)
                    cell(readings[row * 2 + 1]).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(readings.enumerated()), id: \.element.id) { index, reading in
                if index > 0 { Rectangle().fill(Color.hairline).frame(height: 0.5) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(reading.label).font(TTType.caption).foregroundStyle(Color.textSecondary)
                    Text(reading.value).font(TTType.metricSecondaryValue).foregroundStyle(reading.colour)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(TTSpace.s)
                .modifier(ReadingAccessibility(reading: reading))
            }
        }
    }

    private func cell(_ reading: Reading) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(reading.value).font(TTType.metricSecondaryValue).foregroundStyle(reading.colour)
            Text(reading.label).font(TTType.caption).foregroundStyle(Color.textSecondary)
        }
        .padding(TTSpace.s)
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
            HStack(spacing: TTSpace.s) {
                Text(title).font(TTType.rowTitle).foregroundStyle(Color.textPrimary)
                Spacer(minLength: TTSpace.s)
                if warning {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(TTType.caption)
                        .foregroundStyle(Color.statusError)
                        .accessibilityHidden(true)
                }
                if let summary {
                    Text(summary)
                        .font(TTType.rowTitle.monospacedDigit())
                        .foregroundStyle(Color.textSecondary)
                        .multilineTextAlignment(.trailing)
                }
                Image(systemName: "chevron.right")
                    .font(TTType.caption)
                    .foregroundStyle(Color.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, TTSpace.m)
            .padding(.vertical, TTSpace.s)
            .frame(maxWidth: .infinity, minHeight: TTLayout.minimumTapTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A hairline between rows on a raised surface.
struct StatusDivider: View {
    var body: some View {
        Rectangle().fill(Color.hairline).frame(height: 0.5).padding(.leading, TTSpace.m)
    }
}

/// The Watch row's summary from the last context the phone received.
enum StatusWatchSummary {
    static func load(store: ReceivedWatchContextStore = ReceivedWatchContextStore()) -> String {
        guard let context = store.load() else { return "No word yet" }
        let status = WatchPhoneStatus(context, ackedSeq: nil)
        return "\(status.stateText()) \u{00B7} \(status.contactText())"
    }
}

/// Shown for as long as notifications are refused: the tracking-stopped alert depends on them.
struct NotificationsBanner: View {
    static let explanation = "trackex cannot tell you when tracking has stopped. Turn notifications on in Settings."

    var body: some View {
        HStack(alignment: .top, spacing: TTSpace.m) {
            Image(systemName: "bell.slash")
                .imageScale(.large)
                .foregroundStyle(Color.statusPending)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: TTSpace.s) {
                Text("Notifications are off")
                    .font(TTType.bannerTitle)
                    .foregroundStyle(Color.textPrimary)
                Text(Self.explanation)
                    .font(TTType.bannerBody)
                    .foregroundStyle(Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    PermissionRequester.openSystemSettings()
                } label: {
                    Text("Open Settings")
                        .font(TTType.bannerTitle)
                        .foregroundStyle(Color.textPrimary)
                        .padding(.horizontal, TTSpace.l)
                        .padding(.vertical, TTSpace.s)
                        .background(Color.surfaceControl, in: Capsule())
                        .ttMinimumTapTarget()
                }
                .buttonStyle(.plain)
            }
        }
    }
}
