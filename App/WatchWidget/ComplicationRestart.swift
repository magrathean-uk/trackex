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

    /// Armed or tracking: the states that a restart ends.
    static func isArmed(state: String) -> Bool {
        state == "dormant" || state == "full" || state == "zone-sleep"
    }

    /// What a restart did to the mirrored state while the app has not run since.
    enum Outcome: Equatable {
        /// Nothing is claimed: the same boot, a state a restart does not end, or no stored boot time.
        case unchanged
        /// The armed state is gone and needs the owner's tap.
        case reArm
    }

    /// True when the boot time moved by more than the tolerance: a restart, or (in a running app) a large
    /// clock correction.
    static func hasShifted(storedBoot: TimeInterval, currentBoot: TimeInterval) -> Bool {
        abs(storedBoot - currentBoot) > toleranceSeconds
    }

    /// What the complication shows for `state` after a possible restart. Nothing is claimed without a stored
    /// boot time (an app version that did not write one yet).
    static func outcome(state: String, storedBoot: TimeInterval?, currentBoot: TimeInterval) -> Outcome {
        guard let storedBoot, hasShifted(storedBoot: storedBoot, currentBoot: currentBoot) else { return .unchanged }
        return isArmed(state: state) ? .reArm : .unchanged
    }

    /// True when the watch restarted since the app mirrored `state`, so the armed state it shows is gone and
    /// needs a re-arm.
    static func needsReArm(state: String, storedBoot: TimeInterval?, currentBoot: TimeInterval) -> Bool {
        outcome(state: state, storedBoot: storedBoot, currentBoot: currentBoot) == .reArm
    }

    /// Seconds since 1970 at which the system booted. The Watch app reads it here too (`BootRecord.currentBootTime`).
    static func currentBootTime() -> TimeInterval {
        bootTime(kernel: kernelBootTime(), now: Date(), uptime: ProcessInfo.processInfo.systemUptime)
    }

    /// The kernel's own boot time, or the clock less the uptime when the kernel gives none.
    static func bootTime(kernel: timeval?, now: Date, uptime: TimeInterval) -> TimeInterval {
        guard let kernel, kernel.tv_sec > 0 else { return now.timeIntervalSince1970 - uptime }
        return TimeInterval(kernel.tv_sec) + TimeInterval(kernel.tv_usec) / 1_000_000
    }

    private static func kernelBootTime() -> timeval? {
        var value = timeval()
        var size = MemoryLayout<timeval>.size
        return sysctlbyname("kern.boottime", &value, &size, nil, 0) == 0 ? value : nil
    }
}
