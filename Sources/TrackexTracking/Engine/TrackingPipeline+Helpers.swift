import Foundation
import TrackexCore

/// The pipeline's stateless helpers: usability, point conversion and the diagnostics lines.
extension TrackingPipeline {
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
