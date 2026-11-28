#if os(iOS) || os(macOS)
import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// DAYS-FAST: a Days thumbnail drawn from tracks read before an area purge never shows the purged interior,
/// even once the area's zone is gone, and a later read (after the hub confirmed it) is left alone.
@Suite struct DayThumbnailPurgeTests {
    private let date = LocalDay(year: 2026, month: 11, day: 23)!
    private let circle = ZoneCircle(centre: Coordinate(latitude: 10.0045, longitude: 20), radiusMetres: 200)

    private var tracks: [LocalDay: DayTrack] {
        [date: DayTrack(date: date, lines: [
            TrackLine(
                coordinates: [Coordinate(latitude: 10, longitude: 20), Coordinate(latitude: 10.009, longitude: 20)],
                source: .phone, meanSpeed: 2, visits: 1)
        ])]
    }

    @Test func tracksReadBeforeThePurgeLoseItsInterior() {
        let read = Date(timeIntervalSince1970: 1_800_000_000)
        let area = PurgedArea(circle: circle, deletedAt: read.addingTimeInterval(60), confirmedAt: read.addingTimeInterval(120))
        let built = ThumbnailFragment.build(tracks, fetchedAt: read, clipCircles: [], purgedAreas: [area])
        let pieces = built[date] ?? []
        #expect(pieces.count == 2, "the route is cut in two at the purged area")
        let set = ZoneSet(circles: [circle])
        #expect(pieces.flatMap(\.points).allSatisfy { (set.distanceToEdge($0) ?? 0) > -0.01 })
    }

    @Test func tracksReadAfterTheConfirmationAreLeftAlone() {
        let deleted = Date(timeIntervalSince1970: 1_800_000_000)
        let area = PurgedArea(circle: circle, deletedAt: deleted, confirmedAt: deleted.addingTimeInterval(60))
        let built = ThumbnailFragment.build(tracks, fetchedAt: deleted.addingTimeInterval(120), clipCircles: [], purgedAreas: [area])
        #expect(built[date]?.count == 1)
    }

    /// Review rv-r3 medium 3: each day is clipped by its own read time, so a day read before the confirmation is
    /// cut while a fresh day read after it stays whole, whatever the oldest read time of the set.
    @Test func eachDayIsClippedByItsOwnReadTime() {
        let deleted = Date(timeIntervalSince1970: 1_800_000_000)
        let area = PurgedArea(circle: circle, deletedAt: deleted, confirmedAt: deleted.addingTimeInterval(60))
        let earlier = LocalDay(year: 2026, month: 11, day: 22)!
        var both = tracks
        both[earlier] = DayTrack(date: earlier, lines: tracks[date]!.lines)
        let built = ThumbnailFragment.build(
            both, fetchedAt: .distantPast,
            dayFetchedAt: [earlier: deleted.addingTimeInterval(-60), date: deleted.addingTimeInterval(120)],
            clipCircles: [], purgedAreas: [area])
        #expect(built[earlier]?.count == 2, "read before the purge: cut")
        #expect(built[date]?.count == 1, "read after the confirmation: whole")
    }
}
#endif
