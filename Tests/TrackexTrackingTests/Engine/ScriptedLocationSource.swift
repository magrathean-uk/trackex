import Foundation
import Synchronization
import TrackexCore
@testable import TrackexTracking

/// A scripted `LocationSampleSource`. Each `updates()` call yields the next script segment in order,
/// then finishes the stream unless `holdsOpen` is set or later segments remain (a stream the engine
/// stops for a zone sleep stays open until cancelled, as liveUpdates does). Records the calls the
/// engine makes, in order; `updatesCancelled` marks a stream the engine stopped.
///
/// `waitUntilOutside` records its zones and suspends until `exitZones()`, unless `exitsAtOnce` is set.
final class ScriptedLocationSource: LocationSampleSource {
    enum Call: Equatable { case authorization, beginSessions, updates, updatesCancelled, waitUntilOutside([ZoneCircle]), invalidate }

    let segments: [[LocationEvent]]
    let holdsOpen: Bool
    let grant: LocationAuthorization
    let exitsAtOnce: Bool
    /// Finishes every stream once its segment is delivered, not only the last one.
    let endsEachStream: Bool
    private let log = Mutex<[Call]>([])
    private let nextSegment = Mutex(0)
    private let waiter = Mutex<(continuation: CheckedContinuation<Void, any Error>?, exits: Int)>((nil, 0))

    init(
        segments: [[LocationEvent]], holdsOpen: Bool = false, authorization: LocationAuthorization = .always,
        exitsAtOnce: Bool = false, endsEachStream: Bool = false
    ) {
        self.endsEachStream = endsEachStream
        self.segments = segments
        self.holdsOpen = holdsOpen
        self.grant = authorization
        self.exitsAtOnce = exitsAtOnce
    }

    convenience init(_ events: [LocationEvent], holdsOpen: Bool = false, authorization: LocationAuthorization = .always) {
        self.init(segments: [events], holdsOpen: holdsOpen, authorization: authorization)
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
        let index = nextSegment.withLock { value in
            defer { value += 1 }
            return value
        }
        let (stream, continuation) = AsyncStream.makeStream(of: LocationEvent.self)
        continuation.onTermination = { [weak self] termination in
            if case .cancelled = termination { self?.note(.updatesCancelled) }
        }
        let events = index < segments.count ? segments[index] : []
        for event in events { continuation.yield(event) }
        if !holdsOpen, endsEachStream || index >= segments.count - 1 { continuation.finish() }
        return stream
    }

    func waitUntilOutside(_ zones: [ZoneCircle]) async throws {
        note(.waitUntilOutside(zones))
        if exitsAtOnce { return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let resumeNow = waiter.withLock { state -> Bool in
                    if state.exits > 0 {
                        state.exits -= 1
                        return true
                    }
                    state.continuation = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            let continuation = waiter.withLock { state in
                defer { state.continuation = nil }
                return state.continuation
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    /// Delivers the zone exit event to the current (or the next) `waitUntilOutside`.
    func exitZones() {
        let continuation = waiter.withLock { state in
            defer { state.continuation = nil }
            if state.continuation == nil { state.exits += 1 }
            return state.continuation
        }
        continuation?.resume()
    }

    var isWaiting: Bool { waiter.withLock { $0.continuation != nil } }
}

@MainActor
final class ScriptedSessions: LocationSessionHandle {
    let source: ScriptedLocationSource
    init(source: ScriptedLocationSource) { self.source = source }
    func invalidate() { source.note(.invalidate) }
}

/// A `PointSink` that records every commit, and also runs each one through the real `ZoneFilter` with
/// a carried `ZoneFilterState` as `GRDBPointSink` does (`finish` on `endOfStream`), so `stored` is what
/// the store would keep for the phone stream.
final class RecordingPointSink: PointSink {
    struct Commit: Equatable {
        var points: [Point]
        var origin: PointOrigin
        var endOfStream: Bool
    }

    private struct Log {
        var commits: [Commit] = []
        var stored: [Point] = []
        var filter = ZoneFilterState()
    }

    let zones: [ZoneCircle]
    private let log = Mutex(Log())
    let failures = Mutex(0)

    init(zones: [ZoneCircle] = []) { self.zones = zones }

    var commits: [Commit] { log.withLock { $0.commits } }
    var points: [Point] { commits.flatMap(\.points) }
    /// The zone-filtered output: rim points in, inside fixes out, the last point held until it is known.
    var stored: [Point] { log.withLock { $0.stored } }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        let fail = failures.withLock { count -> Bool in
            guard count > 0 else { return false }
            count -= 1
            return true
        }
        if fail { throw ScriptedFailure() }
        let filter = ZoneFilter()
        log.withLock { log in
            log.commits.append(Commit(points: points, origin: origin, endOfStream: endOfStream))
            log.stored += filter.filter(points, zones: zones, state: &log.filter)
            if endOfStream { log.stored += filter.finish(zones: zones, state: &log.filter) }
        }
        return PointSinkReceipt(stored: points.count)
    }

    func ackedSeq(installID: UUID) async throws -> Int { 0 }
}

struct ScriptedFailure: Error {}

/// A fixed zone list; `updates()` emits it and stays open until cancelled.
final class ScriptedZones: ZoneStoring {
    let list: [Zone]

    init(_ circles: [ZoneCircle] = []) {
        list = circles.enumerated().map { index, circle in
            Zone(id: UUID(uuidString: "00000000-0000-0000-0000-00000000000\(index % 10)")!, name: "zone \(index)", circle: circle)
        }
    }

    func zones() async throws -> [Zone] { list }
    func save(_ zone: Zone) async throws {}
    func remove(id: UUID) async throws {}
    func updates() -> AsyncStream<[Zone]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [Zone].self)
        continuation.yield(list)
        return stream
    }
}

/// `EngineStateStoring` in memory, shared between the engines of one test like `UserDefaults`.
final class MemoryEngineState: EngineStateStoring {
    private let value: Mutex<EngineSnapshot?>
    init(_ snapshot: EngineSnapshot? = nil) { value = Mutex(snapshot) }
    func load() -> EngineSnapshot? { value.withLock { $0 } }
    func save(_ snapshot: EngineSnapshot) { value.withLock { $0 = snapshot } }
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

/// Synthetic fixes along a meridian; no real places.
enum Fix {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)
    static let metresPerDegree = Contract.earthRadiusMetres * .pi / 180
    static let bootTime: TimeInterval = 1_799_000_000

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

    static func time(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    /// A zone centred `metres` north of the track's origin.
    static func zone(north metres: Double, radius: Double) -> ZoneCircle {
        ZoneCircle(centre: Coordinate(latitude: 10 + metres / metresPerDegree, longitude: 20), radiusMetres: radius)
    }
}

/// Builds an engine over scripted parts; the tests read the parts back.
@MainActor
struct EngineRig {
    let source: ScriptedLocationSource
    let sink: RecordingPointSink
    let diagnostics = RecordingDiagnostics()
    let state: MemoryEngineState
    let zones: ScriptedZones
    let engine: PhoneTrackingEngine

    init(
        _ source: ScriptedLocationSource, zones: [ZoneCircle] = [], state: MemoryEngineState = MemoryEngineState(),
        bootTime: TimeInterval = Fix.bootTime, pauseRegion: (any PauseRegionMonitoring)? = nil,
        zonesSettled: @escaping @Sendable () -> Bool = { true }
    ) {
        self.source = source
        self.state = state
        self.zones = ScriptedZones(zones)
        sink = RecordingPointSink(zones: zones)
        engine = PhoneTrackingEngine(
            source: source, sink: sink, zones: self.zones, diagnostics: diagnostics, state: state,
            pauseRegion: pauseRegion, zonesSettled: zonesSettled, bootTime: { bootTime }, now: { Fix.start })
    }

    /// Starts, waits for the scripted stream to end, and returns the points the sink received.
    func run(launch: LaunchReason = .user) async -> [Point] {
        engine.start(launch: launch)
        await engine.finished()
        return sink.points
    }

    /// Yields until `condition` holds; fails the test after many rounds.
    func settle(_ condition: () -> Bool) async {
        for _ in 0..<10_000 where !condition() { await Task.yield() }
    }
}
