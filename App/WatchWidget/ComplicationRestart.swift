import Foundation

/// The complication's restart check. After a watch restart nothing runs the app until it is opened, so the
/// state the app mirrored last (Armed) would stay on the watch face while tracking is off. The app mirrors the
/// boot time beside that state (`BootMirror`); the complication compares it with the current boot and shows
/// the re-arm state when they differ. Foundation only, so the host tests compile it too.
enum ComplicationRestart {
    /// The same tolerance as `BootRecord.toleranceSeconds` in the app: `kern.boottime` moves by a few seconds
    /// when the clock is corrected, which is not a restart.
    static let toleranceSeconds: TimeInterval = 120

    /// How soon the complication looks again, so a restart shows without the app having run.
    static let refreshSeconds: TimeInterval = 15 * 60

    /// Armed or tracking under A: the states that a restart ends.
    static func isArmedUnderA(state: String, mode: String) -> Bool {
        mode == "a" && (state == "dormant" || state == "full" || state == "zone-sleep")
    }

    /// True when the watch restarted since the app mirrored `state`, so the armed state it shows is gone.
    /// Nothing is claimed without a stored boot time (an app version that did not write one yet).
    static func needsReArm(state: String, mode: String, storedBoot: TimeInterval?, currentBoot: TimeInterval) -> Bool {
        guard isArmedUnderA(state: state, mode: mode), let storedBoot else { return false }
        return abs(storedBoot - currentBoot) > toleranceSeconds
    }

    /// Seconds since 1970 at which the system booted (the same sysctl as `BootRecord.currentBootTime`).
    static func currentBootTime() -> TimeInterval {
        var value = timeval()
        var size = MemoryLayout<timeval>.size
        if sysctlbyname("kern.boottime", &value, &size, nil, 0) == 0, value.tv_sec > 0 {
            return TimeInterval(value.tv_sec) + TimeInterval(value.tv_usec) / 1_000_000
        }
        return Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime
    }
}
