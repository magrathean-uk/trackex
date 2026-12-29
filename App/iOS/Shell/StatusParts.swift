import Combine
import SwiftUI
import TrackexCore
import TrackexUI
import TrackexWatchSync

/// The Settings row of the Watch: the state, marked last known by the same rule as the Watch page, also when that
/// moment comes while the row is on screen; the times are on that page.
struct WatchSummaryRow: View {
    let status: WatchPhoneStatus?
    @State private var now = Date()
    @State private var clockChanges = 0
    @Environment(\.scenePhase) private var scenePhase

    /// What starts the row's clock again: another report or another time on it, the app coming back, or the
    /// phone's clock being set, after which the wait in hand may end at the wrong moment or be over already.
    struct Showing: Equatable {
        var status: WatchPhoneStatus?
        var isActive: Bool
        var clockChanges: Int
    }

    private static let clockSet = NotificationCenter.default.publisher(for: .NSSystemClockDidChange)
        .receive(on: DispatchQueue.main)

    var body: some View {
        SettingsRow(symbol: "applewatch", title: "Watch", value: status?.rowText(now: now) ?? "Not heard from yet", page: .watch)
            .task(id: Showing(status: status, isActive: scenePhase == .active, clockChanges: clockChanges)) {
                await status?.follow(show: { now = $0 })
            }
            .onReceive(Self.clockSet) { _ in clockChanges += 1 }
    }
}

/// The last context the phone received from the watch, as Settings reads it.
enum StatusWatchSummary {
    static func load(store: ReceivedWatchContextStore = ReceivedWatchContextStore()) -> WatchPhoneStatus? {
        store.load().map { WatchPhoneStatus($0, ackedSeq: nil) }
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
