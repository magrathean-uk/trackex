import Foundation
import Synchronization
import TrackexCore

/// The download queue of `RouteTileStore`, shared by every draw: at most `maxDownloads` requests at once,
/// the most recently asked-for key first, a key no longer asked for within `queueLifetime` dropped.
extension RouteTileStore {
    /// The earliest retry of a partial or failed tile among `keys`, nil when all are complete. Asked with no keys:
    /// when a summary revision held back by the cap comes due and every tile is asked for again (nil: none held),
    /// kept apart because a tile that only waits for it is complete.
    public func retryDate(for keys: [RouteTileKey]) -> Date? {
        guard !keys.isEmpty else { return deferredRevalidationDate() }
        return state.withLock { state in
            keys.compactMap { key in
                state.memory[key].map { $0.retryAt } ?? state.failed[key]?.retryAt
            }.min()
        }
    }

    public func load(_ keys: [RouteTileKey]) async -> [RouteTileKey] {
        let collected = Mutex<[RouteTileKey]>([])
        await load(keys) { changed in collected.withLock { $0 += changed } }
        return collected.withLock { $0 }
    }

    public func load(_ keys: [RouteTileKey], onChange: @escaping @Sendable ([RouteTileKey]) -> Void) async {
        await run(keys, probe: false, onChange: onChange)
    }

    /// Queues `keys` and downloads while slots are free. A `probe` asks for `probeKey` only to learn
    /// whether the hub serves tiles: unless a draw asks for the same key, its reply is not kept.
    ///
    /// A cancelled caller (the map moved to another zoom, or went away; M3) drops the keys it queued that nothing
    /// asked for since; downloads it already started run to the end in their own tasks (a cancelled request would
    /// count as a failure and back the tile off). It keeps draining what other draws queued as its slots free: a
    /// newer draw that found every slot taken by it has returned and relies on it (APP-07).
    private func run(_ keys: [RouteTileKey], probe: Bool, onChange: @escaping @Sendable ([RouteTileKey]) -> Void) async {
        guard state.withLock({ $0.recoveryVerified && $0.recovery.isVerified }) else { return }
        let now = clock()
        applyDeferredRevalidation(now: now)
        let (excess, queued) = enqueue(keys, probe: probe, now: now)
        if !excess.isEmpty { onChange(excess) }
        defer { if Task.isCancelled { dropQueued(queued) } }
        // This call downloads while slots are free and the queue holds keys, its own or another draw's;
        // with every slot taken it returns and the running calls take its keys. Each key is handed to
        // `onChange` when its download ends, not when the whole group has.
        await withTaskGroup(of: (RouteTileKey, Bool).self) { group in
            var active = 0
            var droppedOwn = false
            while true {
                if !droppedOwn, Task.isCancelled {
                    dropQueued(queued)
                    droppedOwn = true
                }
                let next = takeClaims(now: clock())
                if !next.dropped.isEmpty { onChange(next.dropped) }
                for claim in next.claims {
                    // Its own task: a cancelled caller does not cancel a download already claimed.
                    group.addTask { (claim.key, await Task { await self.loadOne(claim) }.value) }
                    active += 1
                }
                guard active > 0, let (key, changed) = await group.next() else { break }
                active -= 1
                if changed { onChange([key]) }
            }
        }
    }

    /// Queues `keys` that need a load; returns the keys pushed out past `queueLimit` and the order each queued
    /// key got.
    private func enqueue(
        _ keys: [RouteTileKey], probe: Bool, now: Date
    ) -> (excess: [RouteTileKey], queued: [RouteTileKey: UInt64]) {
        state.withLock { state in
            guard !state.stopped else { return ([], [:]) }
            Self.markProbe(keys, probe: probe, &state)
            if !probe { state.askedAgain.formUnion(state.inFlight.intersection(keys)) }
            var queued: [RouteTileKey: UInt64] = [:]
            for key in Set(keys) where !state.inFlight.contains(key) && Self.needsLoad(key, state, now: now) {
                state.order &+= 1
                state.queue[key] = Queued(requestedAt: now, order: state.order)
                queued[key] = state.order
            }
            guard state.queue.count > Self.queueLimit else { return ([], queued) }
            let excess = state.queue.sorted { $0.value.order < $1.value.order }.prefix(state.queue.count - Self.queueLimit)
            for (key, _) in excess { state.queue[key] = nil }
            return (excess.map(\.key), queued)
        }
    }

    /// Drops the keys a cancelled call queued that nothing asked for again since (same order).
    private func dropQueued(_ queued: [RouteTileKey: UInt64]) {
        guard !queued.isEmpty else { return }
        state.withLock { state in
            for (key, order) in queued where state.queue[key]?.order == order { state.queue[key] = nil }
        }
    }

    /// A probe of a key nothing else holds is kept apart from the tiles; a draw asking for it takes it back.
    private static func markProbe(_ keys: [RouteTileKey], probe: Bool, _ state: inout State) {
        if probe {
            state.probeOnly = state.memory[probeKey] == nil && state.queue[probeKey] == nil && !state.inFlight.contains(probeKey)
        } else if keys.contains(probeKey) {
            state.probeOnly = false
        }
    }

    /// True when `key` is not in memory (and no failed download waits for its retry), was not checked in this
    /// generation, or is a partial tile due again.
    static func needsLoad(_ key: RouteTileKey, _ state: State, now: Date) -> Bool {
        guard let entry = state.memory[key] else { return state.failed[key].map { now >= $0.retryAt } ?? true }
        return entry.checked != state.generation || entry.retryAt.map { now >= $0 } ?? false
    }

    /// Takes queued keys into free download slots, most recently asked for first, and drops the ones no
    /// longer asked for.
    private func takeClaims(now: Date) -> (claims: [Claim], dropped: [RouteTileKey]) {
        state.withLock { state in
            var dropped: [RouteTileKey] = []
            for (key, queued) in state.queue where now.timeIntervalSince(queued.requestedAt) > Self.queueLifetime {
                state.queue[key] = nil
                dropped.append(key)
            }
            var claims: [Claim] = []
            while state.running < Self.maxDownloads,
                  let key = state.queue.max(by: { $0.value.order < $1.value.order })?.key {
                state.queue[key] = nil
                guard !state.inFlight.contains(key), Self.needsLoad(key, state, now: now) else { continue }
                state.inFlight.insert(key)
                state.running += 1
                claims.append(Claim(key: key, epoch: state.epoch, generation: state.generation, recovery: state.recovery))
            }
            return (claims, dropped)
        }
    }

    /// Until the hub has answered a tile request since launch, and again on every refresh while it last
    /// answered the route with 404 or 400, asks it for one small tile through the shared download queue
    /// (never a download beyond `maxDownloads`; with every slot taken the probe waits in the queue and
    /// this refresh keeps the last answer). A 404 or 400 turns tiles off before the map selects them; a
    /// later successful reply turns them on again.
    func probeTileRoute() async {
        guard state.withLock({ !$0.tilesServed || $0.tilesUnsupported }) else { return }
        await run([Self.probeKey], probe: true) { _ in }
    }

    func markServed(epoch: Int) {
        state.withLock { state in
            guard state.epoch == epoch else { return }
            state.tilesServed = true
            state.tilesUnsupported = false
        }
    }
}
