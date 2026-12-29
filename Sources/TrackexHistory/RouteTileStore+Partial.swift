import Foundation
import TrackexCore

// MARK: Partial tiles

extension RouteTileStore {
    /// The wait before retry `retries` of a partial tile: `partialRetry`, doubled per retry, at most `backoff`.
    func partialDelay(_ retries: Int) -> TimeInterval {
        min(partialRetry * pow(2, Double(min(retries, 16))), max(backoff, partialRetry))
    }

    /// Stores a partial tile: drawn, never kept as final, asked for again after a wait that doubles
    /// while the hub keeps answering partial.
    func insertPartial(_ tile: RouteTile, checked: Int, epoch: Int) -> Bool {
        let retries = state.withLock { state in state.memory[tile.key].map { $0.retryAt == nil ? 0 : $0.retries + 1 } ?? 0 }
        let retryAt = clock().addingTimeInterval(partialDelay(retries))
        return insert(tile, etag: nil, checked: checked, epoch: epoch, retryAt: retryAt, retries: retries)
    }

    /// The probe's request: marks the tile route served or, on 404 or 400, unsupported; keeps no tile.
    func probeOnce(epoch: Int) async -> Bool {
        state.withLock { $0.probeOnly = false }
        guard !state.withLock({ state in state.quietUntil.map { clock() < $0 } ?? false }) else { return false }
        guard let recovery = state.withLock({ state -> RouteTileRecovery? in
            guard state.epoch == epoch, state.recoveryVerified, state.recovery.isVerified else { return nil }
            return state.recovery
        }) else { return false }
        do {
            _ = try await requestTile(Self.probeKey, ifNoneMatch: nil, recovery: recovery)
            markServed(epoch: epoch)
        } catch let HubError.rejected(status, _, _) where status == 404 || status == 400 {
            state.withLock { if $0.epoch == epoch { $0.tilesUnsupported = true } }
            quieten(after: Self.probeKey, epoch: epoch)
        } catch let error as HubError where error.holdsRecoveredHistory {
            holdForRecovery(RouteTileRecoveryHold(error), ifEpoch: epoch)
        } catch {
            // Unreachable or failing: the cache rules decide; the next refresh asks again.
        }
        return false
    }

    /// Sends no request for `backoff` (until the next reload), and postpones `key`.
    func quieten(after key: RouteTileKey, epoch: Int) {
        let until = clock().addingTimeInterval(backoff)
        state.withLock { if $0.epoch == epoch { $0.quietUntil = until } }
        postponePartial(key, epoch: epoch)
    }

    /// A download or check of `key` found no new answer (failed, or skipped while the hub is quiet): the next one
    /// waits, longer each time, and never less than until the quiet time ends. A tile in memory keeps its lines,
    /// partial or final, until a 304 or a fresh reply; a key with no tile is remembered as failed.
    func postponePartial(_ key: RouteTileKey, epoch: Int) {
        let now = clock()
        state.withLock { state in
            guard state.epoch == epoch else { return }
            let quiet = state.quietUntil ?? now
            guard var entry = state.memory[key] else {
                let retries = state.failed[key].map { $0.retries + 1 } ?? 0
                state.tick &+= 1
                state.failed[key] = Failure(
                    retryAt: max(quiet, now.addingTimeInterval(partialDelay(retries))), retries: retries,
                    failedAt: state.tick)
                // As many as the queue holds: a long pan with the hub away does not pile them up. The one just
                // added stays, however early its retry: the map asks for its date next.
                if state.failed.count > Self.queueLimit,
                   let oldest = state.failed.min(by: { $0.value.failedAt < $1.value.failedAt })?.key {
                    state.failed[oldest] = nil
                }
                return
            }
            // A final tile's first failed check waits `partialRetry`; a partial tile already waited that once.
            if entry.retryAt != nil { entry.retries += 1 }
            entry.retryAt = max(quiet, now.addingTimeInterval(partialDelay(entry.retries)))
            state.memory[key] = entry
        }
    }
}
