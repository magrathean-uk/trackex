import Foundation
import Synchronization
import TrackexCore
@testable import TrackexTracking

/// A scripted `LocationSampleSource`. Each `updates()` call yields the next script segment in order,
/// then finishes the stream unless `holdsOpen` is set or later segments remain (a stream the engine
/// stops for a zone sleep stays open until it is closed, as liveUpdates does). Records the calls the
/// engine makes, in order; `updatesCancelled` marks a stream the engine closed (`finishProducing`, the
/// stream-seal acknowledgement). `push` adds events to the newest open stream and `endStream` ends it on
/// its own, as a live stream that gave up.
///
/// Each `waitUntilOutside` call owns its own waiter: `exitZones()` resumes the newest live wait (or the
/// next one), and with `holdsCancelledWaits` a cancelled wait does not return until `releaseCancelled()`.
final class ScriptedLocationSource: LocationSampleSource {
    enum Call: Equatable { case authorization, beginSessions, updates, updatesCancelled, waitUntilOutside([ZoneCircle]), invalidate }

    private struct Wait {
        var id: Int
        var continuation: CheckedContinuation<Void, any Error>?
        var cancelled = false
    }

    private struct Waits {
        var list: [Wait] = []
        var exits = 0
        var next = 0
    }

    let segments: [[LocationEvent]]
    let holdsOpen: Bool
    let grant: LocationAuthorization
    let exitsAtOnce: Bool
    /// Finishes every stream once its segment is delivered, not only the last one.
    let endsEachStream: Bool
    let holdsCancelledWaits: Bool
    /// Events each stream reports as dropped from its full buffer.
    let overflow: Int
    /// Runs in each zone wait just before it registers, to land a cancellation at that moment.
    let beforeWaitRegisters: @Sendable () -> Void
    private let log = Mutex<[Call]>([])
    private let nextSegment = Mutex(0)
    private let waits = Mutex(Waits())
    private let open = Mutex<[AsyncStream<LocationEvent>.Continuation]>([])

    init(
        segments: [[LocationEvent]], holdsOpen: Bool = false, authorization: LocationAuthorization = .always,
        exitsAtOnce: Bool = false, endsEachStream: Bool = false, holdsCancelledWaits: Bool = false,
        overflow: Int = 0, beforeWaitRegisters: @escaping @Sendable () -> Void = {}
    ) {
        self.overflow = overflow
        self.beforeWaitRegisters = beforeWaitRegisters
        self.endsEachStream = endsEachStream
        self.segments = segments
        self.holdsOpen = holdsOpen
        self.grant = authorization
        self.exitsAtOnce = exitsAtOnce
        self.holdsCancelledWaits = holdsCancelledWaits
    }

    convenience init(_ events: [LocationEvent], holdsOpen: Bool = false, authorization: LocationAuthorization = .always) {
        self.init(segments: [events], holdsOpen: holdsOpen, authorization: authorization)
    }

    private let subscriptions = Mutex(0)

    /// Subscriptions made so far: the epoch an unheard event observed now carries.
    var epoch: Int { subscriptions.withLock { $0 } }

    var calls: [Call] { log.withLock { $0 } }
    var updatesCount: Int { calls.filter { $0 == .updates }.count }
    var closedCount: Int { calls.filter { $0 == .updatesCancelled }.count }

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

    func updates() -> LocationSubscription {
        note(.updates)
        let epoch = subscriptions.withLock { value in
            value += 1
            return value
        }
        let index = nextSegment.withLock { value in
            defer { value += 1 }
            return value
        }
        let (stream, continuation) = AsyncStream.makeStream(of: LocationEvent.self)
        let events = index < segments.count ? segments[index] : []
        for event in events { continuation.yield(event) }
        if !holdsOpen, endsEachStream || index >= segments.count - 1 {
            continuation.finish()
        } else {
            open.withLock { $0.append(continuation) }
        }
        let closed = Flag(), overflow = overflow
        return LocationSubscription(stream: stream, finishProducing: { [weak self] in
            guard !closed.isSet else { return }
            closed.set()
            self?.note(.updatesCancelled)
            continuation.finish()
        }, overflow: { overflow }, epoch: epoch)
    }

    /// Adds events to the newest stream (they are dropped once it is closed).
    func push(_ events: LocationEvent...) {
        guard let continuation = open.withLock({ $0.last }) else { return }
        for event in events { continuation.yield(event) }
    }

    /// Ends the newest stream on its own.
    func endStream() {
        open.withLock { $0.last }?.finish()
    }

    func waitUntilOutside(_ zones: [ZoneCircle]) async throws {
        note(.waitUntilOutside(zones))
        if exitsAtOnce { return }
        let id = waits.withLock { state in
            defer { state.next += 1 }
            return state.next
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                beforeWaitRegisters()
                let resumeNow = waits.withLock { state -> Bool? in
                    // Cancelled before it parked: the cancellation handler found nothing to cancel. Read under the
                    // lock, or a cancellation between the check and the registration would leave a live waiter.
                    if Task.isCancelled {
                        guard holdsCancelledWaits else { return false }
                        state.list.append(Wait(id: id, continuation: continuation, cancelled: true))
                        return nil
                    }
                    if state.exits > 0 {
                        state.exits -= 1
                        return true
                    }
                    state.list.append(Wait(id: id, continuation: continuation))
                    return nil
                }
                switch resumeNow {
                case true?: continuation.resume()
                case false?: continuation.resume(throwing: CancellationError())
                case nil: break
                }
            }
        } onCancel: {
            let continuation = waits.withLock { state -> CheckedContinuation<Void, any Error>? in
                guard let index = state.list.firstIndex(where: { $0.id == id }) else { return nil }
                state.list[index].cancelled = true
                if holdsCancelledWaits { return nil }
                defer { state.list.remove(at: index) }
                return state.list[index].continuation
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    /// Delivers the zone exit event to the newest live wait, or to the next one.
    func exitZones() {
        let continuation = waits.withLock { state -> CheckedContinuation<Void, any Error>? in
            guard let index = state.list.lastIndex(where: { !$0.cancelled }) else {
                state.exits += 1
                return nil
            }
            defer { state.list.remove(at: index) }
            return state.list[index].continuation
        }
        continuation?.resume()
    }

    /// Lets every held cancelled wait return.
    func releaseCancelled() {
        let held = waits.withLock { state -> [CheckedContinuation<Void, any Error>] in
            let cancelled = state.list.filter(\.cancelled).compactMap(\.continuation)
            state.list.removeAll(where: \.cancelled)
            return cancelled
        }
        for continuation in held { continuation.resume(throwing: CancellationError()) }
    }

    var isWaiting: Bool { waits.withLock { $0.list.contains { !$0.cancelled } } }
    var heldCancelledWaits: Int { waits.withLock { $0.list.filter(\.cancelled).count } }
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
        let kept = log.withLock { log -> [Point] in
            log.commits.append(Commit(points: points, origin: origin, endOfStream: endOfStream))
            var kept = filter.filter(points, zones: zones, state: &log.filter)
            if endOfStream { kept += filter.finish(zones: zones, state: &log.filter) }
            log.stored += kept
            return kept
        }
        // As the store: the newest real phone fix actually kept, not the newest input.
        let inserted = kept.filter { $0.source == .phone && !$0.synthetic && $0.event == nil }.max { $0.timestamp < $1.timestamp }
        return PointSinkReceipt(stored: kept.count, insertedPhoneFix: origin == .phone ? inserted : nil)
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
/// `locked` stands for the store before first unlock: a load throws and nothing is written until `unlock`.
final class MemoryEngineState: EngineStateStoring {
    struct Locked: Error {}

    private let value: Mutex<EngineSnapshot?>
    private let locked: Mutex<Bool>
    private let lockedWrites = Mutex(0)
    init(_ snapshot: EngineSnapshot? = nil, locked: Bool = false) {
        value = Mutex(snapshot)
        self.locked = Mutex(locked)
    }
    func load() throws -> EngineSnapshot? {
        if locked.withLock({ $0 }) { throw Locked() }
        return value.withLock { $0 }
    }
    func save(_ snapshot: EngineSnapshot) {
        guard !locked.withLock({ $0 }) else {
            lockedWrites.withLock { $0 += 1 }
            return
        }
        value.withLock { $0 = snapshot }
    }
    func unlock() { locked.withLock { $0 = false } }
    /// What is stored, read as the test (never locked).
    var stored: EngineSnapshot? { value.withLock { $0 } }
    /// Saves attempted while locked.
    var writesWhileLocked: Int { lockedWrites.withLock { $0 } }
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
        zonesSettled: @escaping @Sendable () -> Bool = { true }, sink custom: (any PointSink)? = nil
    ) {
        self.source = source
        self.state = state
        self.zones = ScriptedZones(zones)
        sink = RecordingPointSink(zones: zones)
        engine = PhoneTrackingEngine(
            source: source, sink: custom ?? sink, zones: self.zones, diagnostics: diagnostics, state: state,
            pauseRegion: pauseRegion, zonesSettled: zonesSettled, bootTime: { bootTime }, now: { Fix.start })
    }

    /// Starts, waits for the scripted stream to end, and returns the points the sink received.
    func run(launch: LaunchReason = .user) async -> [Point] {
        engine.start(launch: launch)
        await engine.finished()
        return sink.points
    }

    /// Yields until `condition` holds; records an issue when it never does.
    func settle(_ condition: () -> Bool) async {
        await TrackexTrackingTests.settle { condition() }
    }
}
