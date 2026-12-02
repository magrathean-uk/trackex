import Testing
import TrackexCore
@testable import TrackexUI

@MainActor
@Suite struct MapRecoveryTests {
    @Test func recoveryHoldDropsHubGeometryButKeepsSafePendingTracks() async {
        let pendingDay = LocalDay("2025-06-01")!
        let pending = [DayTrack(date: pendingDay, lines: [MapFixture.line([(0, 0), (100, 100)])])]
        let reason = RouteTileRecoveryHold.recoveryInProgress
        let answer = RouteTileRefresh(tilesAllowed: false, pending: pending, recovery: .held(reason))
        let history = MapStubHistory(levels: [MapSimplification.coarsest: bigHistory(days: 3, vertices: 20)])
        let model = MapModel(history: history, zones: nil, tiles: StubTiles(answer))

        await model.load()

        #expect(model.allDays.isEmpty)
        #expect(model.drawn.isEmpty)
        #expect(model.visiblePending.map(\.date) == [pendingDay])
        #expect(!model.drawsFromTiles)
        #expect(model.recoveryHold == reason)
        #expect(model.phase == .failed(reason.mapCaption))
    }
}
