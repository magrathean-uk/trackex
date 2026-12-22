import SwiftUI
import TrackexCore
import TrackexUI
import TrackexWatchSync

/// The Watch row's value from the last context the phone received: the state, marked last known by the same rule
/// as the Watch page; the times are on that page.
enum StatusWatchSummary {
    static func load(store: ReceivedWatchContextStore = ReceivedWatchContextStore(), now: Date = Date()) -> String {
        guard let context = store.load() else { return "Not heard from yet" }
        return WatchPhoneStatus(context, ackedSeq: nil).rowText(now: now)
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
