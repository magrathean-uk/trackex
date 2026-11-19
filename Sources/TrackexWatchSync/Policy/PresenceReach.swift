import Foundation
import TrackexCore

/// How the watch gets a presence ping to the phone, and what a ping the phone received but could not answer
/// may count for.
///
/// iOS does not wake a suspended or terminated phone app for a `transferUserInfo` delivery: the 19 Nov logs show
/// three pings delivered to the phone within a second and answered only 6 to 46 minutes later, when the app ran
/// for another reason. Only `sendMessage` from the watch wakes the phone app in the background, and only while
/// the watch counts the phone as reachable, which a watch app running in the background rarely does. So:
/// - the ping goes out as a message when the phone is reachable (it wakes the app, which answers at once), and
///   as a queued transfer otherwise or when the message fails;
/// - a queued ping the phone received but did not answer counts as near only when the watch is still close to
///   where the phone was last heard (`isNearPhonePlace`), so a phone left at home still leads to a takeover once
///   the watch has moved away from it, however the delivery travelled.
public enum PresenceReach {
    /// The watch is near the place where the phone was last heard when its fix lies within this many metres of
    /// it, its own accuracy included.
    public static let nearPlaceMetres: Double = 100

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

    /// Whether a delivered but unanswered ping may count as near: the watch has a usable fix no worse than
    /// `WatchTrackingPolicy.usableAccuracy`, and that fix plus its accuracy lies within `nearPlaceMetres` of
    /// `phonePlace` (the watch's own position when the phone was last heard). No fix, a poor fix or no known
    /// place is never near.
    public static func isNearPhonePlace(watch: PresenceAnswer.Fix?, phonePlace: Coordinate?) -> Bool {
        guard let watch, watch.isUsable, watch.horizontalAccuracy <= WatchTrackingPolicy.usableAccuracy,
              let phonePlace else { return false }
        let place = PresenceAnswer.Fix(
            latitude: phonePlace.latitude, longitude: phonePlace.longitude, horizontalAccuracy: 0,
            timestamp: watch.timestamp)
        guard place.isUsable else { return false }
        return watch.distance(to: place) + watch.horizontalAccuracy <= nearPlaceMetres
    }
}
