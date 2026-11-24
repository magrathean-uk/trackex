import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexHistory

/// B13-TABS: day summaries and area tombstones. A summary carries no points, so every day an area deletion
/// the hub has not confirmed can touch is marked `figuresPending` (the Days list shows "Updating"), with no
/// detail read; the figures return with the first reply requested after the confirmation.
@Suite struct AreaSummaryTests {
    /// Day 2 walks north through `deletedCircle`; day 1's track is 50 km away but the hub summary may still
    /// hold a singleton (no track feature) inside the circle; day 10 lies after the deletion.
    private func scripted(_ rig: Rig) async {
        await rig.hub.setDays([.init(nil, [summary(day1), summary(day2), summary(day10)], nil, "d-1")])
        await rig.hub.setTracks(.all, level: 3, [.init(nil, [
            DayTrack(date: day1, lines: [
                TrackLine(coordinates: [coordinate(north: 50_000), coordinate(north: 51_000)], source: .phone, meanSpeed: 1, visits: 1)
            ]),
            straightTrack(day2), straightTrack(day10)
        ], nil, "t-1")])
    }

    @Test func anUnconfirmedAreaDeletionMarksEveryDayItCanTouchWithoutReadingDetail() async throws {
        let rig = try Rig()
        await scripted(rig)
        _ = try await rig.history.days(from: day1, to: day10)
        _ = try await rig.history.tracks(period: .all, level: 3)

        await rig.hub.setFailure(.unreachable)
        rig.clock.set(noon(deletionDay))
        let ticket = try await rig.store.deleteLocally(.area(deletedCircle))
        await rig.hub.clearRequests()

        let offline = try await rig.history.days(from: day1, to: day10)
        #expect(offline.origin == .cache)
        #expect(offline.value.map(\.date) == [day1, day2, day10], "no day vanishes")
        #expect(offline.value.map(\.figuresPending) == [true, true, false], "day 1 too: a singleton has no track")
        #expect(await rig.hub.requests.allSatisfy { !$0.route.hasPrefix("day ") }, "no detail read")

        // The hub confirms; a reply requested afterwards carries the hub's own figures again.
        await rig.hub.setFailure(nil)
        try await rig.store.markInFlight(ticket.id.rawValue)
        rig.clock.advance()
        try await rig.store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 7)
        await rig.history.invalidate(after: .area(deletedCircle))
        rig.clock.advance()
        let confirmed = try await rig.history.days(from: day1, to: day10)
        #expect(confirmed.origin == .hub)
        #expect(confirmed.value.allSatisfy { !$0.figuresPending })
    }
}
