import Foundation
import Testing
import TrackexCore
@testable import TrackexHistory

/// The tile summary and the revalidation cap (B3b): tiles are revalidated only when the hub's history moved,
/// at most once per interval, and the summary is kept for offline launches.
@Suite struct RouteTileSummaryStoreTests {
    @Test func aRefreshWhoseSummaryDidNotMoveRevalidatesNothing() async throws {
        let hub = TileHub()
        await hub.set(keyA, segments: 3, etag: "\"a1\"")
        await hub.setSummary(revision: "r1")
        let clock = TestClock()
        let directory = TempDirectory()
        let tiles = makeStore(hub, directory, clock: clock, revalidateInterval: 60)
        let first = await tiles.refresh()
        #expect(first.summary?.revision == "r1")
        #expect(first.summary?.vertices == 30_000)
        _ = await tiles.load([keyA])
        #expect(await hub.requests.count == 1)

        // Ten minutes of reloads with the history unchanged: the summary answers 304, no tile is asked for.
        for _ in 0..<10 {
            clock.advance(60)
            #expect(await tiles.refresh().summary?.revision == "r1")
            #expect(await tiles.load([keyA]).isEmpty)
        }
        #expect(await hub.requests.count == 1)
        #expect(await hub.summaryRequests.last == "\"r1\"")

        // The history moved: one revalidation of the tile.
        await hub.setSummary(revision: "r2")
        clock.advance(60)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        #expect(await hub.requests.count == 2)
        #expect(await hub.requests.last?.ifNoneMatch == "\"a1\"")
    }

    @Test func aMovingSummaryRevalidatesAtMostOncePerIntervalAndNeverLosesTheLastMove() async throws {
        let hub = TileHub()
        await hub.set(keyA, segments: 3, etag: "\"a1\"")
        await hub.setSummary(revision: "r1")
        let clock = TestClock()
        let directory = TempDirectory()
        let tiles = makeStore(hub, directory, clock: clock, revalidateInterval: 60)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        let start = tiles.revalidations
        // Uploads every ten seconds move the revision each time: no revalidation inside the minute.
        for step in 0..<5 {
            await hub.setSummary(revision: "u\(step)")
            clock.advance(10)
            _ = await tiles.refresh()
            _ = await tiles.load([keyA])
        }
        #expect(tiles.revalidations == start)
        #expect(await hub.requests.count == 1)
        // The first refresh past the minute picks up the last move.
        clock.advance(15)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        #expect(tiles.revalidations == start + 1)
        #expect(await hub.requests.count == 2)
    }

    @Test func aHubWithoutTheSummaryIsRevalidatedAtMostOncePerInterval() async throws {
        let hub = TileHub()
        await hub.set(keyA, segments: 3, etag: "\"a1\"")
        let clock = TestClock()
        let directory = TempDirectory()
        let tiles = makeStore(hub, directory, clock: clock, revalidateInterval: 60)
        #expect(await tiles.refresh().summary == nil)
        _ = await tiles.load([keyA])
        clock.advance(30)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        #expect(await hub.requests.count == 1)
        clock.advance(30)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        #expect(await hub.requests.count == 2)
    }

    @Test func theSummaryIsKeptForAnOfflineLaunchAndDroppedByAHubWithoutIt() async throws {
        let hub = TileHub()
        await hub.setSummary(revision: "r1")
        let directory = TempDirectory()
        _ = await makeStore(hub, directory).refresh()

        await hub.setReachable(false)
        let offline = await makeStore(hub, directory).refresh()
        #expect(offline.summary?.revision == "r1")
        #expect(offline.summary?.bounds != nil)

        await hub.setReachable(true)
        await hub.setSummary(revision: nil)
        #expect(await makeStore(hub, directory).refresh().summary == nil)
        await hub.setReachable(false)
        #expect(await makeStore(hub, directory).refresh().summary == nil)
    }
}
