import Foundation
import TrackexCore

/// The download queue of `RouteTileStore`, shared by every draw: at most `maxDownloads` requests at once,
/// the most recently asked-for key first, a key no longer asked for within `queueLifetime` dropped.
extension RouteTileStore {
    public func load(_ keys: [RouteTileKey]) async -> [RouteTileKey] {
        let now = clock()
        var redraw: [RouteTileKey] = state.withLock { state in
            for key in Set(keys) where !state.inFlight.contains(key) && Self.needsLoad(key, state, now: now) {
                state.order &+= 1
                state.queue[key] = Queued(requestedAt: now, order: state.order)
            }
            guard state.queue.count > Self.queueLimit else { return [] }
            let excess = state.queue.sorted { $0.value.order < $1.value.order }.prefix(state.queue.count - Self.queueLimit)
            for (key, _) in excess { state.queue[key] = nil }
            return excess.map(\.key)
        }
        // This call downloads while slots are free and the queue holds keys, its own or another draw's;
        // with every slot taken it returns and the running calls take its keys.
        await withTaskGroup(of: (RouteTileKey, Bool).self) { group in
            var active = 0
            while true {
                let next = takeClaims(now: clock())
                redraw += next.dropped
                for claim in next.claims {
                    group.addTask { (claim.key, await self.loadOne(claim)) }
                    active += 1
                }
                guard active > 0, let (key, changed) = await group.next() else { break }
                active -= 1
                if changed { redraw.append(key) }
            }
        }
        return redraw
    }

    /// True when `key` is not in memory, was not checked in this generation, or is a partial tile due again.
    private static func needsLoad(_ key: RouteTileKey, _ state: State, now: Date) -> Bool {
        guard let entry = state.memory[key] else { return true }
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
                claims.append(Claim(key: key, epoch: state.epoch, generation: state.generation))
            }
            return (claims, dropped)
        }
    }

    /// Until the hub has answered a tile request since launch, asks it for one small tile, so a hub that
    /// answers the route with 404 or 400 turns tiles off before the map selects them.
    func probeTileRoute() async {
        guard !state.withLock({ $0.tilesServed || $0.quietUntil.map { clock() < $0 } ?? false }) else { return }
        do {
            _ = try await hub.tile(Self.probeKey, ifNoneMatch: nil)
            markServed()
        } catch let HubError.rejected(status, _, _) where status == 404 || status == 400 {
            state.withLock { $0.tilesUnsupported = true }
        } catch {
            // Unreachable or failing: the cache rules decide; the next refresh asks again.
        }
    }

    func markServed() {
        state.withLock { state in
            state.tilesServed = true
            state.tilesUnsupported = false
        }
    }
}
