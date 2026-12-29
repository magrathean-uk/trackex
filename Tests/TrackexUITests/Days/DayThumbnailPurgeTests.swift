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

    /// A route as the hub sends it, what the deleted area does to it, and the state of its tile.
    struct StateCase: Sendable, CustomTestStringConvertible {
        let testDescription: String
        /// Latitudes on the 20 degree meridian, one list for each line.
        let lines: [[Double]]
        /// The state while the deleted area applies, and once the day is read after the confirmation.
        let before: DayThumbnailState
        let after: DayThumbnailState
    }

    /// The circle covers latitudes 10.0027 to 10.0063; 10.007 is outside it, near enough for the map to mask it.
    static let stateCases = [
        StateCase(testDescription: "a line that only comes near", lines: [[10.007, 10.012]], before: .drawn, after: .drawn),
        StateCase(testDescription: "a line far away", lines: [[11, 11.01]], before: .drawn, after: .drawn),
        StateCase(testDescription: "a line and a single point far away", lines: [[11, 11.01], [12]], before: .drawn, after: .drawn),
        StateCase(testDescription: "a line and a single point inside", lines: [[11, 11.01], [10.0045]], before: .drawn, after: .drawn),
        StateCase(testDescription: "a single point far away", lines: [[12]], before: .noLine, after: .noLine),
        StateCase(testDescription: "a single point inside", lines: [[10.0045]], before: .noLine, after: .noLine),
        StateCase(testDescription: "no line at all", lines: [], before: .noLine, after: .noLine),
        StateCase(testDescription: "a line through the area", lines: [[10, 10.009]], before: .clipped, after: .drawn),
        StateCase(testDescription: "a line that ends inside", lines: [[10, 10.0045]], before: .clipped, after: .drawn),
        StateCase(testDescription: "one inside, one far away", lines: [[10.0044, 10.0046], [11, 11.01]], before: .clipped, after: .drawn),
        StateCase(testDescription: "a line inside", lines: [[10.0044, 10.0046]], before: .hidden, after: .drawn),
        StateCase(testDescription: "a line inside, a point far away", lines: [[10.0044, 10.0046], [12]], before: .hidden, after: .drawn)
    ]

    /// Only what a tile could draw decides its state: neither the circles a line carries for the map's renderer nor a
    /// point without a line counts as a part of the route that was taken away.
    @Test(arguments: stateCases)
    func theStateFollowsWhatCouldBeDrawn(_ route: StateCase) {
        let deleted = Date(timeIntervalSince1970: 1_800_000_000)
        let confirmed = deleted.addingTimeInterval(60)
        let track = DayTrack(date: date, lines: route.lines.map { latitudes in
            TrackLine(
                coordinates: latitudes.map { Coordinate(latitude: $0, longitude: 20) }, source: .phone, meanSpeed: 2, visits: 1)
        })
        func state(confirmedAt: Date?, readAt: Date) -> DayThumbnailState? {
            ThumbnailFragment.buildContent(
                [date: track], fetchedAt: .distantPast, dayFetchedAt: [date: readAt], clipCircles: [],
                purgedAreas: [PurgedArea(circle: circle, deletedAt: deleted, confirmedAt: confirmedAt)])[date]?.state
        }
        #expect(state(confirmedAt: nil, readAt: deleted.addingTimeInterval(30)) == route.before, "not confirmed yet")
        #expect(state(confirmedAt: confirmed, readAt: deleted.addingTimeInterval(30)) == route.before, "read before the confirmation")
        #expect(state(confirmedAt: confirmed, readAt: confirmed.addingTimeInterval(60)) == route.after, "read after the confirmation")
    }

    @Test func aLineThatOnlyComesNearIsMaskedForTheMap() {
        let near = TrackLine(
            coordinates: [10.007, 10.012].map { Coordinate(latitude: $0, longitude: 20) }, source: .phone, meanSpeed: 2, visits: 1)
        #expect(near.clipped(outside: [circle]) != [near], "the control case above really has a change of masks only")
    }
}
#endif
