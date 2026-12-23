import Foundation
import TrackexCore

extension RouteTileStore {
    /// The hub's recovery state; nil when the read was interrupted (the map went away), which is no answer.
    func verifiedRecoveryStatus(paired: Bool) async -> RecoveryCheck? {
        guard requiresRecoveryStatus else { return RecoveryCheck(recovery: .legacy) }
        let previouslyManaged = await recoveryWasManaged()
        guard paired else { return RecoveryCheck(recovery: previouslyManaged ? .held(.cannotVerify) : .legacy) }

        do {
            // A hub known to manage its history has no saved map to show instead, so its answer is waited for.
            let status = try await previouslyManaged ? historyStatus() : inTime(historyStatus)
            switch status {
            case .legacy:
                let isManaged = await managedHistoryKnown()
                return RecoveryCheck(recovery: previouslyManaged || isManaged ? .held(.cannotVerify) : .legacy)
            case let .managed(position):
                return RecoveryCheck(recovery: .managed(
                    identity: position.identity, generation: position.generation, revision: position.revision))
            }
        } catch let error as HubError where error.holdsRecoveredHistory {
            return RecoveryCheck(recovery: .held(RouteTileRecoveryHold(error)))
        } catch let error where Task.isCancelled || error is CancellationError {
            return nil
        } catch is LateReply {
            let isManaged = await managedHistoryKnown()
            return RecoveryCheck(recovery: isManaged ? .held(.cannotVerify) : .legacy, contact: .slow)
        } catch let error as HubError {
            let stillManaged = previouslyManaged ? true : await managedHistoryKnown()
            return RecoveryCheck(
                recovery: stillManaged ? .held(.cannotVerify) : Self.unmanagedRecovery(after: error),
                contact: error == .unreachable ? .unreachable : .answered)
        } catch {
            return RecoveryCheck(recovery: .held(.cannotVerify))
        }
    }

    private static func unmanagedRecovery(after error: HubError) -> RouteTileRecovery {
        switch error {
        case .unreachable, .notPaired, .unauthorized, .pinMismatch, .server:
            // A phone which has never seen managed history keeps the established legacy offline path.
            .legacy
        default:
            .held(.cannotVerify)
        }
    }

    /// Whether the hub is known to manage its history: a verified position, or what the client recorded for this
    /// pairing (a hold the hub reported included). A hold alone proves nothing: a failed check installs one too.
    func recoveryWasManaged() async -> Bool {
        if state.withLock({ $0.recovery.position != nil }) { return true }
        return await managedHistoryKnown()
    }

    /// Installs a new boundary. A first legacy response preserves the old cache format; all managed or held
    /// transitions atomically make old replies unable to repopulate cache state.
    @discardableResult
    func installRecovery(_ recovery: RouteTileRecovery, ifEpoch expectedEpoch: Int? = nil) -> Bool {
        let result = state.withLock { state -> (installed: Bool, shouldClear: Bool) in
            if let expectedEpoch, state.epoch != expectedEpoch { return (false, false) }
            let previous = state.recovery
            state.recovery = recovery
            state.recoveryVerified = recovery.isVerified
            guard previous != recovery else { return (true, false) }
            guard !(previous == .unverified && recovery == .legacy) else { return (true, false) }
            // A later revision of the same recovery is new history (an upload landed): tiles and the summary stay,
            // and the summary's revalidation picks the change up.
            guard previous.boundary != recovery.boundary else { return (true, false) }

            state.epoch += 1
            state.memory.removeAll()
            state.failed.removeAll()
            state.bytes = 0
            state.diskBytes = 0
            state.clearingDisk += 1
            state.generation = 0
            state.quietUntil = nil
            state.queue.removeAll()
            state.probeOnly = false
            state.tilesServed = false
            state.tilesUnsupported = false
            state.knownDays = nil
            state.didReadKnownDays = true
            state.hubDeletions = nil
            state.didReadHubDeletions = true
            state.summary = SummaryState()
            return (true, true)
        }
        guard result.installed else { return false }
        guard result.shouldClear else { return true }

        let derivedFiles = ["summary-v2.bin", "summary.bin", "days.txt", "hub-deletions.txt"]
        if let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for file in files where file.pathExtension == "tile" || derivedFiles.contains(file.lastPathComponent) {
                try? FileManager.default.removeItem(at: file)
            }
        }
        state.withLock { $0.clearingDisk -= 1 }
        return true
    }

    public func holdForRecovery(_ reason: RouteTileRecoveryHold) {
        holdForRecovery(reason, ifEpoch: nil)
    }

    func holdForRecovery(_ reason: RouteTileRecoveryHold, ifEpoch expectedEpoch: Int?) {
        guard installRecovery(.held(reason), ifEpoch: expectedEpoch) else { return }
        recoveryObserver.withLock { $0 }?(reason)
    }

    public func observeRecoveryHolds(_ observer: @escaping @Sendable (RouteTileRecoveryHold) -> Void) {
        recoveryObserver.withLock { $0 = observer }
    }
}
