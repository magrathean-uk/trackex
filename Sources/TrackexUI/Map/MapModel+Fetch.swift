import TrackexCore

extension MapModel {
    func noteHubDaysIfNeeded(_ value: HistoryValue<TrackSet>, period: TrackPeriod) async {
        guard period == .all, value.origin == .hub, !value.incomplete, tileRefresh.summary == nil, let routeTiles else {
            return
        }
        await routeTiles.noteHubDays(Set(value.value.days.map(\.date)))
    }

    /// What `accept` prepares off the main actor (M4): the drawn days (deleted areas cut out, oldest first),
    /// their tap index, and whether they equal what was drawn before (the tracks reply carries no revision, so
    /// the comparison runs there too).
    struct Prepared: Sendable {
        var days: [DayTrack]
        var index: MapHitIndex
        var unchanged: Bool
    }

    nonisolated static func prepare(
        _ value: HistoryValue<TrackSet>, areas: [PurgedArea], previous: [DayTrack]?
    ) -> Prepared {
        let days = PurgedArea.clip(value.value.days, fetchedAt: value.fetchedAt, dayFetchedAt: value.dayFetchedAt, areas: areas)
            .sorted { $0.date < $1.date }
        return Prepared(days: days, index: MapHitIndex(days: days), unchanged: previous == days)
    }

    /// Takes a read in: clip, sort, index and comparison off the main actor, then a short swap on it. A deleted
    /// area learnt meanwhile is applied on the main actor instead; a recovery boundary crossed meanwhile drops
    /// the read, and so does the wanted period having arrived at this level first (`isOvertaken`).
    func accept(_ value: HistoryValue<TrackSet>, at level: Int) async {
        let previous = drawn[level]
        let areas = purgedAreas
        let epoch = recoveryEpoch
        let prepared = await Task.detached(priority: .userInitiated) {
            Self.prepare(value, areas: areas, previous: previous)
        }.value
        guard epoch == recoveryEpoch, !isOvertaken(Slot(level: level, period: value.value.period)) else { return }
        // A rule change that landed while this was read: nothing is drawn until the rules are read again.
        let superseded = rulesAreSuperseded()
        if superseded { supersedeRules() }
        MapPerf.measure(.mainPrep) {
            // Only a reply for what is on screen or wanted there speaks for it: not a zoom read that ends after the
            // map moved back to another level, and not today alone while the whole history is wanted.
            let speaksForScreen = (level == wantedLevel || displayedLevel == nil || displayedLevel == level)
                && (value.value.period == .all || value.value.period == wantedPeriod)
            loaded[level] = value
            let unchanged: Bool
            if areas == purgedAreas {
                drawn[level] = prepared.days
                hitIndex[level] = prepared.index
                if level == MapSimplification.coarsest { updateHistoryIsLarge() }
                unchanged = prepared.unchanged
            } else {
                redraw(level)
                unchanged = false
            }
            // A whole-history read that changed (a day deleted elsewhere drops the tile cache with it) repaints
            // everything; today's read in tile mode repaints only what it touched.
            if !unchanged, value.value.period == .all { drawGeneration += 1 }
            if value.origin == .hub, speaksForScreen {
                lastFetchedAt = now()
                refreshFailedOverContent = false
                if !value.incomplete, !olderRoutesMissing(value) { lastConfirmedAt = value.fetchedAt }
            }
            if level == wantedLevel || displayedLevel == nil || displayedLevel == level {
                show(level, redraw: !unchanged)
            } else {
                syncFreshness()
            }
        }
        if superseded { await loadHistoryCircles() }
    }

    /// The stale notice: what it says and whether it offers Try Again. A failed read with nothing on screen says the
    /// map could not be loaded, never that saved history is showing; over cached tiles or pending routes it says
    /// the map may be out of date (APP-08).
    public var staleNotice: (caption: String, retry: Bool) {
        if loadFailed {
            let shown = !visiblePending.isEmpty || (drawsFromTiles && tileRefresh.hasCache)
            return (shown ? "Map may be out of date." : "Map could not be loaded.", true)
        }
        return (staleCause?.mapCaption ?? "Showing saved history", false)
    }

    /// True for a slot the map no longer wants while the wanted one is already there: a zoom read of it that fails,
    /// or is answered from the saved copy, says nothing about the routes on screen.
    func isSetAside(_ slot: Slot) -> Bool { slot != wantedSlot && holds(wantedSlot) }

    /// `refresh`: the read was a reload of what is on screen, so its failure counts although another level shows now.
    func handleFetchFailure(_ error: Error, slot: Slot, refresh: Bool = false) {
        if error is HistoryHeld { return holdRecoveredHistory(.cannotVerify) }
        if let hubError = error as? HubError, hubError.holdsRecoveredHistory {
            holdRecoveredHistory(RouteTileRecoveryHold(hubError))
            return
        }
        // A hold concerns the whole history, so it counts whatever was read. Any other failure of a read that is no
        // longer wanted says nothing once the wanted one is there or on its way.
        guard !isOvertaken(slot), !isBeingReplaced(slot), refresh || !isSetAside(slot) else { return }
        guard displayedLevel == nil else {
            // The lines already on screen stay (a failed read never blanks the map); they are marked as from an
            // earlier read, with one notice and Try Again.
            refreshFailedOverContent = true
            syncFreshness()
            return
        }
        guard case .day = slot.period else { return phase = .failed("History is unavailable. Check the connection to the hub.") }
        isStale = true
        staleCause = .unreachable
        // Today's read only runs with tiles on or held back; either way the first load ends here, stale, so the
        // notice shows and the next foreground refresh retries (APP-08). Tiles held stay held.
        if drawsFromTiles || routesHeldForTiles {
            loadFailed = true
            phase = .ready
            contentRevision += 1
        } else {
            phase = .failed("History is unavailable. Check the connection to the hub.")
        }
    }

    /// The level's days as drawn, from what is loaded and the deleted areas known now.
    func redraw(_ level: Int) {
        hitIndex[level] = nil
        guard let value = loaded[level] else {
            drawn[level] = nil
            return
        }
        drawn[level] = PurgedArea.clip(value.value.days, fetchedAt: value.fetchedAt, dayFetchedAt: value.dayFetchedAt, areas: purgedAreas)
            .sorted { $0.date < $1.date }
        if level == MapSimplification.coarsest { updateHistoryIsLarge() }
    }

    /// Counts the coarsest level's drawn days (stopping at the threshold, so it is cheap) when that level holds
    /// the whole history; with it dropped or holding today alone, the earlier answer stands.
    func updateHistoryIsLarge() {
        let coarsest = MapSimplification.coarsest
        guard let set = loaded[coarsest], set.value.period == .all else { return }
        coarsestIsLarge = MapTileMode.isLarge(withoutLocalDeletions(drawn[coarsest] ?? [], readAt: set.deletionSequence))
    }

    /// Pending tracks with `areas` cut out whatever their time (lines carry none, and pending points never
    /// reached the hub, so a confirmation does not cover them); `pending` itself when `areas` is empty.
    static func clipPending(_ pending: [DayTrack], to areas: [PurgedArea]) -> [DayTrack] {
        guard !areas.isEmpty else { return pending }
        return PurgedArea.clip(pending, fetchedAt: .distantPast, areas: areas)
    }

    /// Merged per day at the higher sequence (tombstones are permanent): a read answering late cannot restore a day.
    func loadDayDeletions() async {
        guard let read = try? await history.dayDeletions(), case let merged = dayDeletions.merging(read, uniquingKeysWith: max),
              merged != dayDeletions else { return }
        dayDeletions = merged
        updateHistoryIsLarge()
        drawGeneration += 1
        contentRevision += 1
    }
}
