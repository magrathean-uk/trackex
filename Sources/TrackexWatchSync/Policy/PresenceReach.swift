import Foundation

/// How the watch gets a presence ping to the phone.
///
/// iOS does not wake a suspended or terminated phone app for a `transferUserInfo` delivery: the 19 Nov logs show
/// pings delivered to the phone within a second and answered only minutes later, when the app ran for another
/// reason. Only `sendMessage` from the watch wakes the phone app in the background, and only while the watch
/// counts the phone as reachable. So the ping goes out as a message when the phone is reachable (it wakes the
/// app, which answers at once), and as a queued transfer otherwise or when the message fails.
public enum PresenceReach {
    /// How a ping goes out.
    public enum Route: String, Sendable, Hashable {
        /// `sendMessage`: wakes the phone app in the background.
        case message
        /// `transferUserInfo`: queued, delivered to the phone app the next time it runs.
        case transfer
    }

    /// The route for a ping: none before WatchConnectivity is activated (the ping is held until activation), a
    /// message while the phone is reachable, otherwise a queued transfer.
    public static func route(activated: Bool, reachable: Bool) -> Route? {
        guard activated else { return nil }
        return reachable ? .message : .transfer
    }
}
