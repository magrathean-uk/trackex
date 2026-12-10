import CoreLocation
import SwiftUI
import TrackexUI

/// Why tracking stopped, as the Settings tracking card names it (`settings.stopCause`): a Location setting
/// the shell's `Permissions` reports, or a confirmed runtime stop (the watchdog's open stopped episode).
enum MapStopCause: Equatable, Sendable {
    case whileUsing
    case locationOff
    case preciseOff
    /// Location was never answered (onboarding was left without it).
    case notSetUp
    /// A confirmed runtime stop: Location allows tracking but the watchdog's stopped episode is open. Fix
    /// re-arms tracking instead of opening the system settings.
    case paused

    /// The cause the badge and the card show: a permission cause first (it can still lead the card), then
    /// a confirmed runtime stop. `runtimeStopped` is already false during a healthy zone sleep.
    static func current(location: LocationSetting?, runtimeStopped: Bool) -> MapStopCause? {
        if let location, let cause = MapStopCause(location) { return cause }
        return runtimeStopped ? .paused : nil
    }

    /// What Fix does: re-arm a confirmed runtime stop, ask for Location that was never asked (the system
    /// settings have no Location row for an app that never asked), otherwise open the system settings.
    enum FixAction: Equatable, Sendable {
        case rearm
        case requestLocation
        case openSystemSettings
    }

    var fixAction: FixAction {
        switch self {
        case .paused: .rearm
        case .notSetUp: .requestLocation
        case .whileUsing, .locationOff, .preciseOff: .openSystemSettings
        }
    }

    /// True when Fix re-arms tracking; false when it opens the system settings.
    var fixRearms: Bool { self == .paused }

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
        case .paused: "Recording is paused"
        }
    }
}
