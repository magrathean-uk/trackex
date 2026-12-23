import Foundation
import TrackexWatchSync
import WidgetKit

/// The boot the app last ran in, written beside the complication's mirrored state (`ComplicationMirror`), so
/// the complication can tell that the watch restarted since: it compares this with `kern.boottime`, allowing
/// `BootRecord.toleranceSeconds` for clock corrections, and an armed state from an earlier boot needs a re-arm.
enum BootMirror {
    /// Seconds since 1970 at which the system booted, as a `Double`.
    static let bootTimeKey = "complication.bootTime"

    static func write(_ record: BootRecord) {
        guard let defaults = UserDefaults(suiteName: ComplicationMirror.suite) else { return }
        let stored = defaults.object(forKey: bootTimeKey) as? Double
        guard stored != record.bootTime else { return }
        defaults.set(record.bootTime, forKey: bootTimeKey)
        WidgetCenter.shared.reloadAllTimelines()
    }
}
