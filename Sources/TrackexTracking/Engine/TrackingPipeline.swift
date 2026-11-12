import Foundation
import TrackexCore

/// What one `LocationEvent` produced: the points to emit and the diagnostics to record.
public struct TrackingStep: Sendable, Hashable {
    public var points: [Point]
    public var diagnostics: [DiagnosticsEvent]

    public init(points: [Point] = [], diagnostics: [DiagnosticsEvent] = []) {
        self.points = points
        self.diagnostics = diagnostics
    }
}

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
}

/// The phone engine's decisions, free of Core Location and of time sources, so the host tests
/// drive it with scripted events (engine v1, M01-T04).
///
/// - A fix becomes a `.phone` point only while the source is not stationary and only when it passes
///   `PointSpacing` (25 m and 5 s from the last kept point, accuracy 50 m or better).
/// - Every emitted point has a speed: the fix's own when known, else the mean speed from the
///   previous usable fix (accuracy 50 m or better) at most `speedReferenceMaxAgeSeconds` earlier.
///   A fix whose speed is unknown and cannot be derived is not emitted; it still serves as the
///   reference for the next fix, and it does not move the spacing reference.
/// - `stationary(true)` pauses emission and logs `session` `paused`; `stationary(false)` logs
///   `session` `resumed` and `wake` `motion`. A visit logs `wake` `visit`. A fix that follows the
///   previous fix by `wakeGapSeconds` or more logs `wake` `gap`. A change of block logs `session`
///   `blocked`; the first fix after a block logs `session` `running`.
public struct TrackingPipeline: Sendable {
    public static let wakeGapSeconds: TimeInterval = 120
    public static let speedReferenceMaxAgeSeconds: TimeInterval = 60

    public private(set) var spacing: PointSpacing
    public private(set) var isStationary = false
    public private(set) var block: LocationBlock?
    /// The previous fix with usable accuracy, the reference for a derived speed.
    private var speedReference: LocationSample?
    /// The timestamp of the previous fix of any accuracy, for the `gap` wake.
    private var previousFixTime: Date?

    public init(spacing: PointSpacing = PointSpacing()) {
        self.spacing = spacing
    }

    /// Applies one event. `now` stamps the diagnostics of events that carry no fix.
    public mutating func handle(_ event: LocationEvent, now: Date) -> TrackingStep {
        switch event {
        case .sample(let sample):
            return handleSample(sample)
        case .stationary(true):
            guard !isStationary else { return TrackingStep() }
            isStationary = true
            return TrackingStep(diagnostics: [Self.session("paused", at: now)])
        case .stationary(false):
            guard isStationary else { return TrackingStep() }
            isStationary = false
            return TrackingStep(diagnostics: [
                Self.session("resumed", at: now),
                Self.wake(.motion, at: now)
            ])
        case let .visit(kind, sample):
            var fields = Self.wakeFields(.visit)
            fields["event"] = .string(kind.rawValue)
            return TrackingStep(diagnostics: [DiagnosticsEvent(time: sample.timestamp, kind: .wake, fields: fields)])
        case .blocked(let newBlock):
            guard block != newBlock else { return TrackingStep() }
            block = newBlock
            var event = Self.session("blocked", at: now)
            event.fields["block"] = .string(Self.name(of: newBlock))
            return TrackingStep(diagnostics: [event])
        }
    }

    private mutating func handleSample(_ sample: LocationSample) -> TrackingStep {
        var step = TrackingStep()
        if block != nil {
            block = nil
            step.diagnostics.append(Self.session("running", at: sample.timestamp))
        }
        if let previous = previousFixTime, sample.timestamp.timeIntervalSince(previous) >= Self.wakeGapSeconds {
            var fields = Self.wakeFields(.gap)
            fields["gap_s"] = .int(Int(sample.timestamp.timeIntervalSince(previous)))
            step.diagnostics.append(DiagnosticsEvent(time: sample.timestamp, kind: .wake, fields: fields))
        }
        previousFixTime = max(previousFixTime ?? sample.timestamp, sample.timestamp)

        let speed = speed(of: sample)
        if Self.isUsable(sample) { speedReference = sample }
        guard !isStationary, let speed else { return step }

        var point = Self.point(from: sample)
        point.speed = speed
        if spacing.accept(point) { step.points.append(point) }
        return step
    }

    /// The fix's own speed, else the mean speed from `speedReference`; nil when neither is known.
    private func speed(of sample: LocationSample) -> Double? {
        if sample.speed >= 0 { return sample.speed }
        guard let reference = speedReference else { return nil }
        let seconds = sample.timestamp.timeIntervalSince(reference.timestamp)
        guard seconds > 0, seconds <= Self.speedReferenceMaxAgeSeconds else { return nil }
        return Self.point(from: sample).distance(to: Self.point(from: reference)) / seconds
    }

    private static func isUsable(_ sample: LocationSample) -> Bool {
        sample.horizontalAccuracy >= 0 && sample.horizontalAccuracy <= PointSpacing.maximumAccuracyMetres
    }

    static func point(from sample: LocationSample) -> Point {
        Point(
            timestamp: sample.timestamp, utcOffsetMinutes: sample.utcOffsetMinutes,
            latitude: sample.latitude, longitude: sample.longitude, altitude: sample.altitude,
            horizontalAccuracy: sample.horizontalAccuracy, speed: sample.speed, course: sample.course,
            source: .phone)
    }

    static func session(_ state: String, at time: Date) -> DiagnosticsEvent {
        DiagnosticsEvent(time: time, kind: .session, fields: ["state": .string(state)])
    }

    static func wake(_ trigger: WakeTrigger, at time: Date) -> DiagnosticsEvent {
        DiagnosticsEvent(time: time, kind: .wake, fields: wakeFields(trigger))
    }

    static func wakeFields(_ trigger: WakeTrigger) -> [String: DiagnosticsValue] {
        ["trigger": .string(trigger.rawValue)]
    }

    static func name(of block: LocationBlock) -> String {
        switch block {
        case .denied: "denied"
        case .reducedAccuracy: "reduced_accuracy"
        case .unavailable: "unavailable"
        }
    }

    static func name(of authorization: LocationAuthorization) -> String {
        switch authorization {
        case .notDetermined: "not_determined"
        case .denied: "denied"
        case .whenInUse: "when_in_use"
        case .always: "always"
        case .reducedAccuracy: "reduced_accuracy"
        }
    }
}
