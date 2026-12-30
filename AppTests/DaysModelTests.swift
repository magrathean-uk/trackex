import Foundation
import Testing
import TrackexCore
import TrackexUI
@testable import Trackex

/// B13-TABS fix round: the Days index, local deletions, change following and clip safety.
@MainActor
@Suite struct DaysModelTests {
    private let d1 = LocalDay(year: 2026, month: 11, day: 23)!
    private let d2 = LocalDay(year: 2026, month: 11, day: 24)!
    private let d3 = LocalDay(year: 2026, month: 11, day: 25)!, today = LocalDay(year: 2026, month: 11, day: 25)!
    private let old = LocalDay(year: 2011, month: 5, day: 2)!

    private func summary(_ date: LocalDay, speed: Double = 2) -> DaySummary {
        DaySummary(date: date, distanceMetres: 1000, durationSeconds: 600, maxSpeed: speed, pointCount: 10)
    }

    /// A route from (10, 20) one kilometre north.
    private func track(_ date: LocalDay) -> DayTrack {
        DayTrack(date: date, lines: [
            TrackLine(
                coordinates: [Coordinate(latitude: 10, longitude: 20), Coordinate(latitude: 10.009, longitude: 20)],
                source: .phone, meanSpeed: 2, visits: 1)
        ])
    }

    private func model(
        _ history: FakeDaysHistory, zones: (any ZoneStoring)? = nil, deletions: (any DeletionCoordinator)? = nil
    ) -> DaysModel {
        DaysModel(history: history, zones: zones, deletions: deletions, isOffline: { false }, today: { today })
    }

    /// Waits for `condition` for up to ten seconds of wall time.
    private func until(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(condition(), "timed out waiting for \(what)")
    }

    // MARK: 1. The index comes from /days

    @Test func aFailedTrackReadLeavesTheIndexWithRowsWithoutThumbnails() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1), summary(d2)]
        history.tracksFail = true
        let days = model(history)
        await days.load()
        await days.thumbnailsSettled()
        #expect(days.phase == .ready)
        #expect(days.days.map(\.date) == [d1, d2])
        #expect(days.thumbnails.isEmpty)
        let unknown = days.days.map(\.date).filter { days.thumbnailUnavailable(summary($0)) }
        #expect(unknown == [d1, d2], "a route that could not be read is not a day without one")
        // Read after all: only the day the hub has no line for is a day without one.
        history.tracksFail = false
        history.tracks = [track(d1)]
        await days.load()
        await days.thumbnailsSettled()
        #expect(days.thumbnails[d1] != nil)
        #expect(!days.thumbnailUnavailable(summary(d2)))
    }

    @Test func aRecoveryHoldWithdrawsDisplayedRowsAndThumbnails() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1)]
        history.tracks = [track(d1)]
        let days = model(history)
        await days.load()
        await days.thumbnailsSettled()
        #expect(days.days.count == 1)
        history.recoveryHeld = true
        await days.load()
        #expect(days.phase == .failed)
        #expect(days.recoveryHeld)
        #expect(days.days.isEmpty)
        #expect(days.thumbnails.isEmpty)
        #expect(DaysStateText.unavailable(offline: true, cause: days.cacheCause, held: days.held).title == "History is held")
        // The hold ends with the same history: the withdrawn thumbnails are read again.
        history.recoveryHeld = false
        await days.load()
        await days.thumbnailsSettled()
        #expect(days.days.count == 1)
        #expect(days.thumbnails[d1] != nil)
    }

    /// Round 2, ruling 4: no fixed decade windows. A day in 2030 or 1989 is listed, from one read whose
    /// saved copy does not change with the date.
    @Test func aDayInAnyYearIsListedFromOneWholeIndexRead() async {
        let history = FakeDaysHistory()
        let future = LocalDay(year: 2030, month: 1, day: 1)!, past = LocalDay(year: 1989, month: 12, day: 31)!
        history.index = [summary(past), summary(d1), summary(future)]
        let days = model(history)
        await days.load()
        #expect(Set(days.days.map(\.date)) == [past, d1, future])
        #expect(history.windows.count == 1, "one read, one saved copy")
        let first = history.windows.first
        await days.load()
        #expect(history.windows.last?.0 == first?.0 && history.windows.last?.1 == first?.1)
    }

    // MARK: 2. A local deletion leaves at once

    @Test func aLocalDeletionLeavesAtOnceAndACacheMissKeepsItGone() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1), summary(d2, speed: 40)]
        history.tracks = [track(d1), track(d2)]
        let days = model(history)
        await days.load()
        #expect(days.summary(today: today).fastest?.date == d2)
        // Offline, and the saved copy's key does not match: every read fails.
        history.daysFail = true
        history.tracksFail = true
        await days.historyChanged(deletion: .day(d2))
        #expect(days.days.map(\.date) == [d1])
        #expect(days.tracks[d2] == nil)
        #expect(days.summary(today: today).fastest?.date == d1)
        await days.load()  // pull to refresh repeats the miss
        #expect(days.phase == .ready)
        #expect(days.days.map(\.date) == [d1])
    }

    @Test func aPendingDeletionHidesTheDayOnACacheMissWithoutAnEvent() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1), summary(d2)]
        let deletions = FakeDeletions()
        let days = model(history, deletions: deletions)
        await days.load()
        #expect(days.days.count == 2)
        deletions.pendingTargets = [.day(d2)]
        history.daysFail = true
        await days.load()
        #expect(days.days.map(\.date) == [d1])
    }

    // MARK: 3. Changes while mounted

    @Test func aRefreshAskedDuringALoadRunsAfterIt() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1)]
        // The index read: the tracks no longer hold a load (#179).
        history.holdNextIndex()
        let days = model(history)
        let first = Task { await days.load() }
        await until("the first read to park") { history.parked }
        history.index = [summary(d1), summary(d3)]
        await days.historyChanged(deletion: nil)  // returns at once: queued behind the running read
        history.release()
        await first.value
        #expect(days.days.map(\.date) == [d1, d3])
    }
}

extension DaysModelTests {
    // MARK: 4. Clip safety

    @Test func aFailedClipCircleReadDrawsNoThumbnail() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1)]
        history.tracks = [track(d1)]
        history.circlesFail = true
        let days = model(history)
        await days.load()
        await days.thumbnailsSettled()
        #expect(days.clipCircles == nil)
        #expect(days.thumbnails.isEmpty)
        #expect(days.thumbnailUnavailable(summary(d1)), "unknown, not a day without a route")
        #expect(days.days.map(\.date) == [d1], "the row stays, without a thumbnail")
        history.circlesFail = false
        await days.load()
        await days.thumbnailsSettled()
        #expect(days.thumbnails[d1] != nil)
    }

    /// Round 2, ruling 5: a refresh that read the index before a deletion, which the hub confirmed before the
    /// refresh read pending deletions, does not publish the deleted day again.
    @Test func aRefreshBegunBeforeADeletionDoesNotRepublishTheDay() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1), summary(d2, speed: 40)]
        let days = model(history, deletions: FakeDeletions())
        await days.load()
        history.holdNextIndexAfterRead()
        let refresh = Task { await days.load() }
        await until("the refresh to park after its index read") { history.parked }
        // Deleted from Map and confirmed at once: nothing is pending any more.
        history.index = [summary(d1)]
        history.holdNextIndexAfterRead()  // parks the queued reread too, so the first read's publish can be seen
        await days.historyChanged(deletion: .day(d2))
        history.release()
        await until("the queued reread to park") { history.parked }
        #expect(days.days.map(\.date) == [d1], "the stale read published the deleted day")
        #expect(days.summary(today: today).fastest?.date == d1)
        history.release()
        await refresh.value
        #expect(days.days.map(\.date) == [d1])
    }

    /// Round 2, ruling 2: while an area deletion is unconfirmed the summary and the rows show "Updating"
    /// with no figures; they return once the hub confirms.
    @Test func anUnconfirmedAreaDeletionShowsUpdatingUntilConfirmed() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1), summary(d2, speed: 40)]
        let deletions = FakeDeletions()
        let circle = ZoneCircle(centre: Coordinate(latitude: 10.0045, longitude: 20), radiusMetres: 200)
        deletions.pendingTargets = [.area(circle)]
        let days = model(history, deletions: deletions)
        await days.load()
        #expect(days.summary(today: today).updating)
        #expect(days.days.allSatisfy { $0.figuresPending })
        #expect(DaysText.rowLabel(days.days[0]).hasSuffix("Updating"))
        deletions.pendingTargets = []
        await days.load()
        #expect(!days.summary(today: today).updating)
        #expect(days.summary(today: today).fastest?.date == d2)
    }

    /// A local area deletion marks the shown figures at once, offline included.
    @Test func aLocalAreaDeletionShowsUpdatingAtOnce() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1)]
        let days = model(history)
        await days.load()
        history.daysFail = true
        await days.historyChanged(deletion: .area(ZoneCircle(centre: Coordinate(latitude: 10, longitude: 20), radiusMetres: 50)))
        #expect(days.summary(today: today).updating)
    }

    /// Round 2, ruling 1: a second zone saved while the first zone's read is stalled clips the thumbnails at
    /// once; a draw uses the circles current when it is drawn, not a queued event.
    @Test func aSecondZoneSavedDuringAStalledReadClipsTheThumbnails() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1)]
        history.tracks = [track(d1)]
        let zones = StreamZones()
        let days = model(history, zones: zones)
        await days.load()
        await days.thumbnailsSettled()
        history.holdNextIndex()
        let refresh = Task { await days.load() }
        await until("the refresh to park on its index read") { history.parked }
        let follow = Task { await days.followZones() }
        let first = ZoneCircle(centre: Coordinate(latitude: 10.002, longitude: 20), radiusMetres: 100)
        let second = ZoneCircle(centre: Coordinate(latitude: 10.007, longitude: 20), radiusMetres: 100)
        zones.set([Zone(id: UUID(), name: "Home", circle: first)])
        await until("the first zone to reach the clip circles") { days.clipCircles?.contains(first) == true }
        zones.set([Zone(id: UUID(), name: "Home", circle: first), Zone(id: UUID(), name: "Work", circle: second)])
        await until("the second zone to reach the clip circles") { days.clipCircles?.contains(second) == true }
        await days.thumbnailsSettled()
        let set = ZoneSet(circles: [first, second])
        let points = days.thumbnails[d1]?.flatMap(\.points) ?? []
        #expect(days.thumbnails[d1]?.count == 3, "the route is cut at both zones")
        #expect(!points.isEmpty && points.allSatisfy { (set.distanceToEdge($0) ?? 0) > -0.01 })
        #expect(history.parked, "both zones were taken while the read was still stalled")
        history.release()
        await refresh.value
        follow.cancel()
        zones.finish()
    }

    // MARK: Notification tap

    @Test func aSuccessfulReArmKeepsTheRememberedContext() {
        #expect(AppModel.rearmSucceeded(restarted: true, permissionCause: nil))
        #expect(!AppModel.rearmSucceeded(restarted: false, permissionCause: nil), "blocked, or Location never answered")
        #expect(!AppModel.rearmSucceeded(restarted: true, permissionCause: .whileUsing))
    }

    // MARK: 5. The Settings chooser (item 5): the index alone

    /// The chooser lists rows without even starting a tracks read, and builds no thumbnails. Before item 5 it ran
    /// the Days pipeline, which reads the tracks. No read is held, so a tracks request fails here and cannot hang.
    @Test func aListOnlyModelReadsTheIndexWithoutTracksOrThumbnails() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1), summary(d2)]
        history.tracks = [track(d1), track(d2)]
        let days = DaysModel(history: history, zones: StreamZones(), isOffline: { false }, today: { today }, listOnly: true)
        await days.load()
        #expect(days.phase == .ready)
        #expect(days.days.map(\.date) == [d1, d2])
        await days.thumbnailsSettled()
        #expect(history.trackPeriods.isEmpty, "the chooser asked for the tracks")
        #expect(days.tracks.isEmpty)
        #expect(days.thumbnails.isEmpty)
        #expect(days.clipCircles == nil, "no clip circles were read")
    }

    @Test func aChooserRowReadsDateAndDistanceOrUpdating() {
        let locale = Locale(identifier: "en_GB")
        var day = DaySummary(date: d2, distanceMetres: 18_400, durationSeconds: 600, maxSpeed: 2, pointCount: 10)
        #expect(ChooseDayRow.distance(day, locale: locale) == DaysText.distance(18_400, locale: locale))
        #expect(ChooseDayRow.label(day, locale: locale)
            == "\(DaysText.fullDate(d2)), \(DaysText.spokenDistance(18_400, locale: locale))")
        day.figuresPending = true
        #expect(ChooseDayRow.distance(day, locale: locale) == "Updating")
        #expect(ChooseDayRow.label(day, locale: locale).hasSuffix(", Updating"))
        #expect(ChooseDayPurpose.delete.title == "Delete a day")
        #expect(ChooseDayPurpose.export.title == "Export a day")
    }
}
