import Foundation

/// Why the process started, logged as the `reason` of the `launch` line.
public enum LaunchReason: String, Sendable, Hashable, CaseIterable {
    /// G opened the app.
    case user
    /// Core Location relaunched the app in the background (significant change or visit).
    case location
    /// Any other background launch (for example a WatchConnectivity transfer).
    case background
}

#if os(iOS)
import UIKit

extension LaunchReason {
    /// The `.location` launch option, spelt by its raw value: the symbol is deprecated in iOS 26
    /// (scene lifecycle), but the key still marks a Core Location relaunch when present.
    static let locationOption = UIApplication.LaunchOptionsKey(rawValue: "UIApplicationLaunchOptionsLocationKey")

    /// Reads `didFinishLaunching`'s options: the location key marks a location relaunch; without it,
    /// a launch in the background state is another background launch.
    @MainActor
    public init(launchOptions: [UIApplication.LaunchOptionsKey: Any]?, applicationState: UIApplication.State) {
        if launchOptions?[Self.locationOption] != nil {
            self = .location
        } else if applicationState == .background {
            self = .background
        } else {
            self = .user
        }
    }
}
#endif
