import Foundation
import TrackexCore

/// What one `LocationEvent` produced: the points to commit, the diagnostics to record and, when the
/// fix lay inside excluded zones, the zones the engine sleeps in.
public struct TrackingStep: Sendable, Hashable {
    public var points: [Point]
    public var diagnostics: [DiagnosticsEvent]
    /// The zones that contain the fix, when it lay inside one: the engine stops location updates and
    /// waits until the device has left all of them. Empty otherwise.
    public var sleepZones: [ZoneCircle]
    /// The zone classification of a usable fix (the pipeline's own accuracy decision), so the engine can
    /// tell a sleep candidate from a newer fix outside that clears it. Nil for any other event.
    public var usableFix: UsableFix?

    public init(
        points: [Point] = [], diagnostics: [DiagnosticsEvent] = [], sleepZones: [ZoneCircle] = [],
        usableFix: UsableFix? = nil
    ) {
        self.points = points
        self.diagnostics = diagnostics
        self.sleepZones = sleepZones
        self.usableFix = usableFix
    }

    /// The step opened a stay, so the commit releases the point `ZoneFiltering` holds back (the
    /// `arrived` marker itself). A zone entry does not end the stream: the inside fix already releases
    /// the held point and places the rim point, and the filter must keep its inside state across the
    /// sleep so the first fix after the exit gets the re-entry rim point with `breakBefore`.
    public var endsStream: Bool { points.last?.event == .arrived }
}

/// A usable fix's time and whether it lay inside the excluded zones.
public struct UsableFix: Sendable, Hashable {
    public var time: Date
    public var inside: Bool

    public init(time: Date, inside: Bool) {
        self.time = time
        self.inside = inside
    }
}
