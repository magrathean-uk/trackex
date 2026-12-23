import Foundation
import TrackexCore

/// The iPhone's Background App Refresh setting for Trackex. While it is off, iOS can leave an app it ended closed
/// when a significant change, a visit or a region exit happens, so recording waits until the app is opened.
public enum BackgroundRefresh: String, Sendable, Hashable, CaseIterable {
    case available
    /// Switched off, for Trackex or for every app.
    case denied
    /// Off and not the owner's to change (parental controls, a managed phone).
    case restricted
}

extension PhoneTrackingEngine {
    /// Logs the setting when it differs from the last value logged. The launch line carries the first; the owner
    /// can change it only outside the app, so the next foreground is soon enough.
    func noteBackgroundRefresh() {
        guard let refresh = backgroundRefresh(), refresh != loggedRefresh else { return }
        loggedRefresh = refresh
        var line = TrackingPipeline.session("background_refresh", at: now())
        line.fields["background_refresh"] = .string(refresh.rawValue)
        diagnostics.record(line)
    }
}

#if os(iOS)
import UIKit

extension BackgroundRefresh {
    /// The setting as iOS reports it now; nil for a value this build does not know.
    @MainActor
    public static var current: BackgroundRefresh? {
        switch UIApplication.shared.backgroundRefreshStatus {
        case .available: .available
        case .denied: .denied
        case .restricted: .restricted
        @unknown default: nil
        }
    }
}
#else
extension BackgroundRefresh {
    /// Only the iPhone has the setting.
    @MainActor
    public static var current: BackgroundRefresh? { nil }
}
#endif
