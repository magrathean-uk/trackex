import Foundation
import Synchronization
import TrackexCore

/// The download queue of `RouteTileStore`, shared by every draw: at most `maxDownloads` requests at once,
/// the most recently asked-for key first, a key no longer asked for within `queueLifetime` dropped.
extension RouteTileStore {
    /// The earliest retry of a partial or failed tile among `keys`, nil when all are complete (a final tile whose
    /// check failed is complete: it backs off without being reported missing). Asked with no keys:
    /// when a summary revision held back by the cap comes due and every tile is asked for again (nil: none held),
    /// kept apart because a tile that only waits for it is complete.
    public func retryDate(for keys: [RouteTileKey]) -> Date? {
        guard !keys.isEmpty else { return deferredRevalidationDate() }
        return state.withLock { state in
            keys.compactMap { key in
                state.memory[key].map { $0.etag == nil ? $0.retryAt : nil } ?? state.failed[key]?.retryAt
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
    ///
    /// A probe downloads only the key it queued itself: it has nobody to tell what arrived, so keys of draws are left
    /// to the draws. A draw returns with keys still queued only when every slot is taken, at most one of them by the
    /// probe, so another draw is running and takes them. A draw that asked for `probeKey` while it was being
    /// downloaded stays until that ends, as no other call may be left to download it again.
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
            let wantsProbeKey = !probe && keys.contains(Self.probeKey)
            while true {
                if !droppedOwn, Task.isCancelled {
                    dropQueued(queued)
                    droppedOwn = true
                }
                let next = probe ? takeProbeClaim(queued, now: clock()) : takeClaims(now: clock())
                if !next.dropped.isEmpty { onChange(next.dropped) }
                for claim in next.claims {
                    // Its own task: a cancelled caller does not cancel a download already claimed.
                    group.addTask { (claim.key, await Task { await self.loadOne(claim) }.value) }
                    active += 1
                }
                if active == 0, wantsProbeKey, next.probeKeyAskedAgain, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(10))
                    continue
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
                // A probe takes over no draw's key and pushes none out of a full queue.
                if probe, state.queue[key] != nil || state.queue.count >= Self.queueLimit { continue }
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
    /// generation, or is a partial tile or failed check due again. A tile's retry date holds across generations.
    static func needsLoad(_ key: RouteTileKey, _ state: State, now: Date) -> Bool {
        guard let entry = state.memory[key] else { return state.failed[key].map { now >= $0.retryAt } ?? true }
        if let retryAt = entry.retryAt { return now >= retryAt }
        return entry.checked != state.generation
    }

    /// What one pass over the queue took.
    private struct Taken {
        var claims: [Claim] = []
        var dropped: [RouteTileKey] = []
        /// A draw asked for `probeKey` while it was being downloaded, and that download has not ended.
        var probeKeyAskedAgain = false
    }

    /// Takes queued keys into free download slots, most recently asked for first, and drops the ones no
    /// longer asked for.
    private func takeClaims(now: Date) -> Taken {
        state.withLock { state in
            var taken = Taken()
            for (key, queued) in state.queue where now.timeIntervalSince(queued.requestedAt) > Self.queueLifetime {
                state.queue[key] = nil
                taken.dropped.append(key)
            }
            while state.running < Self.maxDownloads,
                  let key = state.queue.max(by: { $0.value.order < $1.value.order })?.key {
                if let claim = Self.claim(key, &state, now: now) { taken.claims.append(claim) }
            }
            taken.probeKeyAskedAgain = state.askedAgain.contains(Self.probeKey)
            return taken
        }
    }

    /// The probe's pass: `probeKey` alone, and only while it is queued as this probe queued it (same order).
    private func takeProbeClaim(_ queued: [RouteTileKey: UInt64], now: Date) -> Taken {
        state.withLock { state in
            guard state.running < Self.maxDownloads, let order = queued[Self.probeKey],
                  state.queue[Self.probeKey]?.order == order,
                  let claim = Self.claim(Self.probeKey, &state, now: now) else { return Taken() }
            return Taken(claims: [claim])
        }
    }

    /// Takes `key` off the queue into a slot; nil when it no longer needs a download.
    private static func claim(_ key: RouteTileKey, _ state: inout State, now: Date) -> Claim? {
        state.queue[key] = nil
        guard !state.inFlight.contains(key), needsLoad(key, state, now: now) else { return nil }
        state.inFlight.insert(key)
        state.running += 1
        return Claim(key: key, epoch: state.epoch, generation: state.generation, recovery: state.recovery)
    }

    /// Until the hub has answered a tile request since launch, and again on every refresh while it last
    /// answered the route with 404 or 400, asks it for one small tile through the shared download queue
    /// (never a download beyond `maxDownloads`; with every slot taken the probe waits in the queue and
    /// this refresh keeps the last answer). A 404 or 400 turns tiles off before the map selects them; a
    /// later successful reply turns them on again.
    func probeTileRoute() async {
        let wanted = state.withLock { state in
            // A probe key also held as a tile must not let its back-off keep tiles off past a reload.
            if state.tilesUnsupported { state.memory[Self.probeKey]?.retryAt = nil }
            return !state.tilesServed || state.tilesUnsupported
        }
        guard wanted else { return }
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
