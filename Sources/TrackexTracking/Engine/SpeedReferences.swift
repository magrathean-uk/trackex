import Foundation
import TrackexCore

/// The recent fixes with usable accuracy, and the rules for deriving a speed from them when Core
/// Location reports none (TRK-1). A derived speed is the mean speed from a reference fix that is
/// - at least `TrackingPipeline.derivedSpeedMinimumSeconds` and at most
///   `TrackingPipeline.speedReferenceMaxAgeSeconds` before the fix,
/// - farther away than the two fixes' horizontal accuracies added together (closer is noise), and
/// - giving at most `TrackingPipeline.derivedSpeedCeiling`, and no more than
///   `TrackingPipeline.derivedSpeedJump` or `derivedSpeedFactor` times the speed of the previous
///   emitted point, whichever is larger, while that point is under `speedReferenceMaxAgeSeconds` old.
/// The newest reference that passes the first two is used, so slow walking at one fix a second still
/// gets a speed from a fix some seconds back; one that then fails the limits gives no speed.
struct SpeedReferences: Sendable {
    /// The most fixes kept as candidates. A fix less than `thinningSeconds` after the last one kept is not
    /// kept (the interval runs from the last kept fix, so a run of sub-second fixes cannot keep replacing
    /// one slot), so this covers the whole reference window.
    static let limit = 64
    static let thinningSeconds: TimeInterval = 1

    /// The latest usable fix, also a stay's position.
    private(set) var latest: LocationSample?
    /// The latest usable fixes, oldest first.
    private var recent: [LocationSample] = []

    mutating func note(_ sample: LocationSample) {
        if latest.map({ sample.timestamp >= $0.timestamp }) ?? true {
            latest = sample
        }
        recent.removeAll { sample.timestamp.timeIntervalSince($0.timestamp) > TrackingPipeline.speedReferenceMaxAgeSeconds }
        if let last = recent.last, sample.timestamp.timeIntervalSince(last.timestamp) < Self.thinningSeconds { return }
        recent.append(sample)
        if recent.count > Self.limit { recent.removeFirst(recent.count - Self.limit) }
    }

    /// `previous` is the speed and time of the last emitted point, if any.
    func derivedSpeed(for sample: LocationSample, previous: (time: Date, speed: Double)? = nil) -> Double? {
        let here = TrackingPipeline.point(from: sample)
        for reference in recent.reversed() {
            let seconds = sample.timestamp.timeIntervalSince(reference.timestamp)
            guard seconds >= TrackingPipeline.derivedSpeedMinimumSeconds,
                  seconds <= TrackingPipeline.speedReferenceMaxAgeSeconds else { continue }
            let distance = here.distance(to: TrackingPipeline.point(from: reference))
            guard distance > max(sample.horizontalAccuracy, 0) + max(reference.horizontalAccuracy, 0) else { continue }
            let derived = distance / seconds
            var limit = TrackingPipeline.derivedSpeedCeiling
            if let previous, case let age = sample.timestamp.timeIntervalSince(previous.time),
               age >= 0, age < TrackingPipeline.speedReferenceMaxAgeSeconds {
                limit = min(limit, max(TrackingPipeline.derivedSpeedJump, TrackingPipeline.derivedSpeedFactor * previous.speed))
            }
            return derived <= limit ? derived : nil
        }
        return nil
    }
}

extension TrackingPipeline {
    /// The `stay_closed_early` line when a stay closed less than `earlyCloseSeconds` after it opened,
    /// so a stay that opens and closes at once can be traced. Distances and ages only, no places.
    static func earlyClose(
        _ open: Stay, fixTime: Date, cause: String, distance: Double?, speedKnown: Bool?
    ) -> [DiagnosticsEvent] {
        let age = fixTime.timeIntervalSince(open.arrivedAt)
        guard age < earlyCloseSeconds else { return [] }
        var fields: [String: DiagnosticsValue] = [
            "state": .string("stay_closed_early"), "cause": .string(cause), "stay_age_s": .double(age.rounded())
        ]
        if let distance { fields["distance_m"] = .double(distance.rounded()) }
        if let speedKnown { fields["speed_known"] = .bool(speedKnown) }
        return [DiagnosticsEvent(time: fixTime, kind: .session, fields: fields)]
    }
}
