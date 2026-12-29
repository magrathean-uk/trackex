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
        // The deletion metadata first: without it the refresh clears the folder before any file is read.
        _ = await makeStore(hub, directory).refresh()
        let untagged = directory.url.appendingPathComponent("10-426-483.tile")
        try (Data([0, 0]) + tilePayload(keyA, segments: 2)).write(to: untagged)
        let tagged = directory.url.appendingPathComponent("10-427-483.tile")
        try (Data([3, 0]) + Data(#""b""#.utf8) + tilePayload(keyB, segments: 2)).write(to: tagged)
        let tiles = makeStore(hub, directory)
        _ = await tiles.refresh()
        #expect(await tiles.load([keyA, keyB]) == [keyB])
        #expect(tiles.cachedTile(keyB)?.segmentCount == 2)
        #expect(FileManager.default.fileExists(atPath: tagged.path))
        #expect(tiles.cachedTile(keyA) == nil)
        #expect(!FileManager.default.fileExists(atPath: untagged.path))
    }

    /// The memory cost charges each day of a v2 tile its size in memory, not the 10 bytes it takes on the wire.
    @Test func theMemoryLimitsCountEveryDayAtItsStride() async {
        let hub = TileHub()
        let keyD = RouteTileKey(z: 10, x: 429, y: 483)!
        await hub.set(keyA, segments: 100, etag: "\"a\"")
        await hub.setDetail(keyB, days: 0)
        await hub.setDetail(keyC, days: 100)
        await hub.setDetail(keyD, days: 100)
        let v1 = 100 * 8 + 64
        let empty = 64
        let heavy = 12 + 100 * MemoryLayout<LocalDay>.stride + 64

        // Two day-heavy tiles and an empty one, one byte over.
        let deletions = DeletionBox()
        let directory = TempDirectory()
        let tiles = makeStore(
            hub, directory, limits: .init(bytes: 2 * heavy + empty - 1, entries: 10), deletions: deletions)
        _ = await tiles.refresh()
        _ = await tiles.load([keyC])
        #expect(tiles.memoryUsage.bytes == heavy)
        _ = await tiles.load([keyB])
        #expect(tiles.memoryUsage.bytes == heavy + empty)
        _ = tiles.cachedTile(keyC)
        _ = await tiles.load([keyD])
        #expect(tiles.cachedTile(keyB) == nil, "the least recently used goes")
        #expect(tiles.memoryUsage.bytes == 2 * heavy)

        _ = tiles.cachedTile(keyD)
        _ = tiles.cachedTile(keyC)
        _ = await tiles.load([keyA])
        #expect(tiles.cachedTile(keyD) == nil)
        #expect(tiles.cachedTile(keyC) != nil)
        #expect(tiles.memoryUsage.bytes == heavy + v1)

        deletions.state.withLock { $0 = RouteTileDeletionState(fingerprint: "1", hasUnconfirmed: false) }
        _ = await tiles.refresh()
        #expect(tiles.memoryUsage.entries == 0)
        #expect(tiles.memoryUsage.bytes == 0)

        let counted = makeStore(hub, TempDirectory(), limits: .init(bytes: 1 << 30, entries: 2))
        for key in [keyA, keyB, keyC] { _ = await counted.load([key]) }
        #expect(counted.memoryUsage.entries == 2)
        #expect(counted.cachedTile(keyA) == nil)
        #expect(counted.memoryUsage.bytes == empty + heavy)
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

extension TileHub {
    /// A payload v2 tile for `key`: `days` days (at most 100) and one segment, or the empty tile when 0.
    fileprivate func setDetail(_ key: RouteTileKey, days: Int) {
        var data = Data()
        func append(_ value: some FixedWidthInteger) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        append(UInt32(2))
        append(UInt32(days == 0 ? 0 : 1))
        if days > 0 {
            for v in [UInt32(key.z), UInt32(key.x), UInt32(key.y), UInt32(days)] { append(v) }
            for index in 0..<days {
                let day = LocalDay(year: 2025, month: 1 + index / 25, day: 1 + index % 25)!
                data.append(contentsOf: Array(day.description.utf8))
            }
            append(UInt32(1))
            for v in [Int16(1), 1, 2, 2] { append(v) }
            append(UInt16(0))
            data.append(contentsOf: [0, 1])
        }
        tiles[key] = (data, "\"v2-\(key)\"")
    }
}
