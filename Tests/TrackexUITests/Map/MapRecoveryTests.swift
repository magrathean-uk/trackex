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

    /// U-F1: `MapRoot.init` builds a throwaway model on every re-render; it must not take the store's one
    /// observer slot from the live model.
    @Test func aDiscardedModelDoesNotStealTheRecoveryObserver() async throws {
        let reason = RouteTileRecoveryHold.recoveryInProgress
        let history = MapStubHistory(levels: [MapSimplification.coarsest: bigHistory(days: 3, vertices: 20)])
        let tiles = StubTiles(RouteTileRefresh(tilesAllowed: false, pending: [], recovery: .unverified))
        let live = MapModel(history: history, zones: nil, tiles: tiles)
        await live.load()
        do { _ = MapModel(history: history, zones: nil, tiles: tiles) }

        tiles.reportHold(reason)
        for _ in 0..<50 where live.recoveryHold == nil { await Task.yield() }

        #expect(live.recoveryHold == reason)
    }

    /// F-006: a refresh interrupted because the map went away is no answer: what the map knew stays.
    @Test func anInterruptedRefreshChangesNothing() async {
        let history = MapStubHistory(levels: [MapSimplification.coarsest: bigHistory(days: 3, vertices: 20)])
        let tiles = StubTiles(RouteTileRefresh(
            tilesAllowed: true, pending: [], recovery: .managed(identity: "fixture", generation: 2, revision: 8)))
        let model = MapModel(history: history, zones: nil, tiles: tiles)
        await model.load()
        let known = model.tileRefresh
        tiles.answer.withLock { $0 = .none }
        let interrupted = Task { await model.refreshTiles() }
        interrupted.cancel()
        await interrupted.value
        #expect(model.tileRefresh == known)
        #expect(!model.allDays.isEmpty)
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

    /// A zoom read from before a recovery does not stop the read that replaces it, and its late answer is dropped:
    /// the map used to stay at loading with nothing being read.
    @Test func anOldZoomReadDoesNotBlockItsReplacementAfterARecovery() async {
        let old = MapFixture.days(["2025-01-01", "2025-01-02"])
        let current = MapFixture.days(["2025-03-01", "2025-03-02", "2025-03-03"])
        let history = MapStubHistory(levels: [MapSimplification.coarsest: old, 0: old])
        let tiles = StubTiles(RouteTileRefresh(
            tilesAllowed: false, pending: [], recovery: .managed(identity: "fixture", generation: 2, revision: 8)))
        let model = MapModel(history: history, zones: nil, tiles: tiles)
        await model.load()

        await history.holdNextTracks()
        let zoom = Task { await model.zoomChanged(metresPerPoint: 1) }
        #expect(await history.waitUntilHolding())

        await history.setDays(current, level: 0)
        tiles.answer.withLock { $0.recovery = .managed(identity: "fixture", generation: 3, revision: 9) }
        await model.reload()
        await history.release()
        await zoom.value

        #expect(await history.trackCalls.map(\.level) == [MapSimplification.coarsest, 0, 0], "one replacement read")
        #expect(model.phase == .ready)
        #expect(model.displayedLevel == 0)
        #expect(model.allDays == current)
        #expect(!model.isFetching)
    }
}
