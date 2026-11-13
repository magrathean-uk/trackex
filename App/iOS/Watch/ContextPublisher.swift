import Foundation
import TrackexCore
import TrackexWatchSync

/// Phone side: publishes the whole interface 7 context to the watch on every launch and whenever
/// the zones, mode, threshold or acknowledgement change, plus a heartbeat on a timer.
final class ContextPublisher: @unchecked Sendable {
    let publisher: PhoneContextPublisher
    private let zoneStore: any ZoneStoring
    private let lock = NSLock()
    private var tasks: [Task<Void, Never>] = []

    init(zoneStore: any ZoneStoring, link: WatchConnectivityLink, mode: WatchMode, staleAfterSeconds: Int, configVersion: Int) {
        self.zoneStore = zoneStore
        publisher = PhoneContextPublisher(
            mode: mode, staleAfterSeconds: staleAfterSeconds, configVersion: configVersion,
            send: { try link.send($0) })
    }

    /// Call once per process launch: sends the stored zones and ack, then follows zone edits.
    func launch(ack: WatchAck?, heartbeatEvery interval: Duration = .seconds(60)) {
        let publisher = publisher, store = zoneStore
        let zoneTask = Task {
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
        let beat = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                _ = try? await publisher.publish()
            }
        }
        lock.withLock { tasks += [zoneTask, beat] }
    }

    func stop() { lock.withLock { tasks.forEach { $0.cancel() }; tasks = [] } }
}
