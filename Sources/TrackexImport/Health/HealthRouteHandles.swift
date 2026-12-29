import Foundation
import Synchronization

/// The route objects a source needs in order to read the routes its anchored queries returned. A route is kept
/// while at least one lease names it: each query's batch has one, which a run holds until it ends and a preview's
/// plan until the plan is dropped. So overlapping runs and plans keep their own routes, and nothing else stays.
/// Nothing here is persisted. It needs no HealthKit, so the package's tests count synthetic handles with it.
final class HealthRouteHandles: @unchecked Sendable {
    private struct Entry {
        var handle: AnyObject
        var owners: Int
    }

    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]
    private var resets = 0

    /// How many routes are kept now.
    var count: Int { lock.withLock { entries.count } }

    /// Read before a query starts and handed to `lease`, so an answer that arrives after a reset keeps nothing.
    var generation: Int { lock.withLock { resets } }

    func handle(_ id: UUID) -> AnyObject? { lock.withLock { entries[id]?.handle } }

    /// Keeps the routes until the returned lease is released; a route already kept takes the newer object.
    /// Nil, keeping nothing, when a reset came after `generation` was read.
    func lease(_ found: [(id: UUID, handle: AnyObject)], generation: Int) -> HealthRouteLease? {
        let ids: Set<UUID>? = lock.withLock {
            guard generation == resets else { return nil }
            var ids: Set<UUID> = []
            for (id, handle) in found {
                let added = ids.insert(id).inserted
                entries[id] = Entry(handle: handle, owners: (entries[id]?.owners ?? 0) + (added ? 1 : 0))
            }
            return ids
        }
        return ids.map { HealthRouteLease(handles: self, ids: $0, generation: generation) }
    }

    /// Drops every route. Leases made before this release nothing afterwards.
    func reset() {
        lock.withLock {
            resets += 1
            entries = [:]
        }
    }

    fileprivate func release(_ ids: Set<UUID>, generation: Int) {
        lock.withLock {
            guard generation == resets else { return }
            for id in ids {
                guard var entry = entries[id] else { continue }
                entry.owners -= 1
                entries[id] = entry.owners > 0 ? entry : nil
            }
        }
    }
}

/// One owner of some kept routes; they are released when the last reference to it goes.
public final class HealthRouteLease: Sendable {
    private let handles: HealthRouteHandles
    private let ids: Mutex<Set<UUID>>
    private let generation: Int

    fileprivate init(handles: HealthRouteHandles, ids: Set<UUID>, generation: Int) {
        self.handles = handles
        self.ids = Mutex(ids)
        self.generation = generation
    }

    /// Releases at once every route that is not in `wanted`.
    func keep(only wanted: [UUID]) {
        let wanted = Set(wanted)
        let dropped = ids.withLock { ids in
            let dropped = ids.subtracting(wanted)
            ids.formIntersection(wanted)
            return dropped
        }
        handles.release(dropped, generation: generation)
    }

    deinit {
        handles.release(ids.withLock { $0 }, generation: generation)
    }
}

/// A lease is not part of the value of the batch or plan that carries it.
extension HealthRouteLease: Hashable {
    public static func == (a: HealthRouteLease, b: HealthRouteLease) -> Bool { true }
    public func hash(into hasher: inout Hasher) {}
}
