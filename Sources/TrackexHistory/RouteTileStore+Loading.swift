import Foundation
import TrackexCore

extension RouteTileStore {
    /// True when the drawn content changed; false also when the claim went stale (a clear or a recovery boundary
    /// came meanwhile) and its reply was dropped. `finish` then queues the key again if a draw still wants it.
    func loadOne(_ claim: Claim) async -> Bool {
        defer { finish(claim) }
        guard isCurrent(claim) else { return false }
        if claim.key == Self.probeKey, state.withLock({ $0.probeOnly }) { return await probeOnce(epoch: claim.epoch) }

        var changed = loadSavedTile(claim)
        guard isCurrent(claim) else { return false }
        guard !isQuiet else {
            postponePartial(claim.key, epoch: claim.epoch)
            return changed
        }
        do {
            let etag = state.withLock { $0.memory[claim.key]?.etag }
            let reply = try await requestTile(claim.key, ifNoneMatch: etag, recovery: claim.recovery)
            guard isCurrent(claim) else { return false }
            markServed(epoch: claim.epoch)
            changed = try keep(reply, for: claim) || changed
        } catch {
            // The tile being checked may have been trimmed or evicted while the request ran: its saved copy comes back
            // first, or the key would count as failed with nothing to draw and stay blank until its retry.
            if isCurrent(claim) { changed = loadSavedTile(claim) || changed }
            handle(error, for: claim)
        }
        return isCurrent(claim) ? changed : false
    }

    /// Frees the claim's slot. A key asked for again meanwhile was not queued, trusting this download; when it left
    /// no tile (a stale claim, or a 304 for a tile trimmed from memory) the key is queued now, and the caller's
    /// next pass takes it. A failed one waits for its retry instead.
    private func finish(_ claim: Claim) {
        let now = clock()
        state.withLock { state in
            state.inFlight.remove(claim.key)
            state.running -= 1
            guard state.askedAgain.remove(claim.key) != nil, !state.stopped, state.recoveryVerified,
                  state.memory[claim.key] == nil, Self.needsLoad(claim.key, state, now: now) else { return }
            state.order &+= 1
            state.queue[claim.key] = Queued(requestedAt: now, order: state.order)
        }
    }

    private var isQuiet: Bool {
        state.withLock { $0.quietUntil.map { clock() < $0 } ?? false }
    }

    private func isCurrent(_ claim: Claim) -> Bool {
        state.withLock {
            $0.epoch == claim.epoch && $0.recoveryVerified && $0.recovery.boundary == claim.recovery.boundary
        }
    }

    private func loadSavedTile(_ claim: Claim) -> Bool {
        guard claim.recovery.position == nil,
              !state.withLock({ $0.memory[claim.key] != nil }),
              let (tile, tag) = readDisk(claim.key)
        else { return false }
        return insert(tile, etag: tag, checked: -1, epoch: claim.epoch)
    }

    func requestTile(_ key: RouteTileKey, ifNoneMatch: String?, recovery: RouteTileRecovery) async throws -> HubResult<Data> {
        guard let position = recovery.position else {
            return try await hub.tile(key, ifNoneMatch: ifNoneMatch)
        }
        return try await HubRecoveryRead.$position.withValue(position) {
            try await hub.tile(key, ifNoneMatch: nil)
        }
    }

    private func keep(_ reply: HubResult<Data>, for claim: Claim) throws -> Bool {
        switch reply {
        case .notModified:
            state.withLock { state in
                if state.epoch == claim.epoch, var entry = state.memory[claim.key] {
                    entry.checked = claim.generation
                    entry.retryAt = nil
                    entry.retries = 0
                    state.memory[claim.key] = entry
                }
            }
            if claim.recovery.position == nil { touch(claim.key) }
            return false
        case let .fresh(payload, tag?):
            let tile = try RouteTilePayload.decode(payload, for: claim.key)
            if claim.recovery.position == nil {
                writeDisk(claim.key, payload: payload, etag: tag, epoch: claim.epoch)
            }
            return insert(tile, etag: tag, checked: claim.generation, epoch: claim.epoch)
        case let .fresh(payload, nil):
            let tile = try RouteTilePayload.decode(payload, for: claim.key)
            return insertPartial(tile, checked: claim.generation, epoch: claim.epoch)
        }
    }

    private func handle(_ error: Error, for claim: Claim) {
        guard let hubError = error as? HubError else {
            postponePartial(claim.key, epoch: claim.epoch)
            return
        }
        if hubError.holdsRecoveredHistory {
            holdForRecovery(RouteTileRecoveryHold(hubError), ifEpoch: claim.epoch)
        } else if case let .rejected(status, _, _) = hubError, status == 400 || status == 404 {
            state.withLock { if $0.epoch == claim.epoch { $0.tilesUnsupported = true } }
            quieten(after: claim.key, epoch: claim.epoch)
        } else if isConnectionFailure(hubError) {
            quieten(after: claim.key, epoch: claim.epoch)
        } else {
            postponePartial(claim.key, epoch: claim.epoch)
        }
    }

    private func isConnectionFailure(_ error: HubError) -> Bool {
        switch error {
        case .unreachable, .notPaired, .unauthorized, .pinMismatch: true
        default: false
        }
    }

    func insert(
        _ tile: RouteTile, etag: String?, checked: Int, epoch: Int, retryAt: Date? = nil, retries: Int = 0
    ) -> Bool {
        state.withLock { state in
            guard state.epoch == epoch else { return false }
            let previous = state.memory[tile.key]
            state.tick &+= 1
            state.bytes += tile.cost - (previous?.tile.cost ?? 0)
            state.failed[tile.key] = nil
            state.memory[tile.key] = Entry(
                tile: tile, etag: etag, checked: checked, lastUse: state.tick, retryAt: retryAt, retries: retries)
            Self.evict(&state, limits: limits, keeping: tile.key)
            return previous?.tile != tile
        }
    }

    private static func evict(_ state: inout State, limits: Limits, keeping key: RouteTileKey) {
        guard state.bytes > limits.bytes || state.memory.count > limits.entries else { return }
        for (victim, entry) in state.memory.sorted(by: { $0.value.lastUse < $1.value.lastUse }) where victim != key {
            guard state.bytes > limits.bytes || state.memory.count > limits.entries else { break }
            state.memory[victim] = nil
            state.bytes -= entry.tile.cost
        }
    }
}
