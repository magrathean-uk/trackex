import Foundation
import Testing
import TrackexCore
import TrackexWatchSync

/// The watch's own path from kept fixes to the queue: `[FilterInput].replay`, from the app's linked source.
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

    /// A failed write leaves its inputs unpersisted and the saved state where it was: the next write replays them all
    /// from that state and releases what the writes would have released one by one.
    @Test func inputsKeptAfterAFailedWriteReleaseTheSamePoints() {
        let parts: [FilterInput] = [.points(Array(track[20..<70])), .points(Array(track[70...])), .finish]
        var saved = ZoneFilterState()
        _ = replay([.points(Array(track[..<20]))], from: &saved)

        var stepped = saved
        let oneByOne = parts.flatMap { replay([$0], from: &stepped) }
        var retried = saved
        let together = replay(parts, from: &retried)
        #expect(together == oneByOne)
        #expect(retried == stepped)
    }

    @Test func theFirstPointAfterAFinishedStretchStartsANewSegment() {
        var state = ZoneFilterState()
        let next = Array(track[100..<103])
        let kept = replay([.points(Array(track[80..<90])), .finish, .points(next), .finish], from: &state)
        #expect(kept.first { $0.timestamp == next[0].timestamp }?.breakBefore == true)
        #expect(kept.filter(\.breakBefore).count == 1)
    }
}
