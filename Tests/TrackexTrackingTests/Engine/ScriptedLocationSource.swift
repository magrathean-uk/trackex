import Foundation
import Synchronization
import TrackexCore
@testable import TrackexTracking

/// A scripted `LocationSampleSource`: yields its events in order, then finishes the stream unless
/// `holdsOpen` is set. Records the calls the engine makes, in order.
final class ScriptedLocationSource: LocationSampleSource {
    enum Call: Equatable { case authorization, beginSessions, updates, invalidate }

    let events: [LocationEvent]
    let holdsOpen: Bool
    let grant: LocationAuthorization
    private let log = Mutex<[Call]>([])

    init(_ events: [LocationEvent], holdsOpen: Bool = false, authorization: LocationAuthorization = .always) {
        self.events = events
        self.holdsOpen = holdsOpen
        self.grant = authorization
    }

    var calls: [Call] { log.withLock { $0 } }

    func note(_ call: Call) { log.withLock { $0.append(call) } }

    func authorization() -> LocationAuthorization {
        note(.authorization)
        return grant
    }

    @MainActor
    func beginSessions() -> any LocationSessionHandle {
        note(.beginSessions)
        return ScriptedSessions(source: self)
    }

    func updates() -> AsyncStream<LocationEvent> {
        note(.updates)
        let (stream, continuation) = AsyncStream.makeStream(of: LocationEvent.self)
        for event in events { continuation.yield(event) }
        if !holdsOpen { continuation.finish() }
        return stream
    }

    func waitUntilOutside(_ zones: [ZoneCircle]) async throws {}
}

@MainActor
final class ScriptedSessions: LocationSessionHandle {
    let source: ScriptedLocationSource
    init(source: ScriptedLocationSource) { self.source = source }
    func invalidate() { source.note(.invalidate) }
}

final class RecordingDiagnostics: DiagnosticsLog {
    private let lines = Mutex<[DiagnosticsEvent]>([])
    func record(_ event: DiagnosticsEvent) { lines.withLock { $0.append(event) } }
    var events: [DiagnosticsEvent] { lines.withLock { $0 } }
    func events(_ kind: DiagnosticsKind) -> [DiagnosticsEvent] { events.filter { $0.kind == kind } }
    func states() -> [String] {
        events(.session).compactMap { if case .string(let s) = $0.fields["state"] { s } else { nil } }
    }
}

final class PointCollector: Sendable {
    private let points = Mutex<[Point]>([])
    func add(_ batch: [Point]) { points.withLock { $0.append(contentsOf: batch) } }
    var all: [Point] { points.withLock { $0 } }
}

/// Synthetic fixes along a meridian; no real places.
enum Fix {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)
    static let metresPerDegree = Contract.earthRadiusMetres * .pi / 180

    static func sample(
        at seconds: TimeInterval, north metres: Double, accuracy: Double = 5, speed: Double = 3
    ) -> LocationSample {
        LocationSample(
            timestamp: start.addingTimeInterval(seconds), utcOffsetMinutes: 60,
            latitude: 10 + metres / metresPerDegree, longitude: 20, altitude: 100,
            horizontalAccuracy: accuracy, speed: speed, course: 0)
    }

    static func event(
        at seconds: TimeInterval, north metres: Double, accuracy: Double = 5, speed: Double = 3
    ) -> LocationEvent {
        .sample(sample(at: seconds, north: metres, accuracy: accuracy, speed: speed))
    }
}
