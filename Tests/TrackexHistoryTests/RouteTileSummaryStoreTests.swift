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
        #expect(await hub.summaryRequests.last == "\"r1|0\"")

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

    // MARK: Review of d436696: deleted or purged data never drawn from the cache

    @Test func aDayDeletedWhileTheSummaryWaitsHoldsTilesBackAndDropsTheCache() async throws {
        // Blocker 1: the permission was decided on the deletions read before the summary request.
        let hub = TileHub()
        await hub.set(keyA, segments: 3, etag: "\"a1\"")
        await hub.setSummary(revision: "r1")
        let deletions = DeletionBox()
        let directory = TempDirectory()
        let tiles = makeStore(hub, directory, deletions: deletions)
        #expect(await tiles.refresh().tilesAllowed)
        _ = await tiles.load([keyA])
        #expect(tiles.cachedTile(keyA) != nil)

        await hub.setSummaryHook {
            deletions.state.withLock { $0 = RouteTileDeletionState(fingerprint: "1", hasUnconfirmed: true) }
        }
        let refresh = await tiles.refresh()
        #expect(!refresh.tilesAllowed)
        #expect(refresh.summary == nil)
        #expect(tiles.cachedTile(keyA) == nil)
        #expect(tiles.diskUsage == 0)
    }

    @Test func aSavedSummaryIsCheckedAgainstTheTilesOnAnOfflineLaunch() async throws {
        // Blocker 2: a summary saved before the tiles it condemns were dropped (a crash between the two) was
        // served offline unchecked, and the deleted day's tile drew.
        let hub = TileHub()
        await hub.set(keyA, segments: 3, etag: "\"a1\"")
        await hub.setSummary(revision: "r1", days: ["2025-06-01", "2025-06-02"], deletions: 1)
        let directory = TempDirectory()
        let first = makeStore(hub, directory)
        _ = await first.refresh()
        _ = await first.load([keyA])
        #expect(first.diskUsage > 0)

        // What the crash leaves: the newer summary (another client deleted 2025-06-02) saved, the tiles kept.
        let body = summaryBody(revision: "r2", days: ["2025-06-01"], deletions: 2)
        func field(_ text: String) -> Data { Data([UInt8(text.utf8.count), 0]) + Data(text.utf8) }
        try (field("\"r2|2\"") + field("0") + Data(body.utf8))
            .write(to: directory.url.appendingPathComponent("summary-v2.bin"))

        await hub.setReachable(false)
        let relaunched = makeStore(hub, directory)
        let refresh = await relaunched.refresh()
        _ = await relaunched.load([keyA])
        #expect(refresh.summary?.revision == "r2")
        #expect(relaunched.cachedTile(keyA) == nil)
        #expect(relaunched.diskUsage == 0)
    }

    @Test func anAreaPurgeThatLeavesItsDayListedDropsTheTilesBeforeTheirReply() async throws {
        // Blocker 3: the day list alone did not move, so the tiles holding the purged points stayed.
        let hub = TileHub()
        await hub.set(keyA, segments: 3, etag: "\"a1\"")
        await hub.setSummary(revision: "r1", days: ["2025-06-01"], deletions: 4)
        let directory = TempDirectory()
        let tiles = makeStore(hub, directory)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        #expect(tiles.cachedTile(keyA) != nil)

        await hub.setSummary(revision: "r2", days: ["2025-06-01"], deletions: 9)
        await hub.setTilesUnreachable(true)
        let refresh = await tiles.refresh()
        #expect(refresh.summary?.deletions == 9)
        _ = await tiles.load([keyA])
        #expect(tiles.cachedTile(keyA) == nil)

        await hub.setReachable(false)
        let relaunched = makeStore(hub, directory)
        _ = await relaunched.refresh()
        _ = await relaunched.load([keyA])
        #expect(relaunched.cachedTile(keyA) == nil)
    }

    @Test func aSavedSummaryFromBeforeALocalDeletionIsNotUsed() async throws {
        // Medium 11: the saved summary's box (a deleted outlier) could still fit the map at an offline launch.
        let hub = TileHub()
        await hub.setSummary(revision: "r1")
        let deletions = DeletionBox()
        let directory = TempDirectory()
        #expect(await makeStore(hub, directory, deletions: deletions).refresh().summary != nil)

        deletions.state.withLock { $0 = RouteTileDeletionState(fingerprint: "1", hasUnconfirmed: false) }
        await hub.setReachable(false)
        #expect(await makeStore(hub, directory, deletions: deletions).refresh().summary == nil)
    }

    @Test func aRevisionHeldByTheCapIsRevalidatedWhenTheCapEndsOnAnIdleMap() async throws {
        // Medium 8: a reply from before an upload landed current, and nothing asked for the tile again.
        let hub = TileHub()
        await hub.set(keyA, segments: 3, etag: "\"a1\"")
        await hub.setSummary(revision: "r1")
        let clock = TestClock()
        let directory = TempDirectory()
        let tiles = makeStore(hub, directory, clock: clock, revalidateInterval: 60)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        #expect(tiles.retryDate(for: [keyA]) == nil)

        await hub.set(keyA, segments: 4, etag: "\"a2\"")
        await hub.setSummary(revision: "r2")
        clock.advance(10)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        #expect(await hub.requests.count == 1)
        // The map is told when to draw again, and that draw asks for the tile with no further refresh.
        // Asked with no keys: the tile itself is complete, so it has no retry of its own (F-204).
        #expect(tiles.retryDate(for: [keyA]) == nil)
        let due = try #require(tiles.retryDate(for: []))
        #expect(due == clock.now.addingTimeInterval(50))
        clock.advance(50)
        #expect(await tiles.load([keyA]) == [keyA])
        #expect(tiles.cachedTile(keyA)?.segmentCount == 4)
        #expect(tiles.retryDate(for: []) == nil)
    }

    /// A day the hub has not built yet is listed whatever it holds. When it turns out to have no line it leaves the
    /// list, and nothing was deleted: the tiles stay. A day leaving between two built lists still drops them.
    @Test func aDayFoundToHaveNoLineOnceBuiltKeepsTheTiles() async throws {
        let hub = TileHub()
        await hub.set(keyA, segments: 3, etag: "\"a1\"")
        await hub.setSummary(revision: "r1", days: ["2025-06-01", "2025-06-02"], deletions: 1, cold: 1)
        let directory = TempDirectory()
        let tiles = makeStore(hub, directory)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        #expect(tiles.cachedTile(keyA) != nil)

        await hub.setSummary(revision: "r2", days: ["2025-06-01"], deletions: 1)
        _ = await tiles.refresh()
        #expect(tiles.cachedTile(keyA) != nil)
        #expect(tiles.diskUsage > 0)

        await hub.setSummary(revision: "r3", days: [], deletions: 1)
        _ = await tiles.refresh()
        #expect(tiles.cachedTile(keyA) == nil)
        #expect(tiles.diskUsage == 0)
    }

    /// A reload interrupted while it asks for the summary answers nothing and leaves the waits as they were.
    @Test func anInterruptedReloadLeavesTheRetriesOfFailedTiles() async {
        let hub = TileHub()
        await hub.setFailingStatus(503)
        let directory = TempDirectory()
        let clock = TestClock()
        let tiles = makeStore(hub, directory, clock: clock)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        let due = clock.now.addingTimeInterval(5)
        await hub.setSummaryHook { withUnsafeCurrentTask { $0?.cancel() } }
        #expect(await Task { await tiles.refresh() }.value == RouteTileRefresh.none)
        #expect(tiles.retryDate(for: [keyA]) == due)
        _ = await tiles.refresh()
        #expect(tiles.retryDate(for: [keyA]) == clock.now, "a whole reload makes it due at once")
    }
}

/// A `GET /v1/tiles/summary` body (the hub's format): `days` as the bitmap over their span.
func summaryBody(
    revision: String, days: [String], deletions: Int64 = 0, vertices: Int = 30_000, points: Int = 0, cold: Int = 0
) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let formatter = DateFormatter()
    formatter.calendar = calendar
    formatter.timeZone = calendar.timeZone
    formatter.dateFormat = "yyyy-MM-dd"
    let dates = days.sorted().compactMap { formatter.date(from: $0) }
    var bitmap = "null"
    if let first = dates.first, let last = dates.last {
        let span = calendar.dateComponents([.day], from: first, to: last).day! + 1
        var bytes = [UInt8](repeating: 0, count: (span + 7) / 8)
        for date in dates {
            let offset = calendar.dateComponents([.day], from: first, to: date).day!
            bytes[offset / 8] |= 1 << (offset % 8)
        }
        bitmap = #"{"first":"\#(days.sorted()[0])","span":\#(span),"bits":"\#(Data(bytes).base64EncodedString())"}"#
    }
    let bounds = #"{"west":0,"south":51,"east":0.1,"north":51.1}"#
    return #"{"revision":"\#(revision)","deletions":\#(deletions),"days":\#(bitmap),"day_count":\#(dates.count),"#
        + #""vertices":\#(vertices),"points":\#(points),"cold":\#(cold),"bounds":\#(bounds)}"#
}
