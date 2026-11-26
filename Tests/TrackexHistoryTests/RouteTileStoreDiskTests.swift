import Foundation
import Testing
import TrackexCore
@testable import TrackexHistory

/// Partial tiles (no ETag, no-store) and the disk cache's cap; the hub and store helpers are in
/// `RouteTileStoreTests.swift`.
@Suite struct RouteTileStoreDiskTests {
    @Test func aPartialTileIsDrawnButNeverStoredAndIsAskedForAgainOnTheNextView() async throws {
        let hub = TileHub()
        await hub.setPartial(keyA, segments: 2)
        let directory = TempDirectory()
        let clock = TestClock()
        let tiles = makeStore(hub, directory, clock: clock)
        #expect(await tiles.refresh().hasCache == false)
        #expect(await tiles.load([keyA]) == [keyA])
        #expect(tiles.cachedTile(keyA)?.segmentCount == 2)
        let file = directory.url.appendingPathComponent("10-426-483.tile")
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(tiles.diskUsage == 0)
        // The map's draws within the retry time ask nothing.
        #expect(await tiles.load([keyA]).isEmpty)
        #expect(await hub.requests.count == 1)
        // The next view after it asks again, without a tag; the hub is warm now and the tile is final.
        clock.advance(6)
        await hub.set(keyA, segments: 3, etag: "\"a1\"")
        #expect(await tiles.load([keyA]) == [keyA])
        #expect(tiles.cachedTile(keyA)?.segmentCount == 3)
        #expect(await hub.requests.last?.ifNoneMatch == nil)
        #expect(FileManager.default.fileExists(atPath: file.path))
        // Final: no more requests in this generation.
        clock.advance(60)
        #expect(await tiles.load([keyA]).isEmpty)
        #expect(await hub.requests.count == 2)
        #expect(await tiles.refresh().hasCache)

        // A relaunch over a partial tile that replaced it in memory keeps the last final file only.
        await hub.setPartial(keyA, segments: 1)
        _ = await tiles.refresh()
        #expect(await tiles.load([keyA]) == [keyA])
        #expect(tiles.cachedTile(keyA)?.segmentCount == 1)
        let relaunched = makeStore(hub, directory, clock: clock)
        #expect(await relaunched.refresh().hasCache)
        await hub.setReachable(false)
        _ = await relaunched.load([keyA])
        #expect(relaunched.cachedTile(keyA)?.segmentCount == 3)
    }

    @Test func anUntaggedTileFileIsNotFinalAndIsRemoved() async throws {
        let hub = TileHub()
        await hub.setReachable(false)
        let directory = TempDirectory()
        try FileManager.default.createDirectory(at: directory.url, withIntermediateDirectories: true)
        let file = directory.url.appendingPathComponent("10-426-483.tile")
        try (Data([0, 0]) + tilePayload(keyA, segments: 2)).write(to: file)
        let tiles = makeStore(hub, directory)
        _ = await tiles.refresh()
        #expect(await tiles.load([keyA]).isEmpty)
        #expect(tiles.cachedTile(keyA) == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func theDiskCacheIsCappedAndEvictsTheLeastRecentlyUsedTile() async throws {
        let hub = TileHub()
        for key in [keyA, keyB, keyC] { await hub.set(key, segments: 100, etag: "\"\(key)\"") }
        // Each file: 2 + 12-byte tag + 24 + 800 bytes of payload.
        let size = 838
        let directory = TempDirectory()
        let clock = TestClock()
        let tiles = makeStore(hub, directory, clock: clock, diskLimit: 2_000)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        clock.advance(10)
        _ = await tiles.load([keyB])
        #expect(tiles.diskUsage == 2 * size)
        // A is revalidated (304) after B was written, so B is the least recently used.
        clock.advance(10)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        #expect(await hub.requests.last?.ifNoneMatch == "\"10/426/483\"")
        clock.advance(10)
        _ = await tiles.load([keyC])
        let files = Set(try FileManager.default.contentsOfDirectory(atPath: directory.url.path))
        #expect(files.isSuperset(of: ["10-426-483.tile", "10-428-483.tile"]))
        #expect(!files.contains("10-427-483.tile"))
        #expect(tiles.diskUsage == 2 * size)
        // Memory is not the disk cap's business: B stays drawn until memory needs the room.
        #expect(tiles.cachedTile(keyB) != nil)
        // A relaunch counts the folder again.
        #expect(makeStore(hub, directory).diskUsage == 2 * size)
    }
}
