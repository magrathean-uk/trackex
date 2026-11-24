import CoreLocation
import SwiftUI
import TrackexUI

/// Why tracking stopped, as the Settings tracking card names it (`settings.stopCause`). It reads the Location
/// setting the shell's `Permissions` reports, so only permission causes appear and the `Watchdog` seam does
/// not change.
enum MapStopCause: Equatable, Sendable {
    case whileUsing
    case locationOff
    case preciseOff
    /// Location was never answered (onboarding was left without it).
    case notSetUp

    /// The cause for a Location setting, or nil when nothing blocks tracking. While Using wins over
    /// imprecise: both are fixed on the same Settings page.
    init?(_ setting: LocationSetting) {
        switch setting.authorisation {
        case .denied, .restricted: self = .locationOff
        case .authorizedWhenInUse: self = .whileUsing
        case .authorizedAlways:
            guard setting.accuracy == .reducedAccuracy else { return nil }
            self = .preciseOff
        case .notDetermined: self = .notSetUp
        @unknown default: return nil
        }
    }

    /// The cause under "Stopped".
    var message: String {
        switch self {
        case .whileUsing: "Location is set to While Using"
        case .locationOff: "Location is off"
        case .preciseOff: "Precise location is off"
        case .notSetUp: "Location is not set up"
        }
    }
}
