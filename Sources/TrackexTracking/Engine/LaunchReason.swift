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

/// What ended the previous process, logged as the `cause` of the `launch` line, so a relaunch after a
/// reboot reads apart from one after iOS ended the app and from G opening it.
public enum LaunchCause: String, Sendable, Hashable, CaseIterable {
    /// G opened the app (`LaunchReason.user`).
    case user
    /// A background launch in a boot the app has not run in before: the device restarted.
    case reboot
    /// A background launch in the same boot as the previous run: iOS ended the process (memory
    /// pressure, "exit in background") and relaunched it.
    case osTermination = "os_termination"

    /// `kern.boottime` moves by a few seconds when the clock is corrected, so a boot time within this
    /// of the stored one is the same boot.
    public static let bootToleranceSeconds: TimeInterval = 120

    /// Classifies a launch. `storedBootTime` is the boot time the previous launch recorded (nil when
    /// none was readable); a background launch without one counts as a reboot, because a launch in an
    /// unchanged boot always finds the record its predecessor wrote.
    public static func classify(
        reason: LaunchReason, storedBootTime: TimeInterval?, bootTime: TimeInterval
    ) -> (cause: LaunchCause, afterReboot: Bool) {
        let sameBoot = storedBootTime.map { abs($0 - bootTime) <= bootToleranceSeconds }
        let afterReboot = sameBoot.map { !$0 } ?? (reason != .user)
        if reason == .user { return (.user, afterReboot) }
        return (afterReboot ? .reboot : .osTermination, afterReboot)
    }
}

/// The current boot, from `kern.boottime`.
public enum BootClock {
    /// Seconds since 1970 at which the system booted.
    public static func currentBootTime() -> TimeInterval {
        var value = timeval()
        var size = MemoryLayout<timeval>.size
        if sysctlbyname("kern.boottime", &value, &size, nil, 0) == 0, value.tv_sec > 0 {
            return TimeInterval(value.tv_sec) + TimeInterval(value.tv_usec) / 1_000_000
        }
        return Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime
    }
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
