import Foundation
import Synchronization
import TrackexCore
import TrackexTracking

/// Location delivered while the store opens (a long migration after an update can take many seconds on an older
/// iPhone). On every launch while recording is enabled (Location answered with access, sample data off), whether
/// a relaunch for a location event, a Watch transfer or the owner opening the app, `ShellLauncher` takes one
/// update stream at once, and with Always the sessions too, before the store is ready, so the process keeps
/// running in the background and nothing the phone reports in the meantime is lost. Every event is held in
/// memory with the time it arrived, at most `capacity` of them (the oldest give way, counted in `overflow`),
/// until the engine opens its first recording: its first `beginSessions` takes these sessions and its first
/// `updates()` this stream, whose held events it replays first, in order and at their own times, so they pass
/// through the normal pipeline, zone rules, explicit stop, zone sleep and sample mode exactly as they would have
/// live. When the early stream ended before the hand-over (Core Location gave up its restarts), the engine gets
/// the held events and a new stream. When the launch does not start a recording (stopped, held for zones,
/// Location never answered), `release` ends the sessions and discards the held events.
///
/// The hold is volatile: if the process dies before the store opens, the held events are lost, as they were
/// when a launch was killed before this existed.
final class EarlyLocationCapture: Sendable {
    static let capacity = 50_000

    private struct State {
        var held: [HeldLocationEvent] = []
        var start = 0
        var dropped = 0
        /// The engine's stream once it adopted the capture; events then go straight to it.
        var target: AsyncStream<LocationEvent>.Continuation?
        var adopted = false
        var released = false
        /// The early stream finished on its own.
        var ended = false
        var targetDropped = 0

        var count: Int { held.count - start }

        mutating func append(_ event: HeldLocationEvent, capacity: Int) {
            if count >= capacity {
                start += 1
                dropped += 1
            }
            held.append(event)
            // Reclaims the given-way prefix now and then instead of shifting the array on every event.
            if start > capacity / 2 {
                held.removeFirst(start)
                start = 0
            }
        }

        mutating func drain() -> [HeldLocationEvent] {
            let events = Array(held[start...])
            held = []
            start = 0
            return events
        }
    }

    private let state = Mutex(State())
    private let base: LocationSubscription
    private let capacity: Int
    private let clock: @Sendable () -> Date
    @MainActor private var sessions: (any LocationSessionHandle)?

    /// Begins the stream of `source` now, and its sessions when `sessions` is true. `clock` stamps each event as
    /// it arrives: the engine's own clock.
    @MainActor
    init(
        source: any LocationSampleSource, sessions takesSessions: Bool = true,
        capacity: Int = EarlyLocationCapture.capacity, clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.capacity = capacity
        self.clock = clock
        sessions = takesSessions ? source.beginSessions() : nil
        base = source.updates()
        let stream = base.stream
        Task.detached { [weak self] in
            for await event in stream { self?.deliver(event) }
            self?.producerEnded()
        }
    }

    /// Events held for the engine now.
    var heldCount: Int { state.withLock { $0.count } }
    /// True once the early stream finished on its own.
    var streamEnded: Bool { state.withLock { $0.ended } }
    /// Events that gave way because the hold was full, plus any the engine's stream dropped.
    var overflow: Int { state.withLock { $0.dropped + $0.targetDropped } + base.overflow() }

    private func deliver(_ event: LocationEvent) {
        let time = clock()
        state.withLock { state in
            if let target = state.target {
                if case .dropped = target.yield(event) { state.targetDropped += 1 }
            } else if !state.released {
                state.append(HeldLocationEvent(event, receivedAt: time), capacity: capacity)
            }
        }
    }

    private func producerEnded() {
        state.withLock { state in
            state.ended = true
            state.target?.finish()
        }
    }

    /// The engine's first `beginSessions`: the sessions taken at launch, once.
    @MainActor
    func adoptSessions() -> (any LocationSessionHandle)? {
        defer { sessions = nil }
        return sessions
    }

    /// The engine's first `updates()`: the held events to replay, then this stream; nil once adopted or released.
    /// When this stream already ended, the held events come with a new stream from `fresh` instead, so the
    /// recording does not wait on a stream that will never deliver again.
    func adoptStream(fresh: () -> LocationSubscription) -> LocationSubscription? {
        let (stream, continuation) = AsyncStream.makeStream(
            of: LocationEvent.self, bufferingPolicy: .bufferingNewest(capacity + 512))
        let taken = state.withLock { state -> (held: [HeldLocationEvent], ended: Bool)? in
            guard !state.adopted, !state.released else { return nil }
            state.adopted = true
            if !state.ended { state.target = continuation }
            return (state.drain(), state.ended)
        }
        guard let taken else { return nil }
        let early = base
        guard !taken.ended else {
            continuation.finish()
            early.finishProducing()
            let live = fresh()
            return LocationSubscription(
                stream: live.stream, finishProducing: live.finishProducing,
                overflow: { [weak self] in (self?.overflow ?? 0) + live.overflow() }, epoch: live.epoch,
                replay: taken.held)
        }
        continuation.onTermination = { _ in early.finishProducing() }
        return LocationSubscription(
            stream: stream, finishProducing: early.finishProducing, overflow: { [weak self] in self?.overflow ?? 0 },
            epoch: early.epoch, replay: taken.held)
    }

    /// After the launch started (or did not start) its recording: ends whatever the engine did not adopt.
    /// Returns how many held events were discarded.
    @MainActor
    @discardableResult
    func release() -> Int {
        sessions?.invalidate()
        sessions = nil
        let (discarded, adopted) = state.withLock { state -> (Int, Bool) in
            state.released = true
            let count = state.count
            if !state.adopted { _ = state.drain() }
            return (state.adopted ? 0 : count, state.adopted)
        }
        if !adopted { base.finishProducing() }
        return discarded
    }
}

/// The engine's location source: `base`, except that the first sessions and the first stream are the early
/// capture's when the launch took one.
struct EarlyCaptureLocationSource: LocationSampleSource {
    let base: any LocationSampleSource
    let capture: EarlyLocationCapture?

    func authorization() -> LocationAuthorization { base.authorization() }

    @MainActor
    func beginSessions() -> any LocationSessionHandle {
        capture?.adoptSessions() ?? base.beginSessions()
    }

    func updates() -> LocationSubscription {
        capture?.adoptStream { base.updates() } ?? base.updates()
    }

    func waitUntilOutside(_ zones: [ZoneCircle]) async throws {
        try await base.waitUntilOutside(zones)
    }
}

/// The launch's location source, made in `didFinishLaunching` before the store opens so what Core Location reports
/// is heard at once, with its early capture when there is one. `AppModel.make` takes it.
@MainActor
enum LaunchLocation {
    private static var prepared: (source: CoreLocationSampleSource, capture: EarlyLocationCapture?)?
    private static var current: EarlyLocationCapture?

    /// Makes the source and, while recording is enabled (`captures`), starts the early capture, whatever woke
    /// the app. Never asks for access: the sessions, whose Always session could, are taken only with Always;
    /// otherwise the engine begins them later as before.
    static func prepare(defaults: UserDefaults = .standard) {
        guard prepared == nil else { return }
        let source = makeSource()
        let authorization = source.authorization()
        // A reset holds recording until onboarding finishes, even when Location is still granted.
        let held = ShellRouter.recordingHeld(defaults)
        let capture = !held && captures(authorization: authorization, sampleData: defaults.bool(forKey: DemoMode.key))
            ? EarlyLocationCapture(source: source, sessions: authorization == .always) : nil
        prepared = (source, capture)
    }

    /// Whether the launch holds what Core Location reports while the store opens: recording is enabled, that is
    /// Location was answered with some access (the engine starts on every launch then) and sample data is off.
    nonisolated static func captures(authorization: LocationAuthorization, sampleData: Bool) -> Bool {
        guard !sampleData else { return false }
        switch authorization {
        case .always, .whenInUse, .reducedAccuracy: return true
        case .notDetermined, .denied: return false
        }
    }

    /// The prepared source and capture, once; a fresh source when none was prepared.
    static func take() -> (CoreLocationSampleSource, EarlyLocationCapture?) {
        let taken = prepared ?? (makeSource(), nil)
        prepared = nil
        current = taken.capture
        return taken
    }

    /// A reset begins although no model was ever built: what the launch held belongs to what is being erased.
    static func discard() {
        prepared?.capture?.release()
        prepared = nil
    }

    /// Once the model launched: ends what its engine did not adopt and logs what was held and discarded.
    static func settle(log: any DiagnosticsLog) {
        guard let capture = current else { return }
        current = nil
        let discarded = capture.release()
        log.record(DiagnosticsEvent(kind: .session, fields: [
            "state": .string("early_capture"), "discarded": .int(discarded), "overflow": .int(capture.overflow)
        ]))
    }

    private static func makeSource() -> CoreLocationSampleSource {
        AppServices.locationSource(
            authorizationChanged: { authorization in
                Task { @MainActor in
                    ShellLauncher.shared.model?.checkLocationAccess(authorization, trigger: "authorization_change")
                }
            },
            relaunchEvent: { event in Task { @MainActor in ShellLauncher.shared.model?.reviveTracking(event) } })
    }
}
