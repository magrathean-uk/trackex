import Foundation
import TrackexCore

/// An open still period: where G stays and when its `arrived` marker was stamped. The engine persists
/// it, so a relaunch during a long stay neither repeats the `arrived` marker nor loses the `left` one.
public struct Stay: Sendable, Hashable, Codable {
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double?
    public var horizontalAccuracy: Double
    public var utcOffsetMinutes: Int
    /// The `arrived` marker's timestamp.
    public var arrivedAt: Date
    /// When the source last reported movement during the stay; the earliest `left` time if a fix
    /// then leaves the stay radius.
    public var movingSince: Date?

    public init(
        latitude: Double, longitude: Double, altitude: Double?, horizontalAccuracy: Double,
        utcOffsetMinutes: Int, arrivedAt: Date, movingSince: Date? = nil
    ) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.horizontalAccuracy = horizontalAccuracy
        self.utcOffsetMinutes = utcOffsetMinutes
        self.arrivedAt = arrivedAt
        self.movingSince = movingSince
    }
}

/// The phone engine's decisions, free of Core Location and of time sources, so the host tests
/// drive it with scripted events (engine v2, M03-T04; v1 was M01-T04).
///
/// Moving:
/// - A fix becomes a `.phone` point only while the source is not stationary and only when it passes
///   `PointSpacing` (25 m and 5 s from the last kept point, accuracy 50 m or better).
/// - Every emitted point has a speed: the fix's own when known, else a derived one (`SpeedReferences`).
///   A fix whose speed is unknown and cannot be derived is not emitted; it still serves as a reference
///   for later fixes, and it does not move the spacing reference.
///
/// Still (markers, interface 1): a still period yields exactly one `arrived` and one `left` marker and
/// no points in between.
/// - `stationary(true)` or a visit arrival opens a stay and emits the `arrived` marker at the last
///   usable fix (or the visit's position); without a usable fix yet, the first usable fix while
///   stationary places it. Another arrival signal while the stay is open emits nothing.
/// - While the stay is open no fix is emitted. It closes with the `left` marker at the stay's position
///   on a visit departure (at its time), or when a usable fix while not stationary lies more than
///   `stayRadiusMetres` from it; that fix is emitted right after the marker, which is stamped at the
///   later of the last `stationary(false)` and the last fix seen within the radius, and, when the fix
///   has a speed, no later than the time that fix needed to cover its distance from the stay (never
///   before the last sighting or the arrival). `stationary(false)` alone does not close it, so Core
///   Location flapping in one place gives no extra markers. A close less than a minute after the
///   arrival logs a `session` `stay_closed_early` line.
/// - Markers have speed 0 and unknown course. Output timestamps strictly increase (a marker is stamped
///   at least 1 ms after the previous output), so no two outputs share an idempotency key.
///
/// Zones: a usable fix inside the given zones closes an open stay, is emitted whatever the spacing (so
/// `ZoneFiltering` can place the rim point; the sink drops the fix itself) and makes the step name the
/// zones that contain it in `sleepZones`. After the sleep the engine calls `resume()`.
///
/// Diagnostics: `stationary(true)` logs `session` `paused`; `stationary(false)` logs `session`
/// `resumed` and `wake` `motion`. A visit logs `wake` `visit`. A fix that follows the previous fix by
/// `wakeGapSeconds` or more logs `wake` `gap`. A change of block logs `session` `blocked`; the first fix
/// after a block logs `session` `running`.
public struct TrackingPipeline: Sendable {
    public static let wakeGapSeconds: TimeInterval = 120
    public static let speedReferenceMaxAgeSeconds: TimeInterval = 60
    /// A derived speed needs a reference at least this much earlier: closer fixes are mostly noise.
    public static let derivedSpeedMinimumSeconds: TimeInterval = 5
    /// A derived speed above this (metres per second, about 250 km/h) is a position jump, not travel.
    public static let derivedSpeedCeiling: Double = 70
    /// While the previous point is under a minute old, a derived speed is at most this (m/s) or
    /// `derivedSpeedFactor` times its speed, whichever is larger.
    public static let derivedSpeedJump: Double = 15
    public static let derivedSpeedFactor: Double = 3
    /// A `left` marker this soon after its `arrived` marker is logged (`stay_closed_early`).
    static let earlyCloseSeconds: TimeInterval = 60
    /// A usable fix farther than this from the stay's position ends it (`Contract.visitRadiusMetres`).
    public static let stayRadiusMetres: Double = Contract.visitRadiusMetres
    /// The smallest step between two output timestamps (the wire carries milliseconds).
    static let timestampStep: TimeInterval = 0.001
    /// A fix stamped this much before the previous fix, and before the last output, means the system clock
    /// was set back (Core Location delivers fixes in order; a late one is only seconds behind).
    static let clockRollbackSeconds: TimeInterval = 10

    public private(set) var spacing: PointSpacing
    public private(set) var isStationary = false
    public private(set) var block: LocationBlock?
    /// The open still period, if any.
    public private(set) var stay: Stay?
    /// `stationary(true)` arrived before any usable fix: the time, until a fix places the marker.
    private var pendingArrival: Date?
    /// The recent fixes with usable accuracy: the references for a derived speed and a stay's position.
    private var references = SpeedReferences()
    /// The timestamp of the previous fix of any accuracy, for the `gap` wake.
    private var previousFixTime: Date?
    /// The timestamp of the previous sample handled, in arrival order, to spot a clock set back.
    private var previousSampleTime: Date?
    /// The timestamp of the last emitted point or marker.
    private var lastOutput: Date?
    /// The time and speed of the last emitted fix point (not a marker), the plausibility reference for
    /// the next derived speed.
    private var lastPointSpeed: (time: Date, speed: Double)?
    /// The latest usable fix within the stay radius during the open stay.
    private var stayLastSeen: Date?

    public init(spacing: PointSpacing = PointSpacing(), stay: Stay? = nil) {
        self.spacing = spacing
        self.stay = stay
        lastOutput = stay?.arrivedAt
    }

    /// Applies one event. `now` stamps the diagnostics of events that carry no fix; `zones` are the
    /// excluded zones the engine sleeps in.
    public mutating func handle(_ event: LocationEvent, now: Date, zones: ZoneSet = ZoneSet(circles: [])) -> TrackingStep {
        switch event {
        case .sample(let sample):
            return handleSample(sample, zones: zones)
        case .stationary(true):
            return becameStationary(now: now)
        case .stationary(false):
            guard isStationary else { return TrackingStep() }
            isStationary = false
            pendingArrival = nil
            if var open = stay {
                open.movingSince = now
                stay = open
            }
            return TrackingStep(diagnostics: [
                Self.session("resumed", at: now),
                Self.wake(.motion, at: now)
            ])
        case let .visit(kind, sample):
            var fields = Self.wakeFields(.visit)
            fields["event"] = .string(kind.rawValue)
            var step = TrackingStep(diagnostics: [DiagnosticsEvent(time: sample.timestamp, kind: .wake, fields: fields)])
            let before = stay
            step.points = visit(kind, sample)
            if kind == .left, let before, step.points.first?.event == .left {
                step.diagnostics += Self.earlyClose(
                    before, fixTime: sample.timestamp, cause: "visit", distance: nil, speedKnown: nil)
            }
            return step
        case .blocked(let newBlock):
            guard block != newBlock else { return TrackingStep() }
            block = newBlock
            var event = Self.session("blocked", at: now)
            event.fields["block"] = .string(Self.name(of: newBlock))
            return TrackingStep(diagnostics: [event])
        }
    }

    /// Called when the engine wakes from a zone sleep or leaves its pause region: the new update stream
    /// starts moving. With `now`, an open stay records it as `movingSince`, as `stationary(false)` does,
    /// so the `left` marker is not placed back at the stay's last sighting.
    public mutating func resume(at now: Date? = nil) {
        isStationary = false
        pendingArrival = nil
        if let now, var open = stay {
            open.movingSince = now
            stay = open
        }
    }

    // MARK: Events

    private mutating func becameStationary(now: Date) -> TrackingStep {
        guard !isStationary else { return TrackingStep() }
        isStationary = true
        var step = TrackingStep(diagnostics: [Self.session("paused", at: now)])
        if var open = stay {
            open.movingSince = nil
            stay = open
        } else if let fix = references.latest {
            step.points.append(openStay(at: fix, time: max(now, fix.timestamp)))
        } else {
            pendingArrival = now
        }
        return step
    }

    private mutating func visit(_ kind: PointEvent, _ sample: LocationSample) -> [Point] {
        switch kind {
        case .arrived:
            // A late arrival, older than output already made, describes a stay the stream has moved on from.
            guard stay == nil, lastOutput.map({ sample.timestamp >= $0 }) ?? true else { return [] }
            pendingArrival = nil
            return [openStay(at: sample, time: sample.timestamp)]
        case .left:
            guard let open = stay, sample.timestamp > open.arrivedAt else { return [] }
            let marker = closeStay(at: sample.timestamp)
            spacing = PointSpacing(lastKept: marker)
            return [marker]
        }
    }

    private mutating func handleSample(_ sample: LocationSample, zones: ZoneSet) -> TrackingStep {
        var step = TrackingStep()
        let usable = Self.isUsable(sample)
        if clockWasSetBack(by: sample) {
            step.points = rebaseAfterClockRollback(at: sample, diagnostics: &step.diagnostics)
        }
        step.diagnostics += fixDiagnostics(sample)
        previousSampleTime = sample.timestamp
        var point = Self.point(from: sample)
        let inside = usable && zones.contains(point)
        if let open = stay,
           sample.timestamp < open.arrivedAt || (inside && sample.timestamp == open.arrivedAt) {
            return step
        }
        let speed = speed(of: sample)
        if usable { references.note(sample) }
        point.speed = speed ?? 0

        if usable { step.usableFix = UsableFix(time: sample.timestamp, inside: inside) }
        let carried = step.points
        step.points = []
        if inside {
            step.points = enterZone(point)
            step.sleepZones = zones.circles.filter { ZoneSet(circles: [$0]).contains(point) }
        } else if usable, isStationary, let arrival = pendingArrival {
            pendingArrival = nil
            step.points = [openStay(at: sample, time: max(arrival, sample.timestamp))]
        } else if let open = stay {
            if usable { step.points = stayFix(point, hasSpeed: speed != nil, in: open, diagnostics: &step.diagnostics) }
        } else if !isStationary, speed != nil, point.timestamp > (lastOutput ?? .distantPast),
                  spacing.accept(point), emit(point) {
            step.points = [point]
        }
        step.points = carried + step.points
        return step
    }

    /// The fix is stamped well before the previous fix and before the last output: the clock went back.
    private func clockWasSetBack(by sample: LocationSample) -> Bool {
        guard let previous = previousSampleTime, let last = lastOutput else { return false }
        return sample.timestamp < previous.addingTimeInterval(-Self.clockRollbackSeconds) && sample.timestamp < last
    }

    /// Starts a new segment on the new timeline: an open stay ends at its last sighting on the old one, and
    /// every time reference (output order, spacing, speed, gap) is dropped, so the fixes that follow are
    /// ordered among themselves instead of being compared with times that have not come round again.
    private mutating func rebaseAfterClockRollback(
        at sample: LocationSample, diagnostics: inout [DiagnosticsEvent]
    ) -> [Point] {
        var points: [Point] = []
        if let open = stay {
            points.append(closeStay(at: max(open.arrivedAt, stayLastSeen ?? open.arrivedAt)))
            if isStationary { pendingArrival = sample.timestamp }
        }
        lastOutput = nil
        lastPointSpeed = nil
        previousFixTime = nil
        references = SpeedReferences()
        spacing = PointSpacing()
        diagnostics.append(Self.session("clock_set_back", at: sample.timestamp))
        return points
    }

    /// The `running` and `gap` lines a fix causes.
    private mutating func fixDiagnostics(_ sample: LocationSample) -> [DiagnosticsEvent] {
        var lines: [DiagnosticsEvent] = []
        if block != nil {
            block = nil
            lines.append(Self.session("running", at: sample.timestamp))
        }
        if let previous = previousFixTime, sample.timestamp.timeIntervalSince(previous) >= Self.wakeGapSeconds {
            var fields = Self.wakeFields(.gap)
            fields["gap_s"] = .int(Int(sample.timestamp.timeIntervalSince(previous)))
            lines.append(DiagnosticsEvent(time: sample.timestamp, kind: .wake, fields: fields))
        }
        previousFixTime = max(previousFixTime ?? sample.timestamp, sample.timestamp)
        return lines
    }

    /// A usable fix during an open stay: within the radius it only updates the last sighting; away
    /// from it while not stationary it closes the stay, and the fix follows the `left` marker.
    ///
    /// The still signal lags the first steps, so when the fix has a speed the `left` marker is also
    /// placed no later than the time the fix needs to cover its distance from the stay at that speed,
    /// but never before the stay's last sighting or its arrival. Otherwise the first edge of the trip
    /// would jump tens of metres in a second.
    private mutating func stayFix(
        _ point: Point, hasSpeed: Bool, in open: Stay, diagnostics: inout [DiagnosticsEvent]
    ) -> [Point] {
        let distance = point.distance(to: Self.marker(.left, at: open.arrivedAt, place: open))
        let away = distance > Self.stayRadiusMetres
        guard away else {
            stayLastSeen = max(stayLastSeen ?? point.timestamp, point.timestamp)
            return []
        }
        guard !isStationary, point.timestamp > open.arrivedAt else { return [] }
        let seen = [open.movingSince, stayLastSeen].compactMap { $0 }.max() ?? point.timestamp
        var leftTime = min(seen, point.timestamp - Self.timestampStep)
        if hasSpeed {
            let travel = distance / max(point.speed, 1)
            let earliest = max(open.arrivedAt, stayLastSeen ?? .distantPast)
            leftTime = min(leftTime, max(earliest, point.timestamp.addingTimeInterval(-travel)))
        }
        let left = closeStay(at: leftTime)
        diagnostics += Self.earlyClose(
            open, fixTime: point.timestamp, cause: "fix", distance: distance, speedKnown: hasSpeed)
        spacing = PointSpacing(lastKept: left)
        guard hasSpeed, emit(point) else { return [left] }
        spacing = PointSpacing(lastKept: point)
        return [left, point]
    }

    /// The fix lies inside a zone: close any stay just before it, then emit the fix itself.
    private mutating func enterZone(_ point: Point) -> [Point] {
        pendingArrival = nil
        var points: [Point] = []
        if stay != nil { points.append(closeStay(at: point.timestamp - Self.timestampStep)) }
        if emit(point) {
            spacing = PointSpacing(lastKept: point)
            points.append(point)
        }
        return points
    }

    // MARK: Markers

    private mutating func openStay(at sample: LocationSample, time: Date) -> Point {
        let stamp = stamped(time)
        let place = Stay(
            latitude: sample.latitude, longitude: sample.longitude, altitude: sample.altitude,
            horizontalAccuracy: sample.horizontalAccuracy, utcOffsetMinutes: sample.utcOffsetMinutes,
            arrivedAt: stamp)
        stay = place
        stayLastSeen = nil
        lastOutput = stamp
        return Self.marker(.arrived, at: stamp, place: place)
    }

    private mutating func closeStay(at time: Date) -> Point {
        guard let place = stay else { preconditionFailure("closeStay needs an open stay") }
        let stamp = stamped(time)
        let point = Self.marker(.left, at: stamp, place: place)
        stay = nil
        stayLastSeen = nil
        lastOutput = stamp
        return point
    }

    static func marker(_ event: PointEvent, at time: Date, place: Stay) -> Point {
        Point(
            timestamp: time, utcOffsetMinutes: place.utcOffsetMinutes,
            latitude: place.latitude, longitude: place.longitude, altitude: place.altitude,
            horizontalAccuracy: place.horizontalAccuracy, speed: 0, course: -1, source: .phone, event: event)
    }

    /// `time`, moved forward to just after the previous output when it is not later.
    private func stamped(_ time: Date) -> Date {
        guard let last = lastOutput, time <= last else { return time }
        return last.addingTimeInterval(Self.timestampStep)
    }

    /// Records `point` as the last output unless that would break timestamp order.
    private mutating func emit(_ point: Point) -> Bool {
        guard point.timestamp > (lastOutput ?? .distantPast) else { return false }
        lastOutput = point.timestamp
        lastPointSpeed = (point.timestamp, point.speed)
        return true
    }

    // MARK: Helpers

    /// The fix's own speed, else a derived one (`SpeedReferences`); nil when neither is known.
    private func speed(of sample: LocationSample) -> Double? {
        sample.speed >= 0 ? sample.speed : references.derivedSpeed(for: sample, previous: lastPointSpeed)
    }

    static func isUsable(_ sample: LocationSample) -> Bool {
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
