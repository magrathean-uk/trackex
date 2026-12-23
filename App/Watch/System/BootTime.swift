import Foundation
import TrackexWatchSync

/// Apple asks each app to declare that it reads the system boot time, so this stays in the Watch app and out of the
/// package the phone app links too.
extension BootRecord {
    /// Seconds since 1970 at which the system booted.
    static func currentBootTime() -> TimeInterval {
        var value = timeval()
        var size = MemoryLayout<timeval>.size
        if sysctlbyname("kern.boottime", &value, &size, nil, 0) == 0, value.tv_sec > 0 {
            return TimeInterval(value.tv_sec) + TimeInterval(value.tv_usec) / 1_000_000
        }
        return Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime
    }
}
