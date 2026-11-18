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

    /// Tracking under B: the states that a restart ends too, the policy sets them to idle once the app next
    /// runs, so until then the face must not claim a recording.
    static func isTrackingUnderB(state: String, mode: String) -> Bool {
        mode == "b" && (state == "full" || state == "zone-sleep")
    }

    /// What a restart did to the mirrored state while the app has not run since.
    enum Outcome: Equatable {
        /// Nothing is claimed: the same boot, a state a restart does not end, or no stored boot time.
        case unchanged
        /// A: the armed state is gone and needs the owner's tap.
        case reArm
        /// B: tracking is gone and nothing needs re-arming, so the face reads Idle.
        case idle
    }

    /// True when the boot time moved by more than the tolerance: a restart, or (in a running app) a large
    /// clock correction.
    static func hasShifted(storedBoot: TimeInterval, currentBoot: TimeInterval) -> Bool {
        abs(storedBoot - currentBoot) > toleranceSeconds
    }

    /// What the complication shows for `state` after a possible restart. Nothing is claimed without a stored
    /// boot time (an app version that did not write one yet).
    static func outcome(state: String, mode: String, storedBoot: TimeInterval?, currentBoot: TimeInterval) -> Outcome {
        guard let storedBoot, hasShifted(storedBoot: storedBoot, currentBoot: currentBoot) else { return .unchanged }
        if isArmedUnderA(state: state, mode: mode) { return .reArm }
        if isTrackingUnderB(state: state, mode: mode) { return .idle }
        return .unchanged
    }

    /// True when the watch restarted since the app mirrored `state`, so the armed state it shows is gone and
    /// needs a re-arm (A only; under B a restart leaves nothing to re-arm).
    static func needsReArm(state: String, mode: String, storedBoot: TimeInterval?, currentBoot: TimeInterval) -> Bool {
        outcome(state: state, mode: mode, storedBoot: storedBoot, currentBoot: currentBoot) == .reArm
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
