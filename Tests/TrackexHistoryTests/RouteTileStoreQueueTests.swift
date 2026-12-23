import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHistory

/// A hub that holds every tile request until released, counting how many are open at once.
private actor HoldingTileHub: HubTileFetching {
    private var waiting: [(key: RouteTileKey, resume: CheckedContinuation<Void, Never>)] = []
    private var released = false
    private(set) var open = 0
    private(set) var mostOpen = 0
    private(set) var asked: [RouteTileKey] = []

    func tile(_ key: RouteTileKey, ifNoneMatch: String?) async throws -> HubResult<Data> {
        asked.append(key)
        open += 1
        mostOpen = max(mostOpen, open)
        if !released { await withCheckedContinuation { waiting.append((key, $0)) } }
        open -= 1
        if ifNoneMatch == "\"\(key)\"" { return .notModified }
        return .fresh(tilePayload(key, segments: 2), etag: "\"\(key)\"")
    }

    /// Holds the requests from now on again.
    func holdAgain() { released = false }

    func releaseAll() {
        released = true
        waiting.forEach { $0.resume.resume() }
        waiting = []
    }

    /// Answers the held request for `key` alone.
    func release(_ key: RouteTileKey) {
        waiting.filter { $0.key == key }.forEach { $0.resume.resume() }
        waiting.removeAll { $0.key == key }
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

    @Test func aCancelledLoadFinishesItsDownloadsAndDropsTheRestOfItsQueue() async {
        // M3: the map moved to another zoom. Claimed downloads end normally (no backoff), the rest is not asked for.
        let hub = HoldingTileHub()
        let directory = TempDirectory()
        let tiles = store(hub, directory)
        let keys = row(8)
        let stale = Task { await tiles.load(keys) }
        await waitFor { await hub.open == 4 }
        stale.cancel()
        await hub.releaseAll()
        _ = await stale.value
        #expect(Set(await hub.asked).count == 4, "nothing more was claimed after the cancel")
        #expect(keys.filter { tiles.cachedTile($0) != nil }.count == 4, "the claimed downloads were kept")
        // A later load of the dropped keys fetches them at once.
        _ = await tiles.load(keys)
        #expect(keys.allSatisfy { tiles.cachedTile($0) != nil })
    }

    @Test func aCancelledOwnerOfEverySlotStillDrainsANewDrawsQueue() async {
        // APP-07: the old zoom's batch holds all four slots and is cancelled by a distant camera move; the new
        // zoom's batch queues its keys, finds no free slot and returns. When the old downloads end, the new keys
        // are still fetched and handed on to be drawn, without another draw.
        let hub = HoldingTileHub()
        let directory = TempDirectory()
        let tiles = store(hub, directory)
        let old = row(4)
        let new = row(3, from: 500)
        let drawnAgain = Mutex<[RouteTileKey]>([])
        let stale = Task { await tiles.load(old) { changed in drawnAgain.withLock { $0 += changed } } }
        await waitFor { await hub.open == 4 }
        stale.cancel()
        _ = await tiles.load(new)
        #expect(await hub.open == 4, "the new batch found every slot taken")

        await hub.releaseAll()
        _ = await stale.value
        await waitFor { new.allSatisfy { tiles.cachedTile($0) != nil } }
        #expect(new.allSatisfy { tiles.cachedTile($0) != nil }, "the new zoom's keys were fetched")
        #expect(Set(drawnAgain.withLock { $0 }).isSuperset(of: new), "and their areas drawn again")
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

    @Test func aTileIsDrawnWhenItCompletesNotWhenItsDownloadGroupDrains() async {
        let hub = HoldingTileHub()
        let directory = TempDirectory()
        let tiles = store(hub, directory)
        let keys = row(4)
        let changed = Mutex<[RouteTileKey]>([])
        let draw = Task { await tiles.load(keys) { keys in changed.withLock { $0 += keys } } }
        await waitFor { await hub.open == 4 }
        // Another draw queues a key; the first worker takes it once a slot frees, and its reply stalls.
        let late = RouteTileKey(z: 10, x: 420, y: 483)!
        await tiles.load([late]) { keys in changed.withLock { $0 += keys } }
        await hub.release(keys[0])
        await waitFor { await hub.asked.contains(late) }
        await waitFor { changed.withLock { $0.contains(keys[0]) } }
        #expect(changed.withLock { $0 } == [keys[0]], "the completed tile is drawn while the rest still run")
        await hub.releaseAll()
        await draw.value
        #expect(Set(changed.withLock { $0 }) == Set(keys + [late]))
    }

    @Test func theProbeWaitsForASlotInTheSharedQueue() async {
        let hub = HoldingTileHub()
        let directory = TempDirectory()
        let tiles = store(hub, directory)
        let draws = Task { await tiles.load(row(4)) }
        await waitFor { await hub.open == 4 }
        // Four draw replies held open; a reload probes the tile route.
        let refresh = Task { await tiles.refresh() }
        _ = await refresh.value
        try? await Task.sleep(for: .milliseconds(100))
        #expect(await hub.open == 4, "the probe does not start a fifth download")
        await hub.releaseAll()
        _ = await draws.value
        #expect(await hub.mostOpen == 4)
        #expect(await hub.asked.contains(RouteTileStore.probeKey), "the probe runs once a slot frees")
    }

    @Test func aHubThatDropsTilesAndGetsThemBackTurnsThemOnAgain() async {
        let hub = TileHub()
        await hub.set(keyA, segments: 2, etag: "\"a\"")
        let directory = TempDirectory()
        let tiles = makeStore(hub, directory)
        #expect(await tiles.refresh().tilesAllowed)
        _ = await tiles.load([keyA])
        // The hub is downgraded to a build without tiles: a tile read answers 404.
        await hub.setWithoutTiles(true)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        #expect(await !tiles.refresh().tilesAllowed)
        // Restored: the next refresh's probe turns tiles on again.
        await hub.setWithoutTiles(false)
        #expect(await tiles.refresh().tilesAllowed, "no sticky off")
    }

    @Test func aPartialTileWhoseRetryFailsWaitsLongerAndIsNotAskedForMeanwhile() async throws {
        let hub = TileHub()
        await hub.setPartial(keyA, segments: 2)
        let directory = TempDirectory()
        let clock = TestClock()
        let tiles = makeStore(hub, directory, clock: clock)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        #expect(tiles.retryDate(for: [keyA]) == clock.now.addingTimeInterval(5))

        // The retry is answered 503: the next waits twice as long and nothing is asked before it.
        await hub.setFailingStatus(503)
        clock.advance(5)
        _ = await tiles.load([keyA])
        #expect(tiles.retryDate(for: [keyA]) == clock.now.addingTimeInterval(10))
        let asked = await hub.requests.count
        for _ in 0..<5 { _ = await tiles.load([keyA]) }
        #expect(await hub.requests.count == asked, "no request before the retry is due")

        // Unreachable at the next retry: the retry waits at least the reach backoff.
        await hub.setFailingStatus(nil)
        await hub.setReachable(false)
        clock.advance(10)
        _ = await tiles.load([keyA])
        let next = try #require(tiles.retryDate(for: [keyA]))
        #expect(next >= clock.now.addingTimeInterval(60))
        // Still partial when the hub is back: the wait keeps growing (5 s doubled three times), then ends with a final tile.
        await hub.setReachable(true)
        clock.advance(60)
        _ = await tiles.load([keyA])
        #expect(tiles.retryDate(for: [keyA]) == clock.now.addingTimeInterval(40))
        await hub.set(keyA, segments: 2, etag: "\"a\"")
        clock.advance(60)
        _ = await tiles.load([keyA])
        #expect(tiles.retryDate(for: [keyA]) == nil)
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

extension RouteTileStoreQueueTests {
    /// F-223: a draw asks for a tile whose download is running; a clear then makes that reply stale. The key is
    /// downloaded again, with no further draw.
    @Test func aKeyAskedForAgainWhileItsReplyGoesStaleStillArrives() async {
        let hub = HoldingTileHub()
        let directory = TempDirectory()
        let tiles = store(hub, directory)
        let draw = Task { await tiles.load([keyA]) }
        await waitFor { await hub.open == 1 }
        #expect(await tiles.load([keyA]).isEmpty, "already being downloaded")
        tiles.clear()
        await hub.releaseAll()
        #expect(await draw.value == [keyA])
        #expect(tiles.cachedTile(keyA)?.segmentCount == 2)
        #expect(await hub.asked == [keyA, keyA])
    }

    /// F-223: the memory is trimmed while a tile is revalidated, so the 304 has no tile to confirm.
    @Test func aKeyAskedForAgainWhileItsTileIsTrimmedStillArrives() async {
        let hub = HoldingTileHub()
        let directory = TempDirectory()
        let tiles = store(hub, directory)
        await hub.releaseAll()
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        _ = await tiles.refresh()
        await hub.holdAgain()
        let draw = Task { await tiles.load([keyA]) }
        await waitFor { await hub.open == 1 }
        tiles.trimMemory()
        #expect(await tiles.load([keyA]).isEmpty)
        await hub.releaseAll()
        #expect(await draw.value == [keyA])
        #expect(tiles.cachedTile(keyA)?.segmentCount == 2)
    }

    /// F-083: a first download that fails is remembered: the map learns when to ask again, the wait grows, no draw
    /// asks sooner, and a reload makes it due at once.
    @Test func aFirstDownloadThatFailsIsAskedForAgainAfterAGrowingWait() async {
        let hub = TileHub()
        await hub.set(keyA, segments: 2, etag: "\"a\"")
        await hub.setFailingStatus(503)
        let directory = TempDirectory()
        let clock = TestClock()
        let tiles = makeStore(hub, directory, clock: clock)
        _ = await tiles.refresh()
        #expect(await tiles.load([keyA]).isEmpty)
        #expect(tiles.retryDate(for: [keyA, keyB]) == clock.now.addingTimeInterval(5))
        for _ in 0..<5 { _ = await tiles.load([keyA]) }
        #expect(await hub.requests.count == 1, "no request before the retry is due")
        clock.advance(5)
        _ = await tiles.load([keyA])
        #expect(await hub.requests.count == 2)
        #expect(tiles.retryDate(for: [keyA]) == clock.now.addingTimeInterval(10))

        // Try Again: due now. A failure there still doubles the wait.
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        #expect(await hub.requests.count == 3)
        #expect(tiles.retryDate(for: [keyA]) == clock.now.addingTimeInterval(20))
        await hub.setFailingStatus(nil)
        _ = await tiles.refresh()
        #expect(await tiles.load([keyA]) == [keyA])
        #expect(tiles.retryDate(for: [keyA]) == nil)
    }

    /// A long pan with the hub away fills the memory of failed tiles: the newest keeps its date, although it is due
    /// before all the others, so the map draws it again; the one that failed longest ago goes.
    @Test func theNewestFailureKeepsItsRetryWhenTheMemoryIsFull() async {
        let hub = TileHub()
        await hub.setFailingStatus(503)
        let directory = TempDirectory()
        let clock = TestClock()
        let tiles = makeStore(hub, directory, clock: clock)
        _ = await tiles.refresh()
        let keys = row(RouteTileStore.queueLimit + 1)
        let first = Array(keys.dropLast())
        for key in first { _ = await tiles.load([key]) }
        clock.advance(5)
        for key in first { _ = await tiles.load([key]) }
        #expect(first.allSatisfy { tiles.retryDate(for: [$0]) == clock.now.addingTimeInterval(10) })
        _ = await tiles.load([keys[first.count]])
        #expect(tiles.retryDate(for: [keys[first.count]]) == clock.now.addingTimeInterval(5))
        #expect(tiles.retryDate(for: [keys[0]]) == nil)
        #expect(tiles.retryDate(for: [keys[1]]) != nil)
    }
}
