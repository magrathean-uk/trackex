import Foundation
import Testing
import TrackexCore
@testable import TrackexHistory

/// A hub that holds every tile request until released, counting how many are open at once.
private actor HoldingTileHub: HubTileFetching {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private(set) var open = 0
    private(set) var mostOpen = 0
    private(set) var asked: [RouteTileKey] = []

    func tile(_ key: RouteTileKey, ifNoneMatch: String?) async throws -> HubResult<Data> {
        asked.append(key)
        open += 1
        mostOpen = max(mostOpen, open)
        if !released { await withCheckedContinuation { waiting.append($0) } }
        open -= 1
        return .fresh(tilePayload(key, segments: 2), etag: "\"\(key)\"")
    }

    func releaseAll() {
        released = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

/// Waits, by time, until `condition` holds or five seconds pass.
private func waitFor(_ condition: () async -> Bool) async {
    let deadline = Date().addingTimeInterval(5)
    while await !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
}

private func row(_ count: Int, from x: Int32 = 400) -> [RouteTileKey] {
    (0..<Int32(count)).map { RouteTileKey(z: 10, x: x + $0, y: 483)! }
}

@Suite struct RouteTileStoreQueueTests {
    private func store(_ hub: any HubTileFetching, _ directory: TempDirectory, clock: TestClock = TestClock()) -> RouteTileStore {
        RouteTileStore(
            hub: hub, directory: directory.url, limits: .forDevice(), clock: clock.function,
            deletionState: { RouteTileDeletionState(fingerprint: "0", hasUnconfirmed: false) })
    }

    @Test func downloadsShareFourSlotsAcrossDrawsAndQueueTheRest() async {
        let hub = HoldingTileHub()
        let directory = TempDirectory()
        let tiles = store(hub, directory)
        let keys = row(12)
        // Three draws over disjoint keys while the hub is slow.
        let draws = (0..<3).map { index in Task { await tiles.load(Array(keys[(index * 4)..<(index * 4 + 4)])) } }
        await waitFor { await hub.open == 4 }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(await hub.open == 4, "four downloads in total, not four per draw")
        await hub.releaseAll()
        for draw in draws { _ = await draw.value }
        #expect(await hub.mostOpen == 4)
        #expect(Set(await hub.asked) == Set(keys), "the queued keys are fetched as slots free")
        #expect(keys.allSatisfy { tiles.cachedTile($0) != nil })
    }

    @Test func aQueuedKeyNoLongerAskedForIsDroppedAndItsAreaDrawnAgain() async {
        let hub = HoldingTileHub()
        let directory = TempDirectory()
        let clock = TestClock()
        let tiles = store(hub, directory, clock: clock)
        let first = Task { await tiles.load(row(4)) }
        await waitFor { await hub.open == 4 }
        let gone = RouteTileKey(z: 10, x: 420, y: 483)!
        #expect(await tiles.load([gone]).isEmpty, "queued behind the four")
        clock.advance(RouteTileStore.queueLifetime + 1)
        await hub.releaseAll()
        let redraw = await first.value
        #expect(redraw.contains(gone), "its area is drawn again, which asks for it if it is still on screen")
        #expect(await !hub.asked.contains(gone))
        #expect(tiles.cachedTile(gone) == nil)
    }

    @Test func aPartialTileTellsTheMapWhenToAskAgain() async {
        let hub = TileHub()
        await hub.setPartial(keyA, segments: 2)
        let directory = TempDirectory()
        let clock = TestClock()
        let tiles = makeStore(hub, directory, clock: clock)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        #expect(tiles.retryDate(for: [keyA, keyB]) == clock.now.addingTimeInterval(5))
        await hub.set(keyA, segments: 2, etag: "\"a\"")
        clock.advance(5)
        _ = await tiles.load([keyA])
        #expect(tiles.retryDate(for: [keyA]) == nil)
    }

    @Test func aHubWithoutTilesTurnsThemOffUntilItServesThem() async {
        let hub = TileHub()
        await hub.setWithoutTiles(true)
        let directory = TempDirectory()
        let tiles = makeStore(hub, directory)
        #expect(await !tiles.refresh().tilesAllowed)
        #expect(await hub.probes == 1)
        await hub.setWithoutTiles(false)
        #expect(await tiles.refresh().tilesAllowed)
        // Served since launch: no more probes.
        _ = await tiles.refresh()
        #expect(await hub.probes == 2)
    }

    @Test func aDayTheHubNoLongerListsDropsTheCacheEvenAfterARelaunch() async throws {
        let hub = TileHub()
        await hub.set(keyA, segments: 2, etag: "\"a1\"")
        let directory = TempDirectory()
        let tiles = makeStore(hub, directory)
        _ = await tiles.refresh()
        let june13 = LocalDay("2026-06-13")!, june14 = LocalDay("2026-06-14")!, june15 = LocalDay("2026-06-15")!
        await tiles.noteHubDays([june13, june14])
        _ = await tiles.load([keyA])
        await tiles.noteHubDays([june13, june14, june15])
        #expect(tiles.cachedTile(keyA) != nil, "a new day only makes tiles stale")

        // 14 June deleted by another paired client; the phone relaunches with the tile on disk and the
        // hub then unreachable.
        let relaunched = makeStore(hub, directory)
        await relaunched.noteHubDays([june13, june15])
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.url.path)
        #expect(!files.contains { $0.hasSuffix(".tile") })
        await hub.setReachable(false)
        _ = await relaunched.load([keyA])
        #expect(relaunched.cachedTile(keyA) == nil, "nothing stored before the change is drawn")

        await tiles.noteHubDays([june13])
        #expect(tiles.cachedTile(keyA) == nil)
    }

    @Test func aCacheWithoutADayListIsDropped() async throws {
        let hub = TileHub()
        await hub.set(keyA, segments: 2, etag: "\"a1\"")
        let directory = TempDirectory()
        let tiles = makeStore(hub, directory)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        await tiles.noteHubDays([LocalDay("2026-06-13")!])
        #expect(tiles.cachedTile(keyA) == nil)
    }

    @Test func checkingDeletionsAloneDropsTheCacheAndHoldsTilesBack() async {
        let hub = TileHub()
        await hub.set(keyA, segments: 2, etag: "\"a1\"")
        let directory = TempDirectory()
        let deletions = DeletionBox()
        let tiles = makeStore(hub, directory, deletions: deletions)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        #expect(await tiles.checkDeletions())
        #expect(tiles.cachedTile(keyA) != nil)
        deletions.state.withLock { $0 = RouteTileDeletionState(fingerprint: "1", hasUnconfirmed: true) }
        #expect(await !tiles.checkDeletions())
        #expect(tiles.cachedTile(keyA) == nil)
    }
}
