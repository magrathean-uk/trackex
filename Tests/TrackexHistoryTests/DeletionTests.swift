import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexHistory

/// Tombstones applied to every cached and fetched history view (interface 8).
@Suite struct DeletionTests {
    /// Hub history for day 1, day 2 and day 10: each day a walk north straight through `deletedCircle`.
    private func scripted(_ rig: Rig) async {
        await rig.hub.setDays([.init(nil, [summary(day1), summary(day2), summary(day10)], nil, "d-1")])
        for day in [day1, day2, day10] { await rig.hub.setDay(day, [.init(nil, walk(on: day), nil, "p-\(day)")]) }
        await rig.hub.setTracks(.all, level: 3, [
            .init(nil, [straightTrack(day1), straightTrack(day2)], "t1", "t-1"), .init("t1", [straightTrack(day10)], nil, "t-2")
        ])
        await rig.hub.setTracks(.month(year: 2026, month: 3), level: 0, [
            .init(nil, [straightTrack(day1), straightTrack(day2), straightTrack(day10)], nil, "m-1")
        ])
    }

    private struct Views {
        var days: HistoryValue<[DaySummary]>
        var day1: HistoryValue<DayDetail>
        var day2: HistoryValue<DayDetail>
        var day10: HistoryValue<DayDetail>?
        var all: HistoryValue<TrackSet>
        var month: HistoryValue<TrackSet>

        var origins: Set<HistoryOrigin> {
            Set([days.origin, day1.origin, day2.origin, all.origin, month.origin] + (day10.map { [$0.origin] } ?? []))
        }
    }

    private func readAll(_ history: HistoryStore) async throws -> Views {
        Views(
            days: try await history.days(from: day1, to: day10),
            day1: try await history.day(day1), day2: try await history.day(day2), day10: try await history.day(day10),
            all: try await history.tracks(period: .all, level: 3),
            month: try await history.tracks(period: .month(year: 2026, month: 3), level: 0))
    }

    /// Day 1 deleted and the circle deleted at noon on the deletion day: day 1 is gone everywhere,
    /// day 2 has nothing inside the circle, day 10 (after `deleted_at`) is untouched.
    private func expectDeletedDataGone(_ views: Views) {
        #expect(views.days.value.map(\.date) == [day2, day10])
        #expect(views.day1.value.points.isEmpty)

        let points = views.day2.value.points
        let walked = walk(on: day2)
        #expect(points.count == walked.count - 7, "the seven points 210 m to 390 m north are inside the circle")
        #expect(clear(of: deletedCircle, points.map(\.coordinate)))
        #expect(points.filter(\.breakBefore).map(\.latitude) == [north(420)], "no line is drawn across the deleted area")
        if let detail10 = views.day10 { #expect(detail10.value.points == walk(on: day10)) }

        for tracks in [views.all, views.month] {
            #expect(tracks.value.days.map(\.date) == [day2, day10])
            let clipped = tracks.value.days[0].lines
            #expect(clipped.count == 2, "the line through the circle is cut in two at its rim")
            #expect(clipped.allSatisfy { clear(of: deletedCircle, $0.coordinates) })
            #expect(clipped.allSatisfy { $0.source == .phone && $0.visits == 1 })
            #expect(tracks.value.days[1] == straightTrack(day10), "a day after deleted_at is not clipped")
        }
    }

    @Test func aDeletedDayAndAreaAreGoneFromEveryCachedViewAtOnceWhileOffline() async throws {
        let rig = try Rig()
        await scripted(rig)
        let before = try await readAll(rig.history)
        #expect(before.days.value.count == 3)
        #expect(before.all.value.days.count == 3)

        await rig.hub.setFailure(.unreachable)
        rig.clock.set(noon(deletionDay))
        _ = try await rig.store.deleteLocally(.day(day1))
        _ = try await rig.store.deleteLocally(.area(deletedCircle))

        let after = try await readAll(rig.history)
        #expect(after.origins == [.cache])
        expectDeletedDataGone(after)
        // The scrubbed cache on disk serves a relaunch the same way.
        let relaunched = try await readAll(rig.relaunched())
        #expect(relaunched.origins == [.cache])
        expectDeletedDataGone(relaunched)
    }

    /// A hub with managed recovery is read on its own path (`readManaged`), without the cache: what was deleted on
    /// this phone is left out there too, before the hub has processed the deletion.
    @Test func aManagedReadShowsNoDeletedDataBeforeTheHubConfirms() async throws {
        let rig = try Rig()
        await scripted(rig)
        await rig.hub.setRecoveryPosition(HubRecoveryPosition(identity: "fixture", generation: 2, revision: 10))
        #expect(try await readAll(rig.history).days.value.count == 3)

        rig.clock.set(noon(deletionDay))
        _ = try await rig.store.deleteLocally(.day(day1))
        _ = try await rig.store.deleteLocally(.area(deletedCircle))
        let after = try await readAll(rig.history)
        #expect(after.origins == [.hub])
        expectDeletedDataGone(after)
    }

    @Test func aResponseRequestedBeforeADeletionAndArrivingAfterItShowsNoDeletedData() async throws {
        let rig = try Rig()
        await scripted(rig)
        await rig.hub.hold()
        let history = rig.history
        async let days = history.days(from: day1, to: day10)
        async let detail1 = history.day(day1)
        async let detail2 = history.day(day2)
        async let all = history.tracks(period: .all, level: 3)
        async let month = history.tracks(period: .month(year: 2026, month: 3), level: 0)
        await rig.hub.waitUntilParked(5)

        rig.clock.set(noon(deletionDay))
        _ = try await rig.store.deleteLocally(.day(day1))
        _ = try await rig.store.deleteLocally(.area(deletedCircle))
        await rig.hub.release()

        let views = Views(
            days: try await days, day1: try await detail1, day2: try await detail2, day10: nil,
            all: try await all, month: try await month)
        #expect(views.origins == [.hub])
        expectDeletedDataGone(views)
    }

    @Test func aDayAfterAnAreasDeletedAtIsNotClippedAndALaterPointOnTheDeletionDayStays() async throws {
        let rig = try Rig()
        let deletedAt = noon(deletionDay)
        let earlier = makePoint(deletedAt - 3600, metresNorth: 300)
        let later = makePoint(deletedAt + 3600, metresNorth: 300)
        let outside = makePoint(deletedAt + 3700, metresNorth: 1000)
        await rig.hub.setDay(deletionDay, [.init(nil, [earlier, later, outside], nil, "p-1")])
        await rig.hub.setDay(day10, [.init(nil, walk(on: day10), nil, "p-2")])
        await rig.hub.setTracks(.day(day10), level: 1, [.init(nil, [straightTrack(day10)], nil, "t-1")])
        rig.clock.set(deletedAt)
        _ = try await rig.store.deleteLocally(.area(deletedCircle))
        rig.clock.advance()

        var broken = later
        broken.breakBefore = true
        broken.cutBefore = true  // the start the scrub made (APP-01)
        #expect(try await rig.history.day(deletionDay).value.points == [broken, outside], "no line from the removed point")
        #expect(try await rig.history.day(day10).value.points == walk(on: day10))
        #expect(try await rig.history.tracks(period: .day(day10), level: 1).value.days == [straightTrack(day10)])
        #expect(TombstoneScrub.latestDay(of: Date(timeIntervalSince1970: deletedAt)) == LocalDay("2026-03-06"))
    }

    @Test func aConfirmedDeletionRefetchesTheAffectedEntries() async throws {
        let rig = try Rig()
        await scripted(rig)
        await rig.hub.setTracks(.year(2027), level: 2, [.init(nil, [], nil, "y-1")])
        _ = try await readAll(rig.history)
        _ = try await rig.history.tracks(period: .year(2027), level: 2)

        rig.clock.set(noon(deletionDay))
        let ticket = try await rig.store.deleteLocally(.day(day1))
        try await rig.store.markInFlight(ticket.id.rawValue)
        rig.clock.advance()
        try await rig.store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 21)
        await rig.history.invalidate(after: .day(day1))

        // After the confirmation the hub shows day 1 again, holding only a point recorded later.
        rig.clock.advance()
        await rig.hub.clearRequests()
        await rig.hub.setDays([.init(nil, [summary(day1, distance: 0), summary(day2), summary(day10)], nil, "d-1")])
        let refreshed = try await readAll(rig.history)
        _ = try await rig.history.tracks(period: .year(2027), level: 2)
        #expect(refreshed.days.value.map(\.date) == [day1, day2, day10], "a reply requested after the confirmation is shown")
        let tags = Dictionary(grouping: await rig.hub.requests, by: \.route).mapValues { $0.map(\.ifNoneMatch) }
        #expect(tags["days"] == [nil], "the days list is refetched although its tag is unchanged")
        #expect(tags["day 2026-03-01"] == [nil])
        #expect(tags["day 2026-03-02"] == ["p-2026-03-02"], "an unaffected day keeps its tag")
        #expect(tags["tracks all--3"] == [nil, nil])
        #expect(tags["tracks month-2026-03-0"] == [nil])
        #expect(tags["tracks year-2027-2"] == ["y-1"])

        // An area may touch any day: every entry is refetched.
        await rig.history.invalidate(after: .area(deletedCircle))
        await rig.hub.clearRequests()
        _ = try await rig.history.tracks(period: .year(2027), level: 2)
        _ = try await rig.history.day(day2)
        #expect(await rig.hub.requests.map(\.ifNoneMatch) == [nil, nil])
    }

    /// The review's clock case: tracks read at 10:01, the phone clock set back, the day deleted at 10:00. The
    /// deletion's `deleted_at` is older than the read, but its store sequence is newer, so the map drops the day.
    @Test func aDeletionAfterTheClockWentBackIsStillNewerThanTheRead() async throws {
        let rig = try Rig()
        await scripted(rig)
        let read = try await rig.history.tracks(period: .all, level: 3)
        #expect(read.value.days.map(\.date).contains(day1))
        rig.clock.advance(-60)
        _ = try await rig.store.deleteLocally(.day(day1))
        let deletion = try #require(try await rig.store.historyTombstones().last)
        #expect(deletion.deletedAt < read.fetchedAt)
        let sequence = try #require(try await rig.history.dayDeletions()[day1])
        #expect(sequence > read.deletionSequence)

        // A read scrubbed after the deletion carries its sequence and no longer holds the day.
        let next = try await rig.history.tracks(period: .all, level: 3)
        #expect(next.deletionSequence == sequence)
        #expect(!next.value.days.map(\.date).contains(day1))
    }

    /// #75: after a completed purge with no active zone, a route recorded later through the former area is shown
    /// and exported; the history values carry the purge, so nothing else clips it.
    @Test func aRouteRecordedAfterACompletedPurgeIsNeitherScrubbedNorClipped() async throws {
        let rig = try Rig()
        rig.clock.set(noon(deletionDay))
        let ticket = try await rig.store.deleteLocally(.area(deletedCircle))
        try await rig.store.markInFlight(ticket.id.rawValue)
        rig.clock.advance()
        try await rig.store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 0)
        await rig.hub.setDay(day10, [.init(nil, walk(on: day10), nil, "p-1")])
        await rig.hub.setTracks(.day(day10), level: 1, [.init(nil, [straightTrack(day10)], nil, "t-1")])

        #expect(try await rig.history.day(day10).value.points == walk(on: day10))
        #expect(try await rig.history.tracks(period: .day(day10), level: 1).value.days == [straightTrack(day10)])
        #expect(try await rig.history.clipCircles().isEmpty, "the map, day map and export clip nothing")
        let areas = try await rig.history.purgedAreas()
        #expect(areas.map(\.circle) == [deletedCircle], "views keep clipping what was read before the purge")
        #expect(areas.first?.confirmedAt != nil)
    }
}
