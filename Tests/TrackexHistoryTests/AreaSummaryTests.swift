import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexHistory

/// B13-TABS fix round: day summaries respect area tombstones. A summary carries no points, so a day an
/// unconfirmed area deletion touches is summed again from its scrubbed detail.
@Suite struct AreaSummaryTests {
    /// Day 2 walks north through `deletedCircle`; its fastest point (30 m/s) is inside the circle.
    private func scripted(_ rig: Rig, far: LocalDay? = nil) async {
        var points = walk(on: day2)
        points[10].speed = 30  // 300 m north, the circle's centre
        var days = [DaySummary(date: day2, distanceMetres: 600, durationSeconds: 600, maxSpeed: 30, pointCount: 21)]
        if let far { days.append(summary(far)) }
        await rig.hub.setDays([.init(nil, days, nil, "d-1")])
        await rig.hub.setDay(day2, [.init(nil, points, nil, "p-2")])
        var tracks = [straightTrack(day2)]
        if let far {
            tracks.append(DayTrack(date: far, lines: [
                TrackLine(coordinates: [coordinate(north: 50_000), coordinate(north: 51_000)], source: .phone, meanSpeed: 1, visits: 1)
            ]))
        }
        await rig.hub.setTracks(.all, level: 3, [.init(nil, tracks, nil, "t-1")])
    }

    @Test func aPurgedAreaOfflineLeavesTotalsAndFastestOfACachedDay() async throws {
        let rig = try Rig()
        await scripted(rig)
        _ = try await rig.history.days(from: day1, to: day10)
        _ = try await rig.history.day(day2)
        _ = try await rig.history.tracks(period: .all, level: 3)

        await rig.hub.setFailure(.unreachable)
        rig.clock.set(noon(deletionDay))
        _ = try await rig.store.deleteLocally(.area(deletedCircle))

        let days = try await rig.history.days(from: day1, to: day10)
        #expect(days.origin == .cache)
        let day = try #require(days.value.first { $0.date == day2 })
        #expect(day.maxSpeed == 1.5, "the 30 m/s point inside the purged area no longer counts")
        #expect(abs(day.distanceMetres - 360) < 1, "0-180 m and 420-600 m remain; no distance across the area")
        #expect(day.pointCount == 14)
    }

    @Test func aTouchedDayWithoutReadableDetailIsLeftOutNotShownWithRemovedPoints() async throws {
        let rig = try Rig()
        await scripted(rig, far: day1)
        _ = try await rig.history.days(from: day1, to: day10)
        _ = try await rig.history.tracks(period: .all, level: 3)

        await rig.hub.setFailure(.unreachable)
        rig.clock.set(noon(deletionDay))
        _ = try await rig.store.deleteLocally(.area(deletedCircle))

        let days = try await rig.history.days(from: day1, to: day10)
        #expect(days.value.map(\.date) == [day1], "day 1's track is 50 km away: kept as the hub summed it")
        #expect(days.value.first == summary(day1))
    }
}
