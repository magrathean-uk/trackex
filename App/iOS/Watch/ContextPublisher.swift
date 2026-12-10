import Foundation
import TrackexCore
import TrackexWatchSync

/// Phone side: publishes the whole interface 7 context to the watch on every launch and whenever
/// the zones, threshold or acknowledgement change, plus a heartbeat on a timer.
final class ContextPublisher: @unchecked Sendable {
    let publisher: PhoneContextPublisher
    private let zoneStore: any ZoneStoring
    private let settings: PilotSettingsStore
    private let lock = NSLock()
    private var tasks: [Task<Void, Never>] = []
    private var heartbeat: Task<Void, Never>?
    /// Returns once the zones are settled (DEC-055, DEC-061); no context goes out before it, so the watch keeps
    /// its own exclusions instead of receiving an empty list.
    private let restored: @Sendable () async -> Void
    /// Set once the launch context (with the settled zones) went out; the heartbeat and settings edits wait for it.
    private var zonesPublished = false

    init(
        zoneStore: any ZoneStoring, settings: PilotSettingsStore, restored: (@Sendable () async -> Void)? = nil,
        send: @escaping PhoneContextPublisher.Send
    ) {
        self.zoneStore = zoneStore
        self.restored = restored ?? {}
        // Without a zone wait (tests) the heartbeat and settings edits publish from the start.
        zonesPublished = restored == nil
        self.settings = settings
        let live = LivePilotContext(store: settings)
        let initial = settings.current
        publisher = PhoneContextPublisher(
            staleAfterSeconds: initial.staleAfterSeconds, configVersion: initial.configVersion,
            send: { try await send(live.rebuild($0)) })
    }

    /// Call once per process launch: sends the stored zones and ack, then follows zone edits.
    func launch(ack: WatchAck?) {
        let publisher = publisher, store = zoneStore, restored = restored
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
                    _ = try? await publisher.launch(zones: circles, ack: ack, zonesAsOf: asOf)
                    await Self.settleLaunchZones(circles, publisher: publisher, store: store)
                    self?.markPublished()
                } else {
                    _ = try? await publisher.setZones(circles)
                }
            }
        }
        lock.withLock { tasks.append(zoneTask) }
        restartHeartbeat()
    }

    /// A dropped launch snapshot is not known to be the older one (the update that won may have been read
    /// before it), so while the held zones differ from it the store is read again under a fresh generation.
    private static func settleLaunchZones(_ snapshot: [ZoneCircle], publisher: PhoneContextPublisher, store: any ZoneStoring) async {
        var expected = snapshot
        for _ in 0..<3 {
            guard await publisher.current().zones != expected else { return }
            let asOf = await publisher.zonesGeneration
            guard let fresh = try? await store.zones().map(\.circle) else { return }
            expected = fresh
            if await publisher.current().zones == fresh { return }
            _ = try? await publisher.launch(zones: fresh, zonesAsOf: asOf)
        }
    }

    /// A Diagnostics edit publishes immediately; every send also reads the live controls to keep retries current.
    func settingsChanged() {
        let publisher = publisher
        if published { Task { _ = try? await publisher.publish() } }
        restartHeartbeat()
    }

    private func restartHeartbeat() {
        let publisher = publisher
        let interval = Duration.seconds(settings.current.heartbeatSeconds)
        lock.withLock {
            heartbeat?.cancel()
            heartbeat = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: interval) } catch { return }
                    guard let self else { return }
                    guard self.published else { continue }
                    _ = try? await publisher.publish()
                }
            }
        }
    }

    private var published: Bool { lock.withLock { zonesPublished } }

    private func markPublished() { lock.withLock { zonesPublished = true } }

    func stop() {
        lock.withLock { tasks.forEach { $0.cancel() }; tasks = []; heartbeat?.cancel(); heartbeat = nil }
    }
}
