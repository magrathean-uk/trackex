import Synchronization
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

    /// H4: a refresh that only reports a newer revision of the same recovery keeps the drawn history.
    @Test func aRevisionAdvanceKeepsDrawnHistory() async {
        let managed = RouteTileRefresh(
            tilesAllowed: false, pending: [], recovery: .managed(identity: "fixture", generation: 2, revision: 8))
        let history = MapStubHistory(levels: [MapSimplification.coarsest: bigHistory(days: 3, vertices: 20)])
        let tiles = StubTiles(managed)
        let model = MapModel(history: history, zones: nil, tiles: tiles)
        await model.load()
        let epoch = model.recoveryEpoch
        #expect(!model.allDays.isEmpty)

        tiles.answer.withLock { $0.recovery = .managed(identity: "fixture", generation: 2, revision: 9) }
        await model.reload()
        #expect(model.recoveryEpoch == epoch)
        #expect(!model.allDays.isEmpty)
        #expect(model.recoveryHold == nil)

        tiles.answer.withLock { $0.recovery = .managed(identity: "fixture", generation: 3, revision: 10) }
        await model.reload()
        #expect(model.recoveryEpoch > epoch)
    }
}
