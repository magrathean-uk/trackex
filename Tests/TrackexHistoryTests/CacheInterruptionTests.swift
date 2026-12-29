import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexHistory

/// A marker or a replacement that cannot be written: what it was to condemn does not come back at the next launch.
@Suite struct RouteTileFailedWriteTests {
    private func store(_ hub: TileHub, _ directory: TempDirectory, _ disk: CacheDisk) -> RouteTileStore {
        let deletions = DeletionBox()
        return RouteTileStore(
            hub: hub, directory: directory.url, limits: .forDevice(),
            deletionState: { deletions.state.withLock { $0 } }, disk: disk)
    }

    /// Two tiles and a summary saved.
    private func filled(_ directory: TempDirectory, _ fault: FaultDisk) async -> (TileHub, RouteTileStore) {
        let hub = TileHub()
        await hub.set(keyA, segments: 3, etag: "\"a1\"")
        await hub.set(keyB, segments: 3, etag: "\"b1\"")
        await hub.setSummary(revision: "r1")
        let tiles = store(hub, directory, fault.disk)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA, keyB])
        #expect(tiles.cachedTile(keyA) != nil && tiles.cachedTile(keyB) != nil)
        return (hub, tiles)
    }

    /// The next launch, out of reach of the hub.
    private func reopened(_ hub: TileHub, _ directory: TempDirectory) async -> RouteTileStore {
        await hub.setReachable(false)
        return store(hub, directory, CacheDisk())
    }

    private func drawn(_ tiles: RouteTileStore) async -> [RouteTileKey] {
        _ = await tiles.load([keyA, keyB])
        return [keyA, keyB].filter { tiles.cachedTile($0) != nil }
    }

    enum Drop: Sendable { case recovery, hubDays }

    @Test(arguments: [Drop.recovery, .hubDays])
    func withNoMarkerAndNoRemovalTheNextLaunchStillDrawsNothing(drop: Drop) async {
        let directory = TempDirectory()
        let fault = FaultDisk()
        let (hub, tiles) = await filled(directory, fault)
        fault.fail { operation, url in
            let marker = operation == .write && url.lastPathComponent == "invalid"
            let removal = operation == .remove && url.pathExtension == "tile"
            return marker || removal ? CocoaError(.fileWriteNoPermission) : nil
        }
        switch drop {
        case .recovery: tiles.holdForRecovery(.cannotVerify)
        case .hubDays: await tiles.noteHubDays([day1])
        }
        #expect(FileManager.default.fileExists(atPath: tiles.file(keyA).path), "it could not be removed")

        let next = await reopened(hub, directory)
        #expect(await drawn(next).isEmpty)
    }

    @Test func aTileThatCannotBeReplacedIsNotKeptAsItWas() async {
        let directory = TempDirectory()
        let fault = FaultDisk()
        let (hub, tiles) = await filled(directory, fault)
        await hub.set(keyA, segments: 5, etag: "\"a2\"")
        await hub.setSummary(revision: "r2")
        fault.fail { operation, url in
            operation == .write && url.lastPathComponent == "\(keyA.z)-\(keyA.x)-\(keyA.y).tile"
                ? CocoaError(.fileWriteOutOfSpace) : nil
        }
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        #expect(tiles.cachedTile(keyA)?.segmentCount == 5, "the fresh tile is drawn")

        let next = await reopened(hub, directory)
        #expect(await drawn(next) == [keyB])
    }

    @Test func aSummaryThatCannotBeReplacedIsNotKeptAsItWas() async {
        let directory = TempDirectory()
        let fault = FaultDisk()
        let (hub, tiles) = await filled(directory, fault)
        await hub.setSummary(revision: "r2")
        fault.fail { operation, url in
            operation == .write && url.lastPathComponent == "summary-v2.bin" ? CocoaError(.fileWriteOutOfSpace) : nil
        }
        #expect(await tiles.refresh().summary?.revision == "r2")

        let next = await reopened(hub, directory)
        #expect(await next.refresh().summary == nil)
    }

    /// The older, shorter list would not notice the added day leaving again.
    @Test func aDayListThatCannotBeReplacedIsNotKeptAsItWas() async {
        let directory = TempDirectory()
        let fault = FaultDisk()
        let (hub, tiles) = await filled(directory, fault)
        let listed = LocalDay("2025-06-01")!
        fault.fail { operation, url in
            operation == .write && url.lastPathComponent == "days.txt" ? CocoaError(.fileWriteOutOfSpace) : nil
        }
        await tiles.noteHubDays([listed, day1])

        let next = await reopened(hub, directory)
        await next.noteHubDays([listed])
        #expect(await drawn(next).isEmpty)
    }
}

/// The saved replies when dropping or untagging them fails, and when a reply ends after they were dropped.
@Suite struct HistoryCacheInterruptionTests {
    private let first = CacheKey.day(day1)
    private let second = CacheKey.day(day10)
    private let range = CacheKey.days(from: day1, to: day10)

    private func entry(_ day: LocalDay) -> CacheEntry<Point> {
        let requested = Date(timeIntervalSince1970: noon(day))
        return CacheEntry(
            key: .day(day), fetchedAt: requested,
            pages: [PageRecord(cursor: nil, etag: "e-\(day)", requestedAt: requested, items: walk(on: day), next: nil)])
    }

    private func saved(_ directory: TempDirectory, _ fault: FaultDisk) -> HistoryDiskCache {
        let cache = HistoryDiskCache(directory: directory.url, disk: fault.disk)
        #expect(cache.save(entry(day1)) && cache.save(entry(day10)))
        return cache
    }

    private func reopened(_ directory: TempDirectory) -> HistoryDiskCache { HistoryDiskCache(directory: directory.url) }

    enum Fault: Sendable { case listing, removal, removalAndMarker }

    @Test(arguments: [Fault.listing, .removal, .removalAndMarker])
    func anUnfinishedDropIsNotReadAtTheNextLaunchUntilARetryDoes(fault: Fault) {
        let directory = TempDirectory()
        let disk = FaultDisk()
        let cache = saved(directory, disk)
        let name = first.fileName
        disk.fail { operation, url in
            let failing = switch fault {
            case .listing: operation == .list
            case .removal: operation == .remove && url.lastPathComponent == name
            case .removalAndMarker:
                (operation == .remove && url.lastPathComponent == name)
                    || (operation == .write && url.lastPathComponent == "invalid")
            }
            return failing ? CocoaError(.fileWriteNoPermission) : nil
        }
        #expect(!cache.removeAll())
        #expect(cache.load(first, as: Point.self)?.key == nil)
        #expect(reopened(directory).load(first, as: Point.self)?.key == nil)
        #expect(!cache.save(entry(day2)), "nothing fresh goes among what is not trusted")

        disk.heal()
        #expect(cache.save(entry(day2)))
        let next = reopened(directory)
        #expect(next.load(CacheKey.day(day2), as: Point.self)?.items == walk(on: day2))
        #expect(next.load(first, as: Point.self)?.key == nil && next.load(second, as: Point.self)?.key == nil)
    }

    @Test(arguments: [false, true])
    func aTagThatCannotBeForgottenIsNotKept(removalFailsToo: Bool) {
        let directory = TempDirectory()
        let disk = FaultDisk()
        let cache = saved(directory, disk)
        let name = first.fileName
        disk.fail { operation, url in
            let failing = url.lastPathComponent == name && (operation == .write || removalFailsToo && operation == .remove)
            return failing ? CocoaError(.fileWriteNoPermission) : nil
        }
        cache.forgetTags(first, as: Point.self)

        #expect(reopened(directory).load(first, as: Point.self)?.key == nil)
    }

    private func history(_ hub: ScriptedHub, _ directory: TempDirectory, _ disk: CacheDisk) throws -> HistoryStore {
        let clock = TestClock(noon(deletionDay))
        return HistoryStore(
            hub: hub, store: try PhoneStore.inMemory(clock: clock.function), cacheDirectory: directory.url, disk: disk,
            clock: clock.function, cacheDeadline: .seconds(60))
    }

    /// Enrolled in recovery while the request was out, and its status not to be had: nothing clears a late save.
    @Test func aLegacyReplyEndingAfterEnrolmentIsNotSaved() async throws {
        let hub = ScriptedHub()
        let directory = TempDirectory()
        let history = try history(hub, directory, CacheDisk())
        await hub.setDays([.init(nil, [summary(day1), summary(day10)], nil, "d-1")])
        await hub.hold()
        let late = Task { try await history.days(from: day1, to: day10) }
        await hub.waitUntilParked(1)
        await hub.markManagedHistoryKnown()
        await hub.release()

        await #expect(throws: HubError.self) { try await late.value }
        #expect(reopened(directory).load(range, as: DaySummaryRecord.self)?.key == nil)
    }

    @Test func aReplyAskedForBeforeTheRepliesWereDroppedIsNotSaved() async throws {
        let hub = ScriptedHub()
        let directory = TempDirectory()
        let disk = FaultDisk()
        let history = try history(hub, directory, disk.disk)
        await hub.setDays([.init(nil, [summary(day1), summary(day10)], nil, "d-1")])
        _ = try await history.days(from: day1, to: day10)
        await hub.hold()
        let late = Task { try await history.days(from: day1, to: day10) }
        await hub.waitUntilParked(1)
        // Tags that cannot be listed cannot be forgotten, so every saved reply is dropped.
        disk.fail { operation, _ in operation == .list ? CocoaError(.fileReadUnknown) : nil }
        await history.invalidate(after: .day(day1))
        disk.heal()
        await hub.release()

        #expect(try await late.value.value.map(\.date) == [day1, day10])
        #expect(reopened(directory).load(range, as: DaySummaryRecord.self)?.key == nil)
    }

    @Test func aManagedReadEndingAfterAResetReturnsNothing() async throws {
        let hub = ScriptedHub()
        let history = try history(hub, TempDirectory(), CacheDisk())
        await hub.setRecoveryPosition(HubRecoveryPosition(identity: "fixture", generation: 2, revision: 10))
        await hub.setDays([.init(nil, [summary(day1)], nil, "d-1")])
        await hub.hold()
        let read = Task { try await history.days(from: day1, to: day10) }
        await hub.waitUntilParked(1)
        await history.stop()
        await hub.release()

        await #expect(throws: CancellationError.self) { try await read.value }
    }
}
