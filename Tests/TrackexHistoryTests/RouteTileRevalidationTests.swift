import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHistory

/// A tile whose check failed, or a partial one, waits for its retry however often the map draws and reloads.
@Suite struct RouteTileRevalidationTests {
    @Test func aFailedCheckBacksOffAcrossReloadsAndKeepsTheTile() async {
        let hub = TileHub()
        await hub.set(keyA, segments: 3, etag: "\"a1\"")
        let directory = TempDirectory()
        let clock = TestClock()
        let tiles = makeStore(hub, directory, clock: clock)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])

        _ = await tiles.refresh()
        await hub.setFailingStatus(503)
        for _ in 0..<5 { _ = await tiles.load([keyA]) }
        #expect(await hub.requests.count == 2, "one check, then none before its retry is due")
        #expect(tiles.cachedTile(keyA)?.segmentCount == 3)
        #expect(tiles.retryDate(for: [keyA]) == nil, "a saved tile is not reported missing")

        // 5 s, then 10 s, then 20 s, each held through a reload.
        for (wait, asked) in [(5.0, 3), (10.0, 4)] {
            clock.advance(wait - 1)
            _ = await tiles.refresh()
            _ = await tiles.load([keyA])
            #expect(await hub.requests.count == asked - 1)
            clock.advance(1)
            _ = await tiles.load([keyA])
            _ = await tiles.load([keyA])
            #expect(await hub.requests.count == asked)
        }

        // A 304 ends the waiting: the next reload checks at once.
        await hub.setFailingStatus(nil)
        clock.advance(20)
        #expect(await tiles.load([keyA]).isEmpty)
        #expect(await hub.requests.count == 5)
        #expect(await hub.requests.last?.ifNoneMatch == "\"a1\"")
        #expect(tiles.cachedTile(keyA)?.segmentCount == 3)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        #expect(await hub.requests.count == 6)
    }

    @Test func aFreshReplyEndsTheBackOff() async {
        let hub = TileHub()
        await hub.set(keyA, segments: 3, etag: "\"a1\"")
        let directory = TempDirectory()
        let clock = TestClock()
        let tiles = makeStore(hub, directory, clock: clock)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        _ = await tiles.refresh()
        await hub.setFailingStatus(503)
        _ = await tiles.load([keyA])

        await hub.setFailingStatus(nil)
        await hub.set(keyA, segments: 5, etag: "\"a2\"")
        clock.advance(5)
        #expect(await tiles.load([keyA]) == [keyA])
        #expect(tiles.cachedTile(keyA)?.segmentCount == 5)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        #expect(await hub.requests.count == 4)
    }

    @Test func aReloadDoesNotBringAPartialTilesRetryForward() async {
        let hub = TileHub()
        await hub.setPartial(keyA, segments: 2)
        let directory = TempDirectory()
        let clock = TestClock()
        let tiles = makeStore(hub, directory, clock: clock)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        for _ in 0..<5 {
            _ = await tiles.refresh()
            _ = await tiles.load([keyA])
        }
        #expect(await hub.requests.count == 1)
        #expect(tiles.cachedTile(keyA)?.segmentCount == 2)
        clock.advance(5)
        _ = await tiles.load([keyA])
        #expect(await hub.requests.count == 2)
    }
}

/// What a probe downloads or leaves reaches a draw; the holding hub is in `RouteTileStoreQueueTests.swift`.
@Suite struct RouteTileProbeCallbackTests {
    /// A draw's key queued behind the probe is downloaded once and reaches a draw, whichever of the probe and the
    /// draws is answered first.
    @Test(arguments: [true, false])
    func aKeyQueuedBehindTheProbeIsDrawnAgain(probeAnsweredFirst: Bool) async {
        let hub = HoldingTileHub()
        let directory = TempDirectory()
        let tiles = RouteTileStore(
            hub: hub, directory: directory.url, limits: .forDevice(), clock: TestClock().function,
            deletionState: { RouteTileDeletionState(fingerprint: "0", hasUnconfirmed: false) })
        let keys = row(3)
        let late = RouteTileKey(z: 10, x: 420, y: 483)!
        let changed = Mutex<[RouteTileKey]>([])
        let note: @Sendable ([RouteTileKey]) -> Void = { keys in changed.withLock { $0 += keys } }
        let draw = Task { await tiles.load(keys, onChange: note) }
        await waitFor { await hub.open == 3 }
        let refresh = Task { await tiles.refresh() }
        await waitFor { await hub.asked.contains(RouteTileStore.probeKey) }
        await tiles.load([late], onChange: note)
        #expect(await !hub.asked.contains(late), "every slot is taken")

        await hub.release(probeAnsweredFirst ? RouteTileStore.probeKey : keys[0])
        if probeAnsweredFirst {
            // Time for the probe to take what it must leave.
            try? await Task.sleep(for: .milliseconds(100))
        } else {
            await waitFor { await hub.asked.contains(late) }
        }
        await hub.releaseAll()
        await draw.value
        _ = await refresh.value
        await waitFor { changed.withLock { $0.contains(late) } }
        #expect(changed.withLock { $0.filter { $0 == late }.count } == 1)
        #expect(await hub.asked.filter { $0 == late }.count == 1)
        #expect(await hub.mostOpen == 4)
    }

    /// The probe's reply is not kept, so a draw that asks for its key meanwhile downloads it and is told.
    @Test func aDrawAskingForTheProbeKeyWhileTheProbeRunsIsDrawn() async {
        let hub = HoldingTileHub()
        let directory = TempDirectory()
        let tiles = RouteTileStore(
            hub: hub, directory: directory.url, limits: .forDevice(), clock: TestClock().function,
            deletionState: { RouteTileDeletionState(fingerprint: "0", hasUnconfirmed: false) })
        let refresh = Task { await tiles.refresh() }
        await waitFor { await hub.open == 1 }
        let changed = Mutex<[RouteTileKey]>([])
        let draw = Task { await tiles.load([RouteTileStore.probeKey]) { keys in changed.withLock { $0 += keys } } }
        try? await Task.sleep(for: .milliseconds(100))
        await hub.releaseAll()
        await draw.value
        _ = await refresh.value
        await waitFor { changed.withLock { !$0.isEmpty } }
        #expect(changed.withLock { $0 } == [RouteTileStore.probeKey])
        #expect(await hub.asked == [RouteTileStore.probeKey, RouteTileStore.probeKey])
    }
}
