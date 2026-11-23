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
    /// Returns once the launch zone restore has run (DEC-055); zones are never published before it.
    private let restored: @Sendable () async -> Void

    init(
        zoneStore: any ZoneStoring, settings: PilotSettingsStore, restored: @escaping @Sendable () async -> Void = {},
        send: @escaping PhoneContextPublisher.Send
    ) {
        self.zoneStore = zoneStore
        self.restored = restored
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
        let zoneTask = Task {
            // Never before the launch restore: an empty list would wake the watch's GPS inside a zone (DEC-055).
            await restored()
            // The first value from `updates()` is the stored set, so launch publishes it with the ack in one context.
            var first = true
            for await edited in store.updates() {
                let circles = edited.map(\.circle)
                if first {
                    first = false
                    _ = try? await publisher.launch(zones: circles, ack: ack)
                } else {
                    _ = try? await publisher.setZones(circles)
                }
            }
        }
        lock.withLock { tasks.append(zoneTask) }
        restartHeartbeat()
    }

    /// A Diagnostics edit publishes immediately; every send also reads the live controls to keep retries current.
    func settingsChanged() {
        let publisher = publisher
        Task { _ = try? await publisher.publish() }
        restartHeartbeat()
    }

    private func restartHeartbeat() {
        let publisher = publisher
        let interval = Duration.seconds(settings.current.heartbeatSeconds)
        lock.withLock {
            heartbeat?.cancel()
            heartbeat = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: interval) } catch { return }
                    _ = try? await publisher.publish()
                }
            }
        }
    }

    func stop() {
        lock.withLock { tasks.forEach { $0.cancel() }; tasks = []; heartbeat?.cancel(); heartbeat = nil }
    }
}
