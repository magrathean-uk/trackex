import Foundation
import TrackexCore

/// When a zone exit counts (build 14 pilot: at home the zone monitor reported five exits in 12 s, each
/// reopening a stream whose first fix was inside again). An exit counts once a fix lies outside every
/// zone by more than its accuracy plus `marginMetres`, or once the zone monitor has reported every zone
/// unsatisfied for `dwell` without a re-entry. A re-entry inside the dwell cancels the exit: no stream
/// opens, so nothing is recorded while an exit is unconfirmed, and the inside-zone guarantee holds.
public enum ZoneExitHysteresis {
    /// Beyond the fix's accuracy, so a fix wandering around the rim does not count as an exit.
    public static let marginMetres = 25.0
    /// How long the monitor must report outside before the exit counts without a fix. Short enough to
    /// end inside the background time the monitor's event wakes the app for.
    public static let dwell: Duration = .seconds(8)

    /// The fix lies outside every circle by more than its accuracy and the margin.
    public static func confirmsExit(_ sample: LocationSample, from circles: [ZoneCircle]) -> Bool {
        guard sample.horizontalAccuracy >= 0,
              let gap = ZoneSet(circles: circles).distanceToEdge(TrackingPipeline.point(from: sample)) else { return false }
        return gap > sample.horizontalAccuracy + marginMetres
    }

    /// A fix older than this may be from before the exit, so it cannot cancel one.
    public static let vetoFreshSeconds: TimeInterval = 15

    /// Whether `event` proves the phone is still inside: a fix from about now that lies inside a circle by at least
    /// its accuracy, as the watchdog judges it. A coarse or old fix leaves the dwell running, and a visit
    /// departure, whose position is the place being left, never counts.
    public static func cancelsExit(_ event: LocationEvent, from circles: [ZoneCircle], now: Date) -> Bool {
        let sample: LocationSample
        switch event {
        case .sample(let fix), .visit(.arrived, let fix): sample = fix
        default: return false
        }
        guard sample.horizontalAccuracy >= 0, abs(now.timeIntervalSince(sample.timestamp)) <= vetoFreshSeconds,
              let gap = ZoneSet(circles: circles).distanceToEdge(TrackingPipeline.point(from: sample)) else { return false }
        return gap < 0 && -gap >= sample.horizontalAccuracy
    }
}
