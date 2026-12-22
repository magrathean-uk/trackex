import TrackexCore

extension MapModel {
    public var recoveryHold: RouteTileRecoveryHold? { tileRefresh.recovery.hold }

    func clearHistoryGeometry() {
        recoveryEpoch += 1
        loaded.removeAll()
        drawn.removeAll()
        hitIndex.removeAll()
        displayedLevel = nil
        coarsestIsLarge = false
        isStale = false
        staleCause = nil
        displayedFreshness = nil
        lastFetchedAt = nil
        lastConfirmedAt = nil
        refreshFailedOverContent = false
        tilesMissing = false
        drawGeneration += 1
        contentRevision += 1
    }

    func holdRecoveredHistory(_ reason: RouteTileRecoveryHold, clearTiles: Bool = true) {
        if tileRefresh.recovery.hold != reason {
            tileRefresh = RouteTileRefresh(
                tilesAllowed: false, pending: tileRefresh.pending, deletionSequence: tileRefresh.deletionSequence,
                recovery: .held(reason))
            clearHistoryGeometry()
            phase = .failed(reason.mapCaption)
        }
        if clearTiles { routeTiles?.holdForRecovery(reason) }
    }

    func recoveryBoundaryChanged(from previous: RouteTileRecovery, to current: RouteTileRecovery) -> Bool {
        // A newer revision of the same recovery is new history, not a boundary: the drawn history stays.
        guard previous.boundary != current.boundary else { return false }
        return previous.position != nil || current.position != nil || previous.hold != nil || current.hold != nil
    }
}
