import Foundation
import TrackexCore

/// The alert for a history that could not be opened. The watchdog is built only once the store is open, so nothing
/// else can tell the owner that a background launch records into memory it will lose. The shell schedules it when an
/// open fails in the background after the first unlock, and removes it once the store is open.
public struct StoreOpenAlert: Sendable {
    private let centre: any WatchdogNotificationCentre

    public init(centre: any WatchdogNotificationCentre) { self.centre = centre }

    /// Posts the alert, once while it stands in Notification Centre: every background event tries the open again,
    /// and each failure would otherwise sound anew.
    @discardableResult
    public func schedule() async -> WatchdogScheduleResult {
        if await centre.isDelivered(WatchdogIdentifiers.storeAlert) == true { return .withdrawn }
        return await centre.scheduleReporting(Self.notification)
    }

    /// The store is open: takes the alert back, also one an earlier process posted.
    public func remove() async {
        await centre.remove(identifiers: [WatchdogIdentifiers.storeAlert])
    }

    static let notification = WatchdogNotification(
        identifier: WatchdogIdentifiers.storeAlert, reason: nil, title: "Trackex cannot save",
        body: "Your history could not be opened, so your route is not being saved. Open Trackex to try again.",
        trigger: .immediate)
}
