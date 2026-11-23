import Foundation
import Testing
@testable import TrackexCore

private let metresPerDegree = Contract.earthRadiusMetres * .pi / 180
private let start: Int64 = 1_795_000_000_000

/// A watch point `seconds` after `start`, `north` metres from (lat 50, lon 10), its time cut to the millisecond.
private func watchPoint(_ seconds: Double, north: Double) -> Point {
    Point(timestamp: Date(epochMilliseconds: start + Int64(seconds * 1000)), utcOffsetMinutes: 0,
          latitude: 50 + north / metresPerDegree, longitude: 10, altitude: nil, horizontalAccuracy: 3,
          speed: 0, course: -1, source: .watch)
}

/// The filter state as the watch saves it: through the points' JSON form, as in the tracker's state file.
private func relaunched(_ state: ZoneFilterState) throws -> ZoneFilterState {
    let coder = (JSONEncoder(), JSONDecoder())
    func copy(_ point: Point?) throws -> Point? {
        try point.map { try coder.1.decode(Point.self, from: coder.0.encode($0)) }
    }
    return ZoneFilterState(previousRaw: try copy(state.previousRaw), previousRawInside: state.previousRawInside,
                           held: try copy(state.held))
}

/// Review of round 1: outside every zone, the stationary fix at 50 s is kept as a held point and saved in the filter
/// state. The app relaunches on the same boot while still tracking, Core Location replays that exact fix first, and
/// a fix 30 m away follows at 60 s. The fresh in-memory spacing keeps the replay, so only the filter can refuse it.
@Suite struct ZoneFilterReplayTests {
    private func session(filterReplay: (ZoneFilter, [Point], inout ZoneFilterState) -> [Point]) throws -> [Int64] {
        let filter = ZoneFilter()
        var spacing = PointSpacing()
        var state = ZoneFilterState()
        var released: [Point] = []
        for fix in [watchPoint(0, north: 0), watchPoint(50, north: 2)] {
            #expect(spacing.keep(fix, holdAfter: PointSpacing.watchHoldSeconds) != nil)
            released += filterReplay(filter, [fix], &state)
        }
        #expect(state.held?.timestamp.epochMilliseconds == start + 50_000)
        state = try relaunched(state)
        spacing = PointSpacing()
        for fix in [watchPoint(50, north: 2), watchPoint(60, north: 32)] {
            guard spacing.keep(fix, holdAfter: PointSpacing.watchHoldSeconds) != nil else { continue }
            released += filterReplay(filter, [fix], &state)
        }
        released += filter.finish(zones: [], state: &state)
        return released.map(\.timestamp.epochMilliseconds)
    }

    @Test func plainFilterReleasesTheReplayedFixTwice() throws {
        let times = try session { filter, points, state in filter.filter(points, zones: [], state: &state) }
        #expect(times.count == 4 && Set(times).count == 3)
    }

    @Test func filterLaterReleasesEveryTimestampOnce() throws {
        let times = try session { filter, points, state in filter.filterLater(points, zones: [], state: &state) }
        #expect(times == [start, start + 50_000, start + 60_000])
    }

    @Test func filterLaterDropsOlderAndRepeatedPointsWithinOneCall() {
        var state = ZoneFilterState()
        let filter = ZoneFilter()
        let points = [watchPoint(10, north: 0), watchPoint(10, north: 0), watchPoint(5, north: 40), watchPoint(20, north: 80)]
        let out = filter.filterLater(points, zones: [], state: &state) + filter.finish(zones: [], state: &state)
        #expect(out.map(\.timestamp.epochMilliseconds) == [start + 10_000, start + 20_000])
    }
}
