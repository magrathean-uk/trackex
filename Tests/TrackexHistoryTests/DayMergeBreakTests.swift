import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexHistory

/// A Watch route break that shares its instant with another hub point cuts the line before that instant, whether or
/// not anything is pending (#172).
@Suite struct DayMergeBreakTests {
    private func watch(_ seconds: Double, _ metres: Double, breaks: Bool = false) -> Point {
        var point = makePoint(noon(day2) + seconds, metresNorth: metres, source: .watch)
        point.breakBefore = breaks
        return point
    }

    private var route: [Point] { [watch(0, 0), watch(30, 30), watch(30, 30, breaks: true), watch(60, 60)] }
    private var unrelated: Point { makePoint(noon(day2) + 7_200, metresNorth: 0) }

    /// The Watch segments and their distance, as the day screen draws and counts them.
    private func expectCut(_ points: [Point], sourceLocation: SourceLocation = #_sourceLocation) {
        let mine = points.filter { $0.source == .watch }
        #expect(RouteSegments.split(mine).map(\.count) == [1, 1, 2], sourceLocation: sourceLocation)
        #expect(abs(DayStats(points: mine).distanceMetres - 30) < 0.001, sourceLocation: sourceLocation)
        #expect(mine.map(\.timestamp) == route.map(\.timestamp), "reply order", sourceLocation: sourceLocation)
    }

    @Test func hubOnlyAndMixedMergesAgree() {
        let alone = HistoryStore.dayPoints(hub: route, pending: [], undone: [])
        let mixed = HistoryStore.dayPoints(hub: route, pending: [unrelated], undone: [])
        expectCut(alone)
        expectCut(mixed)
        #expect(Array(mixed.dropLast()) == alone)
    }

    /// The tie lies across two pages; read from the hub, from the cache, with a point pending and once it is
    /// acknowledged.
    @Test func everyReadPathCutsTheSameWay() async throws {
        let rig = try Rig(clock: TestClock(noon(day2) + 10_000))
        let points = route
        await rig.hub.setDay(day2, [
            .init(nil, Array(points[0..<2]), "next", "a"), .init("next", Array(points[2...]), nil, "b")
        ])
        expectCut(try await rig.history.day(day2).value.points)

        await rig.hub.setFailure(.unreachable)
        let cached = try await rig.history.day(day2)
        #expect(cached.origin == .cache)
        expectCut(cached.value.points)

        _ = try await rig.store.pointSink.commit([unrelated], origin: .phone, endOfStream: true)
        let mixed = try await rig.history.day(day2)
        #expect(mixed.value.points.count == points.count + 1)
        expectCut(mixed.value.points)

        let batch = try #require(try await rig.store.formBatch())
        try await rig.store.markInFlight(batch.id)
        try await rig.store.acknowledgeBatch(batch.id)
        let acknowledged = try await rig.history.day(day2)
        #expect(acknowledged.value.points.count == points.count)
        expectCut(acknowledged.value.points)
    }
}
