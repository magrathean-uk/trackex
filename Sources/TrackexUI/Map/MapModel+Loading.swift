import Foundation
import Observation
import TrackexCore

// MARK: Loading

extension MapModel {

    func fetch(_ level: Int, period: TrackPeriod = .all, force: Bool = false) async {
        guard tileRefresh.recovery.hold == nil else { return }
        let slot = Slot(level: level, period: period)
        let requestedRecoveryEpoch = recoveryEpoch
        let read = PendingRead(recoveryEpoch: requestedRecoveryEpoch, slot: slot)
        guard force || !holds(slot), !inFlight.contains(read) else { return }
        inFlight.insert(read)
        defer { inFlight.remove(read) }
        do {
            let value = try await history.tracks(period: period, level: level)
            // Before the saved copy is judged: a late one for the other period must not hold what the hub has answered.
            guard requestedRecoveryEpoch == recoveryEpoch, !isOvertaken(slot) else { return }
            if value.origin == .cache, tileRefresh.recovery.position != nil {
                if force || !isSetAside(slot) { holdRecoveredHistory(.cannotVerify) }
                return
            }
            await noteHubDaysIfNeeded(value, period: period)
            guard requestedRecoveryEpoch == recoveryEpoch else { return }
            await accept(value, at: level)
        } catch {
            guard requestedRecoveryEpoch == recoveryEpoch else { return }
            handleFetchFailure(error, slot: slot, refresh: force)
        }
    }

    /// `redraw: false` keeps `contentRevision` when the same days are already on screen, so the map does
    /// not repaint every tile for a read that changed nothing; the stale flag and the phase still update.
    func show(_ level: Int, redraw: Bool = true) {
        guard let value = loaded[level] else { return }
        let levelChanged = displayedLevel != level
        displayedLevel = level
        isStale = value.origin == .cache
        loadFailed = false
        staleCause = isStale ? (value.cacheCause ?? .unreachable) : nil
        syncFreshness()
        phase = .ready
        if redraw || levelChanged { contentRevision += 1 }
    }

    private struct RulesNotSettled: Error {}

    /// The zones, deleted areas and revision read together, read again while the store announced a newer revision
    /// than the read carried (the Day map's `settledRules`).
    private func settledRules() async throws -> ClipRules {
        for _ in 0..<4 {
            try Task.checkCancellation()
            let read = try await history.clipRules()
            noteRulesRevision(history.rulesRevisionNow())
            if let latest = latestRulesRevision {
                guard let revision = read.revision, revision >= latest else { continue }
            }
            return read
        }
        throw RulesNotSettled()
    }

    private func noteRulesRevision(_ revision: Int64?) {
        guard let revision else { return }
        latestRulesRevision = max(latestRulesRevision ?? revision, revision)
    }

    /// Reads the rules and confirms them, or leaves them unknown: a failed read never keeps the old ones (a failed
    /// read is not an empty rule set). A new deleted area redraws every loaded level.
    func loadHistoryCircles() async {
        rulesReadToken += 1
        let token = rulesReadToken
        let read: ClipRules
        do {
            read = try await settledRules()
        } catch {
            guard token == rulesReadToken, !Task.isCancelled else { return }
            holdRules(.unavailable)
            scheduleRulesRetry()
            return
        }
        // A newer read (or a change learnt meanwhile) answers for itself.
        guard token == rulesReadToken else { return }
        var changed = !rulesConfirmed
        if read.circles != historyCircles {
            historyCircles = read.circles
            changed = true
        }
        if read.purgedAreas != purgedAreas {
            let learnt = read.purgedAreas.filter { !purgedAreas.contains($0) }
            purgedAreas = read.purgedAreas
            for level in loaded.keys { redraw(level) }
            // The pending layer was read before these areas were known (APP-06): cut them out now, not at the
            // next tile refresh, which may still be waiting on the hub.
            tileRefresh.pending = Self.clipPending(tileRefresh.pending, to: learnt)
            changed = true
        }
        confirmedRulesRevision = read.revision
        rulesRetry?.cancel()
        rulesRetry = nil
        rulesRetries = 0
        rules = .confirmed
        if changed {
            drawGeneration += 1
            contentRevision += 1
        }
    }

    /// After a failed read, reads again a few times a pause apart, so a recovered store needs no edit to bring the
    /// routes back; after that, Try Again, the next foreground and the next change read again.
    private func scheduleRulesRetry() {
        guard rulesRetry == nil, rulesRetries < Self.rulesRetryLimit else { return }
        rulesRetries += 1
        let sleep = sleep
        rulesRetry = Task { [weak self] in
            do { try await sleep(Self.rulesRetryDelay) } catch { return }
            guard let self else { return }
            rulesRetry = nil
            guard rules != .confirmed else { return }
            await loadHistoryCircles()
        }
    }

    /// The rules are not known: every route layer, tap and framing is withheld until they are read again.
    func holdRules(_ state: RulesState) {
        guard rules != state else { return }
        rules = state
        drawGeneration += 1
        contentRevision += 1
    }

    /// A rule change is known (a zone edit, or a newer store revision than the one read): hold at once.
    func supersedeRules() {
        rulesReadToken += 1
        holdRules(.unread)
    }

    /// True when the store has moved past the revision the confirmed rules were read at.
    func rulesAreSuperseded() -> Bool {
        guard rulesConfirmed, let confirmed = confirmedRulesRevision, let now = history.rulesRevisionNow() else { return false }
        noteRulesRevision(now)
        return now > confirmed
    }

    /// Asks the tile source whether the deletions still allow tiles (it drops its cache when they
    /// changed); turns tiles off at once when not, so no draw reads a deleted day while the hub is asked.
    func checkTileDeletions() async {
        guard let routeTiles, tileRefresh.tilesAllowed else { return }
        let allowed = await routeTiles.checkDeletions()
        guard !allowed else { return }
        tilesRefused += 1
        guard tileRefresh.tilesAllowed else { return }
        tileRefresh.tilesAllowed = false
        syncFreshness()
        drawGeneration += 1
        contentRevision += 1
    }

    /// Asks the tile source whether tiles may be drawn and what is pending upload; redraws on a change. A
    /// deletion check that refused tiles while the source was asked wins over its answer, which may have been
    /// decided before that deletion: tiles stay off until the reload queued for it.
    func refreshTiles() async {
        guard let routeTiles else { return }
        let refused = tilesRefused
        let previousRecovery = tileRefresh.recovery
        let areasBefore = purgedAreas
        var next = await routeTiles.refresh()
        // Interrupted (the map went away): no answer, so what was known stays until the next load.
        if next == RouteTileRefresh.none, Task.isCancelled { return }
        if tilesRefused != refused { next.tilesAllowed = false }
        // An area learnt while the source was asked may postdate its pending read (APP-06).
        next.pending = Self.clipPending(next.pending, to: purgedAreas.filter { !areasBefore.contains($0) })
        guard next != tileRefresh else { return }
        var samePending = next
        samePending.pending = tileRefresh.pending
        if samePending != tileRefresh { drawGeneration += 1 }
        tileRefresh = next
        syncFreshness()
        if recoveryBoundaryChanged(from: previousRecovery, to: next.recovery) {
            clearHistoryGeometry()
            if let reason = next.recovery.hold {
                phase = .failed(reason.mapCaption)
            } else {
                phase = .loading
            }
        } else {
            contentRevision += 1
            if let reason = next.recovery.hold { phase = .failed(reason.mapCaption) }
        }
    }
}
