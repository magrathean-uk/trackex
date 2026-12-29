import Foundation
import TrackexCore

/// Phone side: publishes the whole interface 7 context to the watch on every launch and whenever
/// the zones, threshold or acknowledgement change, plus a heartbeat on a timer.
public final class ContextPublisher: @unchecked Sendable {
    public let publisher: PhoneContextPublisher
    private let zoneStore: any ZoneStoring
    private let settings: HeartbeatSettingsStore
    private let lock = NSLock()
    private var tasks: [Task<Void, Never>] = []
    private var heartbeat: Task<Void, Never>?
    /// Returns once the zones are settled (DEC-055, DEC-061); no context goes out before it, so the watch keeps
    /// its own exclusions instead of receiving an empty list.
    private let restored: @Sendable () async -> Void
    /// Set once the launch context (with the settled zones) went out; the heartbeat and settings edits wait for it.
    private var zonesPublished = false
    private let failures: ContextFailureLog

    public init(
        zoneStore: any ZoneStoring, settings: HeartbeatSettingsStore, restored: (@Sendable () async -> Void)? = nil,
        diagnostics: (any DiagnosticsLog)? = nil,
        send: @escaping PhoneContextPublisher.Send
    ) {
        self.zoneStore = zoneStore
        self.restored = restored ?? {}
        // Without a zone wait (tests) the heartbeat and settings edits publish from the start.
        zonesPublished = restored == nil
        self.settings = settings
        failures = ContextFailureLog(diagnostics: diagnostics)
        let live = LivePhoneContext(store: settings)
        let initial = settings.current
        publisher = PhoneContextPublisher(
            staleAfterSeconds: initial.staleAfterSeconds, configVersion: initial.configVersion,
            send: { try await send(live.rebuild($0)) })
    }

    /// Call once per process launch: sends the stored zones and ack, then follows zone edits. `unless` leaves out a first
    /// context that another launch path has just sent or tried (`LaunchContext`).
    public func launch(ack: WatchAck?, unless: @escaping @Sendable (PhoneContext) -> Bool = { _ in false }) {
        let publisher = publisher, store = zoneStore, restored = restored, failures = failures
        let zoneTask = Task { [weak self] in
            // Never before the launch restore: an empty list would wake the watch's GPS inside a zone (DEC-055).
            await restored()
            guard !Task.isCancelled else { return }
            // The first value from `updates()` is the stored set, so launch publishes it with the ack in one context.
            // As on the receiver's launch path, the zone generation is read before that snapshot: a zone update
            // published meanwhile (such as a deletion the receiver's launch read later) wins over it (issue 46).
            let asOf = await publisher.zonesGeneration
            var first = true
            for await edited in store.updates() {
                let circles = edited.map(\.circle)
                if first {
                    first = false
                    await failures.attempt { try await publisher.launch(zones: circles, ack: ack, zonesAsOf: asOf, unless: unless) }
                    await Self.settleLaunchZones(circles, publisher: publisher, store: store, failures: failures)
                    self?.markPublished()
                } else {
                    await failures.attempt { try await publisher.setZones(circles) }
                }
            }
        }
        lock.withLock { tasks.append(zoneTask) }
        restartHeartbeat()
    }

    /// A dropped launch snapshot is not known to be the older one (the update that won may have been read
    /// before it), so while the held zones differ from it the store is read again under a fresh generation.
    private static func settleLaunchZones(
        _ snapshot: [ZoneCircle], publisher: PhoneContextPublisher, store: any ZoneStoring, failures: ContextFailureLog
    ) async {
        var expected = snapshot
        for _ in 0..<3 {
            guard await publisher.current().zones != expected else { return }
            let asOf = await publisher.zonesGeneration
            guard let fresh = try? await store.zones().map(\.circle) else { return }
            expected = fresh
            if await publisher.current().zones == fresh { return }
            await failures.attempt { try await publisher.launch(zones: fresh, zonesAsOf: asOf) }
        }
    }

    /// A Diagnostics edit publishes immediately; every send also reads the live controls to keep retries current.
    public func settingsChanged() {
        let publisher = publisher, failures = failures
        if published { Task { await failures.attempt { try await publisher.publish() } } }
        restartHeartbeat()
    }

    private func restartHeartbeat() {
        let publisher = publisher, failures = failures
        let interval = Duration.seconds(settings.current.heartbeatSeconds)
        lock.withLock {
            heartbeat?.cancel()
            heartbeat = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: interval) } catch { return }
                    guard let self else { return }
                    guard self.published else { continue }
                    await failures.attempt { try await publisher.publish() }
                }
            }
        }
    }

    private var published: Bool { lock.withLock { zonesPublished } }

    private func markPublished() { lock.withLock { zonesPublished = true } }

    public func stop() {
        lock.withLock { tasks.forEach { $0.cancel() }; tasks = []; heartbeat?.cancel(); heartbeat = nil }
    }
}

/// Runs each publish and notes in the diagnostic log when they start to fail and when they work again. While no
/// context goes out the watch counts the iPhone as absent, and neither screen says why. The heartbeat retries for as
/// long as it fails, so only the first failure of a run is written, by the error's type, never a coordinate.
public final class ContextFailureLog: @unchecked Sendable {
    private let diagnostics: (any DiagnosticsLog)?
    private let lock = NSLock()
    private var failing = false

    public init(diagnostics: (any DiagnosticsLog)?) {
        self.diagnostics = diagnostics
    }

    public func attempt(_ publish: @Sendable () async throws -> PhoneContext) async {
        do {
            _ = try await publish()
            if changed(toFailing: false) { record(["event": .string("watch_context_restored")]) }
        } catch is CancellationError {
            return
        } catch {
            guard changed(toFailing: true) else { return }
            record(["event": .string("watch_context_failed"), "error": .string(String(describing: type(of: error)))])
        }
    }

    private func changed(toFailing now: Bool) -> Bool {
        lock.withLock {
            defer { failing = now }
            return failing != now
        }
    }

    private func record(_ fields: [String: DiagnosticsValue]) {
        diagnostics?.record(DiagnosticsEvent(kind: .transfer, fields: fields))
    }
}
