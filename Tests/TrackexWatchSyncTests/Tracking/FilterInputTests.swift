import Foundation
import Testing
import TrackexCore
import TrackexWatchSync

/// The watch's own path from kept fixes to the queue: `[FilterInput].replay`.
@Suite struct FilterInputTests {
    private let zone = ZoneCircle(centre: Coordinate(latitude: 50.0005, longitude: 10.2), radiusMetres: 40)
    /// About 260 m north, through the zone.
    private let track = (0..<120).map { watchPoint($0 * 2) }

    private func replay(_ inputs: [FilterInput], from state: inout ZoneFilterState) -> [Point] {
        inputs.replay(through: ZoneFilter(), zones: [zone], state: &state)
    }

    @Test func aTrackThroughAZoneKeepsNoInsidePoint() {
        var state = ZoneFilterState()
        let kept = replay([.points(track), .finish], from: &state)
        #expect(!kept.isEmpty)
        let set = ZoneSet(circles: [zone])
        #expect(track.contains { set.contains($0) })
        #expect(!kept.contains { set.contains($0) })
    }

    @Test func theHeldPointSurvivesARestoreAndIsReleasedByFinish() throws {
        var whole = ZoneFilterState()
        let expected = replay([.points(track), .finish], from: &whole)
        #expect(expected.last?.timestamp == track.last?.timestamp)

        var first = ZoneFilterState()
        var kept = replay([.points(Array(track[..<60]))], from: &first)
        let stored = try JSONEncoder().encode(StoredFilterState(first))
        var restored = try JSONDecoder().decode(StoredFilterState.self, from: stored).state
        kept += replay([.points(Array(track[60...]))], from: &restored)
        #expect(kept.last?.timestamp != track.last?.timestamp, "the last point is held")
        kept += replay([.finish], from: &restored)
        #expect(kept == expected)
    }
}
