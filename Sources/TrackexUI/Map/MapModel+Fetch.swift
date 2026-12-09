import TrackexCore

extension MapModel {
    func noteHubDaysIfNeeded(_ value: HistoryValue<TrackSet>, period: TrackPeriod) async {
        guard period == .all, value.origin == .hub, !value.incomplete, tileRefresh.summary == nil, let routeTiles else {
            return
        }
        await routeTiles.noteHubDays(Set(value.value.days.map(\.date)))
    }

    func accept(_ value: HistoryValue<TrackSet>, at level: Int) {
        MapPerf.measure(.mainPrep) { acceptNow(value, at: level) }
    }

    private func acceptNow(_ value: HistoryValue<TrackSet>, at level: Int) {
        let previous = drawn[level]
        loaded[level] = value
        redraw(level)
        let unchanged = previous == drawn[level]
        if value.origin == .hub { lastFetchedAt = now() }
        if level == wantedLevel || displayedLevel == nil || displayedLevel == level {
            show(level, redraw: !unchanged)
        }
    }

    func handleFetchFailure(_ error: Error, period: TrackPeriod) {
        if let hubError = error as? HubError, hubError.holdsRecoveredHistory {
            holdRecoveredHistory(RouteTileRecoveryHold(hubError))
            return
        }
        guard displayedLevel == nil else { return }
        guard case .day = period else { return phase = .failed("History is unavailable. Check the connection to the hub.") }
        isStale = true
        staleCause = .unreachable
        if drawsFromTiles {
            phase = .ready
            contentRevision += 1
        }
    }
}
