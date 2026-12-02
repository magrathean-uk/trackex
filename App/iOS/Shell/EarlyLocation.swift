import Foundation
import Synchronization
import TrackexCore
import TrackexTracking

/// Location delivered while the store opens (a long migration after an update can take many seconds on an older
/// iPhone). On a relaunch for a location event, with Always access, `ShellLauncher` takes the sessions and one
/// update stream at once, before the store is ready, so the process keeps running in the background and nothing
/// the phone reports in the meantime is lost. Every event is held in memory, at most `capacity` of them (the
/// oldest give way, counted in `overflow`), until the engine opens its first recording: its first
/// `beginSessions` takes these sessions and its first `updates()` this stream, whose held events come first,
/// so they pass through the normal pipeline, zone rules, explicit stop, zone sleep and sample mode like any
/// live fix. When the launch does not start a recording (stopped, held for zones, Location never answered),
/// `release` ends the sessions and discards the held events.
///
/// The hold is volatile: if the process dies before the store opens, the held events are lost, as they were
/// when a launch was killed before this existed.
final class EarlyLocationCapture: Sendable {
    static let capacity = 50_000

    private struct State {
        var held: [LocationEvent] = []
        var start = 0
        var dropped = 0
        /// The engine's stream once it adopted the capture; events then go straight to it.
        var target: AsyncStream<LocationEvent>.Continuation?
        var adopted = false
        var released = false
        var targetDropped = 0

        var count: Int { held.count - start }

        mutating func append(_ event: LocationEvent, capacity: Int) {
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

        mutating func drain() -> [LocationEvent] {
            let events = Array(held[start...])
            held = []
            start = 0
            return events
        }
    }

    private let state = Mutex(State())
    private let base: LocationSubscription
    private let capacity: Int
    @MainActor private var sessions: (any LocationSessionHandle)?

    /// Begins the sessions and the stream of `source` now.
    @MainActor
    init(source: any LocationSampleSource, capacity: Int = EarlyLocationCapture.capacity) {
        self.capacity = capacity
        sessions = source.beginSessions()
        base = source.updates()
        let stream = base.stream
        Task.detached { [weak self] in
            for await event in stream { self?.deliver(event) }
            self?.finishTarget()
        }
    }

    /// Events held for the engine now.
    var heldCount: Int { state.withLock { $0.count } }
    /// Events that gave way because the hold was full, plus any the engine's stream dropped.
    var overflow: Int { state.withLock { $0.dropped + $0.targetDropped } + base.overflow() }

    private func deliver(_ event: LocationEvent) {
        state.withLock { state in
            if let target = state.target {
                if case .dropped = target.yield(event) { state.targetDropped += 1 }
            } else if !state.released {
                state.append(event, capacity: capacity)
            }
        }
    }

    private func finishTarget() {
        state.withLock { $0.target?.finish() }
    }

    /// The engine's first `beginSessions`: the sessions taken at launch, once.
    @MainActor
    func adoptSessions() -> (any LocationSessionHandle)? {
        defer { sessions = nil }
        return sessions
    }

    /// The engine's first `updates()`: this stream, held events first; nil once adopted or released.
    func adoptStream() -> LocationSubscription? {
        let (stream, continuation) = AsyncStream.makeStream(
            of: LocationEvent.self, bufferingPolicy: .bufferingNewest(capacity + 512))
        let taken = state.withLock { state -> Bool in
            guard !state.adopted, !state.released else { return false }
            state.adopted = true
            for event in state.drain() { continuation.yield(event) }
            state.target = continuation
            return true
        }
        guard taken else { return nil }
        let base = base
        continuation.onTermination = { _ in base.finishProducing() }
        return LocationSubscription(
            stream: stream, finishProducing: base.finishProducing, overflow: { [weak self] in self?.overflow ?? 0 },
            epoch: base.epoch)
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
        capture?.adoptStream() ?? base.updates()
    }

    func waitUntilOutside(_ zones: [ZoneCircle]) async throws {
        try await base.waitUntilOutside(zones)
    }
}

/// The launch's location source, made in `didFinishLaunching` before the store opens so a relaunch for a
/// location event is heard at once, with its early capture when there is one. `AppModel.make` takes it.
@MainActor
enum LaunchLocation {
    private static var prepared: (source: CoreLocationSampleSource, capture: EarlyLocationCapture?)?
    private static var current: EarlyLocationCapture?

    /// Makes the source and, for a relaunch by a location event with Always access, starts the early capture.
    /// Never asks for access: without Always nothing starts here and the engine starts as before.
    static func prepare(reason: LaunchReason) {
        guard prepared == nil else { return }
        let source = makeSource()
        let capture = reason == .location && source.authorization() == .always
            ? EarlyLocationCapture(source: source) : nil
        prepared = (source, capture)
    }

    /// The prepared source and capture, once; a fresh source when none was prepared.
    static func take() -> (CoreLocationSampleSource, EarlyLocationCapture?) {
        let taken = prepared ?? (makeSource(), nil)
        prepared = nil
        current = taken.capture
        return taken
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
