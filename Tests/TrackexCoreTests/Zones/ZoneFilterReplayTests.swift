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

    @Test func filterLaterDropsOnlyARepeatedFixWithinOneCall() {
        var state = ZoneFilterState()
        let filter = ZoneFilter()
        let points = [watchPoint(10, north: 0), watchPoint(10, north: 0), watchPoint(5, north: 40), watchPoint(20, north: 80)]
        let out = filter.filterLater(points, zones: [], state: &state) + filter.finish(zones: [], state: &state)
        #expect(out.map(\.timestamp.epochMilliseconds) == [start + 10_000, start + 5_000, start + 20_000])
    }

    /// Review of round 2: a relaunch on the same boot after the clock went back 60 s. The saved raw fix is stamped
    /// 100 s; the new, distinct fixes are stamped from 41 s. They are kept by spacing and logged as kept, so the
    /// filter must release them; only the saved fix itself, replayed, is refused.
    @Test func aClockRollbackKeepsDistinctEarlierFixes() throws {
        let filter = ZoneFilter()
        var state = ZoneFilterState()
        _ = filter.filterLater([watchPoint(90, north: 0), watchPoint(100, north: 30)], zones: [], state: &state)
        state = try relaunched(state)
        let saved = watchPoint(100, north: 30)
        #expect(state.isReplay(saved))
        #expect(!state.isReplay(watchPoint(41, north: 60)) && !state.isReplay(watchPoint(100, north: 31)))
        var spacing = PointSpacing()
        var logged: [Int64] = []
        var released: [Point] = []
        for fix in [saved, watchPoint(41, north: 60), watchPoint(51, north: 90), watchPoint(61, north: 120)] {
            // As the watch does: a replay is not kept; anything kept is logged and offered to the filter.
            guard !state.isReplay(fix), spacing.keep(fix, holdAfter: PointSpacing.watchHoldSeconds) != nil else { continue }
            logged.append(fix.timestamp.epochMilliseconds)
            released += filter.filterLater([fix], zones: [], state: &state)
        }
        released += filter.finish(zones: [], state: &state)
        #expect(logged == [start + 41_000, start + 51_000, start + 61_000])
        let times = released.map(\.timestamp.epochMilliseconds)
        #expect(times == [start + 100_000] + logged)
    }

    /// The replayed fix may be inside a zone by its accuracy: it is neither kept in the state nor released, however
    /// often it comes back after a relaunch.
    @Test func aReplayedUncertainFixStaysOut() throws {
        let zone = ZoneCircle(centre: Coordinate(latitude: 50, longitude: 10), radiusMetres: 100)
        let filter = ZoneFilter()
        var state = ZoneFilterState()
        var released = filter.filterLater([watchPoint(0, north: 200), watchPoint(10, north: 101)], zones: [zone], state: &state)
        state = try relaunched(state)
        released += filter.filterLater([watchPoint(10, north: 101)], zones: [zone], state: &state)
        #expect(state.previousRaw == nil && state.held == nil && state.previousRawInside)
        released += filter.filterLater([watchPoint(20, north: 200)], zones: [zone], state: &state)
        released += filter.finish(zones: [zone], state: &state)
        #expect(released.map(\.timestamp.epochMilliseconds) == [start, start + 20_000])
        #expect(released.map(\.breakBefore) == [false, true])
    }
}
