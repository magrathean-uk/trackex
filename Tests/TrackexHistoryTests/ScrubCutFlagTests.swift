import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexHistory

/// APP-01: the read's scrub tells the Day screen which surviving ends it made, even when a deleted detour leaves
/// both on the same side of the area (no kept edge crosses it). Synthetic points only.
@Suite("Scrub cut flags")
struct ScrubCutFlagTests {
    private func point(_ seconds: Double, east metres: Double) -> Point {
        Point(
            timestamp: Date(timeIntervalSince1970: 1_800_000_000 + seconds), utcOffsetMinutes: 0, latitude: 51,
            longitude: metres / 70_000, altitude: nil, horizontalAccuracy: 5, speed: 2, course: -1, source: .phone)
    }

    @Test("A deleted detour flags both surviving ends as cut")
    func detourEndsAreCut() {
        let area = ZoneCircle(centre: Coordinate(latitude: 51, longitude: 0), radiusMetres: 100)
        let scrub = TombstoneScrub(tombstones: [HistoryTombstone(
            target: .area(area), deletedAt: Date(timeIntervalSince1970: 1_900_000_000), confirmedAt: nil)])
        // West of the area, into it and back out to the west: the ends left are both west.
        let points = [point(0, east: -500), point(10, east: -200), point(20, east: 0), point(30, east: -210),
                      point(40, east: -520)]
        let page = PageRecord(cursor: nil, etag: nil, requestedAt: Date(), items: points, next: nil)
        let kept = scrub.detail([page]).flatMap(\.items)
        #expect(kept.count == 4)
        #expect(kept[1].cutAfter && !kept[1].cutBefore)
        #expect(kept[2].cutBefore && !kept[2].cutAfter)
        #expect(!kept[0].cutAfter && !kept[3].cutBefore)
    }
}
