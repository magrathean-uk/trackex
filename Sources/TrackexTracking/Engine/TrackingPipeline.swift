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
    /// The latest usable fix seen within the stay radius. A departure must be newer, also after a relaunch
    /// (#187). The time only, never the position. Nil before a sighting, and in stays saved before this was kept.
    public var lastSeenAt: Date?

    public init(
        latitude: Double, longitude: Double, altitude: Double?, horizontalAccuracy: Double,
        utcOffsetMinutes: Int, arrivedAt: Date, movingSince: Date? = nil,
        lastSeenAt: Date? = nil
    ) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.horizontalAccuracy = horizontalAccuracy
        self.utcOffsetMinutes = utcOffsetMinutes
        self.arrivedAt = arrivedAt
        self.movingSince = movingSince
        self.lastSeenAt = lastSeenAt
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
///   stationary places it. Another arrival signal while the stay is open, a coarse visit
///   arrival and one within its accuracy of a zone emit nothing.
/// - While the stay is open no fix is emitted. It closes with the `left` marker at the stay's position
///   on a visit departure (at its time), or when a usable fix while not stationary lies more than
///   `stayRadiusMetres` from it; that fix is emitted right after the marker, which is stamped at the
///   later of the last `stationary(false)` and the last fix seen within the radius, and, when the fix
///   has a speed, no later than the time that fix needed to cover its distance from the stay (never
///   before the last sighting or the arrival). `stationary(false)` alone does not close it, so Core
///   Location flapping in one place gives no extra markers. A close less than a minute after the
///   arrival logs a `session` `stay_closed_early` line.
///   A visit departure, or a fix inside a zone or beyond the radius, that is no newer than the latest sighting
///   within the radius is ignored.
/// - An `arrived` marker takes the device zone's offset at its own time, when that zone explains the fix's offset.
/// - Markers have speed 0 and unknown course. Output timestamps strictly increase in milliseconds, the
///   precision that is stored (a marker, or a fix right after a marker, is stamped at least 1 ms after the
///   previous output), so no two outputs share an idempotency key.
///
/// Zones: a usable fix inside the given zones closes an open stay, is emitted whatever the spacing (so
/// `ZoneFiltering` can place the rim point; the sink drops the fix itself) and makes the step name the
/// zones that contain it in `sleepZones`. After the sleep the engine calls `resume()`.
///
/// A usable fix outside every zone whose accuracy reaches into one (`ZoneSet.withholds`) is not emitted and places
/// no marker; the next output carries `breakBefore` (`owesBreak`, saved by the engine). It is neither evidence for a
/// zone sleep nor against one. An open stay whose position the zones withhold is forgotten without a marker.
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
    /// The most a marker is moved past the fix that follows it: an arrival and a departure, a step each.
    static let markerShiftMilliseconds: Int64 = 2

    public private(set) var spacing: PointSpacing
    public private(set) var isStationary = false
    public private(set) var block: LocationBlock?
    /// The open still period, if any.
    public internal(set) var stay: Stay?
    /// `stationary(true)` arrived before any usable fix: the time, until a fix places the marker.
    private var pendingArrival: Date?
    /// The recent fixes with usable accuracy: the references for a derived speed and a stay's position.
    private var references = SpeedReferences()
    /// The timestamp of the previous fix of any accuracy, for the `gap` wake.
    private var previousFixTime: Date?
    /// The timestamp of the last emitted point or marker.
    var lastOutput: Date?
    /// Whether the last output was a marker, whose stamp may have been moved past a fix that follows it.
    var lastOutputWasMarker = false
    /// The source millisecond of the last emitted fix, so a repeat of it is never moved forward and sent twice.
    var lastFixKey: Int64?
    /// The last output was a fix inside a zone, so `ZoneFiltering` already owes the break.
    var lastOutputWasInside = false
    /// A fix was withheld since the last output: the next one starts a new segment.
    public internal(set) var owesBreak = false
    /// The time and speed of the last emitted fix point (not a marker), the plausibility reference for
    /// the next derived speed.
    var lastPointSpeed: (time: Date, speed: Double)?
    /// Test hook, nil in the app: called when a speed has to be derived.
    var onSpeedDerivation: (@Sendable () -> Void)?
    /// Resolve daylight-saving changes at an inferred marker's own instant.
    var deviceTimeZone: TimeZone = .autoupdatingCurrent

    public init(spacing: PointSpacing = PointSpacing(), stay: Stay? = nil) {
        self.spacing = spacing
        self.stay = stay
        lastOutput = stay?.arrivedAt
        lastOutputWasMarker = stay != nil
    }

    /// Applies one event. `now` stamps the diagnostics of events that carry no fix; `zones` are the
    /// excluded zones the engine sleeps in.
    public mutating func handle(_ event: LocationEvent, now: Date, zones: ZoneSet = ZoneSet(circles: [])) -> TrackingStep {
        forgetWithheldStay(zones)
        switch event {
        case .sample(let sample):
            return handleSample(sample, zones: zones)
        case .stationary(true):
            return becameStationary(now: now, zones: zones)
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
            step.points = visit(kind, sample, now: now, zones: zones)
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

    /// A zone saved or widened since, or a stay an older build saved: its position is not recorded again.
    private mutating func forgetWithheldStay(_ zones: ZoneSet) {
        guard let open = stay, zones.withholds(Self.marker(.left, at: open.arrivedAt, place: open)) else { return }
        stay = nil
        owesBreak = true
    }

    private mutating func becameStationary(now: Date, zones: ZoneSet) -> TrackingStep {
        guard !isStationary else { return TrackingStep() }
        isStationary = true
        var step = TrackingStep(diagnostics: [Self.session("paused", at: now)])
        if var open = stay {
            open.movingSince = nil
            stay = open
        } else if let fix = references.latest, !zones.withholds(Self.point(from: fix)) {
            step.points.append(openArrival(at: fix, time: max(now, fix.timestamp)))
        } else {
            pendingArrival = now
        }
        return step
    }

    private mutating func visit(_ kind: PointEvent, _ sample: LocationSample, now: Date, zones: ZoneSet) -> [Point] {
        switch kind {
        case .arrived:
            // A late arrival, older than output already made, describes a stay the stream has moved on from.
            guard stay == nil, VisitTimes.isPlausibleArrival(sample.timestamp, after: lastOutput, now: now) else { return [] }
            // A coarse one, or one a zone may hold, places nothing.
            guard Self.isUsable(sample), !zones.withholds(Self.point(from: sample)) else { return [] }
            pendingArrival = nil
            return [openArrival(at: sample, time: sample.timestamp)]
        case .left:
            // A delayed departure no newer than the arrival or the last sighting is stale.
            guard let open = stay, sample.timestamp > max(open.arrivedAt, open.lastSeenAt ?? open.arrivedAt) else { return [] }
            let marker = closeStay(at: sample.timestamp, offset: sample.utcOffsetMinutes)
            spacing = PointSpacing(lastKept: marker)
            return [marker]
        }
    }

    private mutating func handleSample(_ sample: LocationSample, zones: ZoneSet) -> TrackingStep {
        var step = TrackingStep(diagnostics: fixDiagnostics(sample))
        let usable = Self.isUsable(sample)
        var point = Self.point(from: sample)
        let containing = usable ? zones.members(containing: point.coordinate) : []
        let inside = !containing.isEmpty
        let uncertain = usable && !inside && zones.withholds(point)
        if predatesStay(point, inside: inside) { return step }
        // Only a fix that can be sent needs a speed: one inside a zone, or a usable clear one while moving.
        let speed = inside || (usable && !uncertain && !isStationary) ? speed(of: sample, at: point) : nil
        if usable { references.note(sample) }
        point.speed = speed ?? 0

        // An uncertain fix is a usable one, but no evidence of being outside: `inside` with no zones to sleep in
        // leaves a sleep candidate as it is.
        if usable { step.usableFix = UsableFix(time: sample.timestamp, inside: inside || uncertain) }
        if inside {
            step.points = enterZone(point)
            step.sleepZones = containing
        } else if uncertain {
            if !lastOutputWasInside { owesBreak = true }
        } else if usable, isStationary, let arrival = pendingArrival {
            pendingArrival = nil
            step.points = [openArrival(at: sample, time: max(arrival, sample.timestamp))]
        } else if let open = stay {
            if usable { step.points = stayFix(point, hasSpeed: speed != nil, in: open, diagnostics: &step.diagnostics) }
        } else if !isStationary, speed != nil, outputTime(for: point.timestamp) != nil,
                  spacing.accept(point), let sent = emit(point) {
            step.points = [sent]
        }
        return step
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
            stay?.lastSeenAt = max(open.lastSeenAt ?? point.timestamp, point.timestamp)
            return []
        }
        guard !isStationary, point.timestamp > open.arrivedAt else { return [] }
        let seen = [open.movingSince, open.lastSeenAt].compactMap { $0 }.max() ?? point.timestamp
        var leftTime = min(seen, point.timestamp - Self.timestampStep)
        if hasSpeed {
            let travel = distance / max(point.speed, 1)
            let earliest = max(open.arrivedAt, open.lastSeenAt ?? .distantPast)
            leftTime = min(leftTime, max(earliest, point.timestamp.addingTimeInterval(-travel)))
        }
        let left = closeStay(at: leftTime, offset: inferredOffset(at: leftTime, from: point))
        diagnostics += Self.earlyClose(
            open, fixTime: point.timestamp, cause: "fix", distance: distance, speedKnown: hasSpeed)
        spacing = PointSpacing(lastKept: left)
        guard hasSpeed, let sent = emit(point) else { return [left] }
        spacing = PointSpacing(lastKept: sent)
        return [left, sent]
    }

    /// The fix lies inside a zone: close any stay just before it, then emit the fix itself.
    private mutating func enterZone(_ point: Point) -> [Point] {
        pendingArrival = nil
        var points: [Point] = []
        if stay != nil {
            let time = point.timestamp - Self.timestampStep
            points.append(closeStay(at: time, offset: inferredOffset(at: time, from: point)))
        }
        if let sent = emit(point) {
            spacing = PointSpacing(lastKept: sent)
            points.append(sent)
            lastOutputWasInside = true
        }
        return points
    }

    // MARK: Helpers

    /// The fix's own speed, else a derived one (`SpeedReferences`); nil when neither is known.
    private mutating func speed(of sample: LocationSample, at point: Point) -> Double? {
        if sample.speed >= 0 { return sample.speed }
        onSpeedDerivation?()
        return references.derivedSpeed(at: point, previous: lastPointSpeed)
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
