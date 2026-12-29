import Foundation
import TrackexWatchSync

/// Apple asks each app to declare that it reads the system boot time, so this stays in the Watch app and out of the
/// package the phone app links too.
extension BootRecord {
    /// Seconds since 1970 at which the system booted, read as the complication reads it: with two calculations the watch
    /// screen and the face could disagree about one restart.
    static func currentBootTime() -> TimeInterval {
        ComplicationRestart.currentBootTime()
    }
}
