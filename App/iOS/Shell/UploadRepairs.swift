import SwiftUI
import TrackexCore
import TrackexHubClient
import TrackexUI

/// Upload details: the days whose deletion the hub refused. Such a day is gone from this iPhone and still on the hub,
/// so no other list shows it. The old request is never sent again: each row makes a new deletion after a new
/// confirmation, which takes the day off this list unless the hub refuses that one too.
struct RefusedDaysSection: View {
    let days: [LocalDay]
    let deletions: any DeletionCoordinator

    var body: some View {
        if !days.isEmpty {
            StatusGroup(
                title: "Not deleted on the hub",
                notes: ["The hub refused to delete these days. They are gone from this iPhone but still on the hub."]
            ) {
                ForEach(days, id: \.self) { RefusedDayRow(day: $0, deletions: deletions) }
            }
        }
    }
}

private struct RefusedDayRow: View {
    let day: LocalDay
    let deletions: any DeletionCoordinator
    @State private var asks = false
    @State private var isDeleting = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: MagraSpace.xs) {
            Button("Delete \(TrackexDateText.fullDate(day))", role: .destructive) { asks = true }
                .disabled(isDeleting)
                .accessibilityIdentifier("sync.deleteRefusedDay")
            if failed {
                Text("The deletion could not be saved. Try again.")
                    .font(MagraType.footnote)
                    .foregroundStyle(MagraColor.danger)
            }
        }
        .confirmationDialog(
            "Delete \(TrackexDateText.fullDate(day))?", isPresented: $asks, titleVisibility: .visible
        ) {
            Button("Delete This Day", role: .destructive) { Task { await delete() } }
        } message: {
            Text("The hub is asked again to remove every point of this day. Any point of it recorded on this iPhone since "
                + "then goes too. The hub confirms or refuses later.")
        }
    }

    private func delete() async {
        isDeleting = true
        defer { isDeleting = false }
        do {
            _ = try await deletions.delete(.day(day))
            failed = false
        } catch {
            failed = true
        }
    }
}

/// Upload details: "Send History Again", for a hub that was restored from a backup or lost its database. The phone
/// notices most restores by itself; one with no deletion since the backup shows it nothing.
struct SendHistoryAgainSection: View {
    let outbox: StoreOutbox
    @State private var asks = false
    @State private var isQueueing = false
    @State private var result: String?

    var body: some View {
        StatusGroup(notes: [Self.explanation, result]) {
            Button("Send History Again") { asks = true }
                .disabled(isQueueing)
                .accessibilityIdentifier("sync.sendHistoryAgain")
                .confirmationDialog("Send your history again?", isPresented: $asks, titleVisibility: .visible) {
                    Button("Send History Again") { Task { await send() } }
                } message: {
                    Text(Self.question)
                }
            if isQueueing { ProgressView().accessibilityIdentifier("sync.sendHistoryAgainProgress") }
        }
    }

    static let explanation = "For a hub that lost history, for example after you restored an older backup."
    static let question = "Every point stored on this iPhone waits for upload once more, without those in your zones. The hub "
        + "ignores points it already has and those you deleted. A long history takes a while."

    /// What the call returned; nil when it threw.
    static func result(queued: Int?) -> String {
        switch queued {
        case nil: "Could not queue your history. Try again in a moment."
        case 0?: "Nothing to send: every stored point is waiting already, or there is none."
        case let count?: "\(SyncText.points(count)) waiting for upload."
        }
    }

    private func send() async {
        isQueueing = true
        defer { isQueueing = false }
        result = Self.result(queued: try? await outbox.sendHistoryAgain())
    }
}
