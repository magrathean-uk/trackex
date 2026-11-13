import SwiftUI
import TrackexUI

/// The watch app's only screen: tracking state, phone presence, points waiting for handover, the last
/// handover and the start or stop control.
struct WatchStatusView: View {
    let model: WatchStatusModel

    var body: some View {
        let status = model.status
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text(status.label)
                    .font(.headline)
                    .foregroundStyle(colour(for: status))
                row("Phone", model.phoneAbsent ? "Absent" : "Present", model.phoneAbsent ? Color.statusPending : Color.textTertiary)
                row("Waiting", "\(model.pendingPoints) points", Color.textTertiary)
                row("Last handover", HandoverText.describe(model.lastHandover), Color.textTertiary)
                Button(status.controlTitle) { model.perform() }
                    .tint(status.control == .reArm ? Color.statusError : Color.trackexAccent)
            }
        }
    }

    private func row(_ title: String, _ value: String, _ colour: Color) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.footnote).foregroundStyle(colour)
        }
    }

    private func colour(for status: WatchStatus) -> Color {
        switch status.state {
        case .full, .zoneSleep: .statusOK
        case .needsReArm: .statusError
        case .dormant: .trackexAccent
        case .idle, .stopped: .textTertiary
        }
    }
}
