import Foundation

/// Why the engine logged a `wake` line.
public enum WakeTrigger: String, Sendable, Hashable, CaseIterable {
    /// The source reported movement after a stationary period (liveUpdates resumed).
    case motion
    /// A visit arrival or departure was delivered.
    case visit
    /// A fix arrived at least `TrackingPipeline.wakeGapSeconds` after the previous one.
    case gap
    /// The shell reports the app came to the foreground.
    case foreground
    /// The device left the zones the engine slept in, so location updates resume.
    case zoneExit = "zone_exit"
    /// The device left the region set where the engine paused (`PhoneTrackingEngine.pauseRegionDidExit`).
    case pauseExit = "pause_exit"
    /// A member record of the sleeping zones was edited or deleted, or zone observation ended.
    case zoneChanged = "zone_changed"
    /// The watchdog asked for a restart (`PhoneTrackingEngine.restart(_:)`).
    case watchdog
    /// G tapped the stopped alert's "Tap to resume".
    case tap
}
