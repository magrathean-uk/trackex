import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexHistory

/// A tile hub with one scripted payload and ETag per key; records every request.
actor TileHub: HubTileFetching {
    var tiles: [RouteTileKey: (payload: Data, etag: String)] = [:]
    /// Partial tiles (the hub still warming a day): answered without an ETag.
    var partial: [RouteTileKey: Data] = [:]
    var reachable = true
    /// Answers every tile request with 404, as a hub built before route tiles.
    var withoutTiles = false
    /// Answers every tile request with this 5xx status.
    var failingStatus: Int?
    private(set) var requests: [(key: RouteTileKey, ifNoneMatch: String?)] = []
    /// Requests for `RouteTileStore.probeKey`, kept apart from `requests`.
    private(set) var probes = 0
    /// The tile summary body (its `ETag` is the revision); nil answers 404, as a hub built before it.
    var summaryRevision: String?
    private(set) var summaryRequests: [String?] = []
    /// The summary's days and hub deletion sequence.
    var summaryDays = ["2025-06-01"]
    var summaryDeletions: Int64 = 0
    /// Tile requests alone fail as unreachable (the summary still answers).
    var tilesUnreachable = false
    /// Runs once inside the next summary request, which then fails as unreachable (a deletion made while it waited).
    var summaryHook: (@Sendable () -> Void)?

    func set(_ key: RouteTileKey, segments: Int, etag: String) {
        partial[key] = nil
        tiles[key] = (tilePayload(key, segments: segments), etag)
    }

    func setPartial(_ key: RouteTileKey, segments: Int) {
        partial[key] = tilePayload(key, segments: segments)
    }

    func setReachable(_ value: Bool) { reachable = value }
    func setWithoutTiles(_ value: Bool) { withoutTiles = value }
    func setFailingStatus(_ value: Int?) { failingStatus = value }
    func setSummary(revision: String?, days: [String]? = nil, deletions: Int64? = nil) {
        summaryRevision = revision
        if let days { summaryDays = days }
        if let deletions { summaryDeletions = deletions }
    }

    func setTilesUnreachable(_ value: Bool) { tilesUnreachable = value }
    func setSummaryHook(_ hook: (@Sendable () -> Void)?) { summaryHook = hook }

    func tileSummary(ifNoneMatch: String?) async throws -> HubResult<Data> {
        summaryRequests.append(ifNoneMatch)
        if let hook = summaryHook {
            summaryHook = nil
            hook()
            throw HubError.unreachable
        }
        guard reachable else { throw HubError.unreachable }
        guard let revision = summaryRevision else { throw HubError.rejected(status: 404, code: "not_found", message: "") }
        let tag = "\"\(revision)|\(summaryDeletions)\""
        if tag == ifNoneMatch { return .notModified }
        return .fresh(Data(summaryBody(revision: revision, days: summaryDays, deletions: summaryDeletions).utf8), etag: tag)
    }

    func tile(_ key: RouteTileKey, ifNoneMatch: String?) async throws -> HubResult<Data> {
        if key == RouteTileStore.probeKey { probes += 1 } else { requests.append((key, ifNoneMatch)) }
        guard reachable, !tilesUnreachable else { throw HubError.unreachable }
        if withoutTiles { throw HubError.rejected(status: 404, code: "not_found", message: "") }
        if let failingStatus { throw HubError.server(status: failingStatus, code: nil) }
        if let payload = partial[key] { return .fresh(payload, etag: nil) }
        guard let tile = tiles[key] else { return .fresh(tilePayload(key, segments: 0), etag: "\"empty\"") }
        if tile.etag == ifNoneMatch { return .notModified }
        return .fresh(tile.payload, etag: tile.etag)
    }
}

/// Payload v1 for `key` with `segments` short segments.
func tilePayload(_ key: RouteTileKey, segments: Int) -> Data {
    var data = Data()
    func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    u32(1)
    u32(segments == 0 ? 0 : 1)
    guard segments > 0 else { return data }
    for v in [UInt32(key.z), UInt32(key.x), UInt32(key.y), UInt32(segments * 8)] { u32(v) }
    for i in 0..<segments {
        for v in [Int16(i % 500), 10, Int16(i % 500) + 1, 11] { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    }
    return data
}

let keyA = RouteTileKey(z: 10, x: 426, y: 483)!
let keyB = RouteTileKey(z: 10, x: 427, y: 483)!
let keyC = RouteTileKey(z: 10, x: 428, y: 483)!

final class DeletionBox: Sendable {
    let state = Mutex(RouteTileDeletionState(fingerprint: "0", hasUnconfirmed: false))
}

func makeStore(
    _ hub: TileHub, _ directory: TempDirectory, clock: TestClock = TestClock(),
    limits: RouteTileStore.Limits = .forDevice(), diskLimit: Int = RouteTileStore.defaultDiskLimit,
    deletions: DeletionBox = DeletionBox(), revalidateInterval: TimeInterval = 0
) -> RouteTileStore {
    RouteTileStore(
        hub: hub, directory: directory.url, limits: limits, diskLimit: diskLimit, backoff: 60, clock: clock.function,
        deletionState: { deletions.state.withLock { $0 } }, revalidateInterval: revalidateInterval)
}

@Suite struct RouteTileStoreTests {
    @Test func aTileIsFetchedOnceAndRevalidatedWithItsETagAfterARefresh() async throws {
        let hub = TileHub()
        await hub.set(keyA, segments: 3, etag: "\"a1\"")
        let directory = TempDirectory()
        let tiles = makeStore(hub, directory)
        _ = await tiles.refresh()

        #expect(await tiles.load([keyA]) == [keyA])
        #expect(tiles.cachedTile(keyA)?.segmentCount == 3)
        // Checked in this generation: no second request.
        #expect(await tiles.load([keyA]).isEmpty)
        #expect(await hub.requests.count == 1)

        // A reload: one revalidation; the 304 keeps the tile and changes nothing on screen.
        _ = await tiles.refresh()
        #expect(await tiles.load([keyA]).isEmpty)
        let requests = await hub.requests
        #expect(requests.count == 2)
        #expect(requests.last?.ifNoneMatch == "\"a1\"")
        #expect(tiles.cachedTile(keyA)?.segmentCount == 3)

        // The hub's tile changed: a 200 replaces it.
        await hub.set(keyA, segments: 5, etag: "\"a2\"")
        _ = await tiles.refresh()
        #expect(await tiles.load([keyA]) == [keyA])
        #expect(tiles.cachedTile(keyA)?.segmentCount == 5)
    }

    @Test func theDiskCacheServesARelaunchAndSendsItsETag() async throws {
        let hub = TileHub()
        await hub.set(keyA, segments: 4, etag: "\"a1\"")
        let directory = TempDirectory()
        let first = makeStore(hub, directory)
        _ = await first.refresh()
        _ = await first.load([keyA])

        let relaunched = makeStore(hub, directory)
        _ = await relaunched.refresh()
        #expect(relaunched.cachedTile(keyA) == nil)
        #expect(await relaunched.load([keyA]) == [keyA])
        #expect(relaunched.cachedTile(keyA)?.segmentCount == 4)
        #expect(await hub.requests.last?.ifNoneMatch == "\"a1\"")
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.url.path)
        #expect(files.contains("10-426-483.tile"))
    }

    @Test func noRequestIsSentWhileTheHubIsUnreachableAndTheCacheIsShown() async throws {
        let hub = TileHub()
        await hub.set(keyA, segments: 2, etag: "\"a1\"")
        let directory = TempDirectory()
        let clock = TestClock()
        let first = makeStore(hub, directory, clock: clock)
        _ = await first.refresh()
        _ = await first.load([keyA])

        await hub.setReachable(false)
        let tiles = makeStore(hub, directory, clock: clock)
        _ = await tiles.refresh()
        // The failed revalidation still shows the tile from disk.
        #expect(await tiles.load([keyA, keyB]) == [keyA])
        #expect(tiles.cachedTile(keyA)?.segmentCount == 2)
        let afterFailure = await hub.requests.count
        // Inside the backoff nothing is sent, however often the map asks.
        _ = await tiles.load([keyA, keyB, keyC])
        _ = await tiles.load([keyB])
        #expect(await hub.requests.count == afterFailure)
        // After it the hub is tried again.
        await hub.setReachable(true)
        clock.set(noonDay1 + 61)
        _ = await tiles.load([keyB])
        #expect(await hub.requests.count == afterFailure + 1)
    }

    @Test func memoryStaysWithinItsLimitsAndTrimsOnAWarning() async throws {
        let hub = TileHub()
        for key in [keyA, keyB, keyC] { await hub.set(key, segments: 100, etag: "\"\(key)\"") }
        let directory = TempDirectory()
        let tiles = makeStore(hub, directory, limits: .init(bytes: 2 * (800 + 64), entries: 10))
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        _ = await tiles.load([keyB])
        _ = tiles.cachedTile(keyA)
        _ = await tiles.load([keyC])
        // B was used least recently.
        #expect(tiles.cachedTile(keyA) != nil)
        #expect(tiles.cachedTile(keyB) == nil)
        #expect(tiles.cachedTile(keyC) != nil)
        #expect(tiles.memoryUsage.bytes <= 2 * (800 + 64))

        tiles.trimMemory()
        #expect(tiles.memoryUsage.entries == 0)
        #expect(tiles.cachedTile(keyA) == nil)

        let counted = makeStore(hub, TempDirectory(), limits: .init(bytes: 1 << 30, entries: 2))
        _ = await counted.load([keyA, keyB, keyC])
        #expect(counted.memoryUsage.entries == 2)
    }

    @Test func deviceLimitsFollowTheDonorsMemoryClasses() {
        let gigabyte: UInt64 = 1 << 30
        #expect(RouteTileStore.Limits.forDevice(physicalMemory: 4 * gigabyte) == .init(bytes: 128 << 20, entries: 4_096))
        #expect(RouteTileStore.Limits.forDevice(physicalMemory: 6 * gigabyte).bytes == 192 << 20)
        #expect(RouteTileStore.Limits.forDevice(physicalMemory: 8 * gigabyte) == .init(bytes: 256 << 20, entries: 4_096))
    }

    @Test func aChangeOfDeletionsDropsMemoryAndDiskAndUnconfirmedOnesHoldTilesBack() async throws {
        let hub = TileHub()
        await hub.set(keyA, segments: 2, etag: "\"a1\"")
        let directory = TempDirectory()
        let deletions = DeletionBox()
        let tiles = makeStore(hub, directory, deletions: deletions)
        #expect(await tiles.refresh().tilesAllowed)
        _ = await tiles.load([keyA])
        #expect(tiles.cachedTile(keyA) != nil)

        deletions.state.withLock { $0 = RouteTileDeletionState(fingerprint: "1", hasUnconfirmed: true) }
        #expect(await !tiles.refresh().tilesAllowed)
        #expect(tiles.cachedTile(keyA) == nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.url.path)
        #expect(!files.contains { $0.hasSuffix(".tile") })

        // A relaunch with the same deletions keeps a tile fetched since; the hub's confirmation drops it.
        _ = await tiles.load([keyA])
        let relaunched = makeStore(hub, directory, deletions: deletions)
        #expect(await !relaunched.refresh().tilesAllowed)
        #expect(await relaunched.load([keyA]) == [keyA])
        deletions.state.withLock { $0 = RouteTileDeletionState(fingerprint: "2", hasUnconfirmed: false) }
        #expect(await relaunched.refresh().tilesAllowed)
        #expect(relaunched.cachedTile(keyA) == nil)
    }

    @Test func aLoadThatStartedBeforeAClearWritesNothingBack() async throws {
        let hub = GatedTileHub()
        let directory = TempDirectory()
        let tiles = RouteTileStore(
            hub: hub, directory: directory.url, limits: .forDevice(),
            deletionState: { RouteTileDeletionState(fingerprint: "0", hasUnconfirmed: false) })
        let load = Task { await tiles.load([keyA]) }
        await hub.waitForRequest()
        tiles.clear()
        await hub.open()
        #expect(await load.value.isEmpty)
        #expect(tiles.cachedTile(keyA) == nil)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.url.path)) ?? []
        #expect(!files.contains { $0.hasSuffix(".tile") })
    }
}

/// A hub whose reply waits until the test opens it.
private actor GatedTileHub: HubTileFetching {
    private var gate: CheckedContinuation<Void, Never>?
    private var requested: CheckedContinuation<Void, Never>?
    private var didRequest = false

    func tile(_ key: RouteTileKey, ifNoneMatch: String?) async throws -> HubResult<Data> {
        didRequest = true
        requested?.resume()
        requested = nil
        await withCheckedContinuation { gate = $0 }
        return .fresh(tilePayload(key, segments: 2), etag: "\"g\"")
    }

    func waitForRequest() async {
        if didRequest { return }
        await withCheckedContinuation { requested = $0 }
    }

    func open() async {
        while gate == nil { await Task.yield() }
        gate?.resume()
        gate = nil
    }
}

/// The deletion state the phone store reports, and the cache following a real day deletion, import
/// undo and the hub's confirmation of each.
@Suite struct RouteTileDeletionStoreTests {
    @Test func aDayDeletionHoldsTilesBackUntilConfirmedAndEachStepDropsTheCache() async throws {
        let rig = try Rig()
        let hub = TileHub()
        await hub.set(keyA, segments: 2, etag: "\"a1\"")
        let directory = TempDirectory()
        let tiles = RouteTileStore(
            hub: hub, directory: directory.url, limits: .forDevice(),
            deletionState: { try await rig.store.routeTileDeletionState() })
        #expect(await tiles.refresh().tilesAllowed)
        _ = await tiles.load([keyA])

        let ticket = try await rig.store.deleteLocally(.day(day1))
        #expect(await !tiles.refresh().tilesAllowed)
        #expect(tiles.cachedTile(keyA) == nil)

        _ = await tiles.load([keyA])
        try await rig.store.markInFlight(ticket.id.rawValue)
        #expect(await !tiles.refresh().tilesAllowed)
        try await rig.store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 21)
        #expect(await tiles.refresh().tilesAllowed)
        #expect(tiles.cachedTile(keyA) == nil)
    }

    @Test(arguments: [true, false])
    func aPurgeDuringRefreshDiscardsEarlierPendingLines(purged: Bool) async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("fixtures/history/valid/overland-batch--zone-day.json")
        let raw = try OverlandCodec.decodePoints(Data(contentsOf: fixture))
        let points = Array(raw.filter { $0.source == .phone }.prefix(4))
        let first = try #require(points.first)
        let circle = ZoneCircle(centre: first.coordinate, radiusMetres: 20)
        let rig = try Rig()
        rig.clock.set(try #require(points.last).timestamp.timeIntervalSince1970 + 1)
        _ = try await rig.store.pointSink.commit(points, origin: .phone, endOfStream: true)
        let hub = ScriptedHub {
            if purged { _ = try? await rig.store.deleteLocally(.area(circle)) }
        }
        let tiles = RouteTileStore(tiles: TileHub(), hub: hub, store: rig.store, directory: rig.directory.url)

        let refresh = await tiles.refresh()
        #expect(try await rig.store.routeTileDeletionState().hasUnconfirmed == purged)
        #expect(refresh.pending.isEmpty == purged)
    }

    @Test func anAreaDeletionDropsTheCacheAndHoldsTilesBackUntilConfirmed() async throws {
        let rig = try Rig()
        let before = try await rig.store.routeTileDeletionState()
        let ticket = try await rig.store.deleteLocally(.area(deletedCircle))
        let after = try await rig.store.routeTileDeletionState()
        #expect(after.fingerprint != before.fingerprint)
        #expect(after.hasUnconfirmed)
        try await rig.store.markInFlight(ticket.id.rawValue)
        try await rig.store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 3)
        let confirmed = try await rig.store.routeTileDeletionState()
        #expect(confirmed.fingerprint != after.fingerprint)
        #expect(!confirmed.hasUnconfirmed)
    }

    @Test func anImportUndoHoldsTilesBackUntilTheHubConfirmsIt() async throws {
        let rig = try Rig()
        rig.clock.set(noon(day2) + 3_600)
        let gpx = walk(on: day2).map { p in
            var p = p
            p.source = .gpx
            return p
        }
        _ = try await rig.store.pointSink.importing(.gpx, title: "walk.gpx")
            .commit(gpx, origin: .gpx(routeID: "walk#0"), endOfStream: true)
        let before = try await rig.store.routeTileDeletionState()
        let run = try #require(try await rig.store.importRuns().first)
        try await rig.store.undoImport(run.id)
        let after = try await rig.store.routeTileDeletionState()
        #expect(after.fingerprint != before.fingerprint)
        #expect(after.hasUnconfirmed)
    }

    @Test func pendingPointsComeBackAsDayTracksForTheMap() async throws {
        let rig = try Rig()
        let points = walk(on: day2) + walk(on: day10)
        _ = try await rig.store.pointSink.commit(points, origin: .phone, endOfStream: true)
        let directory = TempDirectory()
        let tiles = RouteTileStore(tiles: TileHub(), hub: rig.hub, store: rig.store, directory: directory.url)
        let refresh = await tiles.refresh()
        #expect(refresh.pending.map(\.date) == [day2, day10])
        #expect(refresh.pending.allSatisfy { $0.lines.count == 1 && $0.lines[0].coordinates.count == 21 })
    }

    @Test func theMapReadsOnlyTheNewestPendingPoints() async throws {
        let rig = try Rig()
        _ = try await rig.store.pointSink.commit(walk(on: day2) + walk(on: day10), origin: .phone, endOfStream: true)
        let directory = TempDirectory()
        // An offline import of millions stands behind the limit; here 21 of 42 points.
        let tiles = RouteTileStore(tiles: TileHub(), hub: rig.hub, store: rig.store, directory: directory.url, pendingLimit: 21)
        let refresh = await tiles.refresh()
        #expect(refresh.pending.map(\.date) == [day10])
        #expect(refresh.pending.first?.lines.first?.coordinates.count == 21)
        #expect(try await rig.store.recentPendingPoints(limit: 3).map(\.timestamp) == walk(on: day10).suffix(3).map(\.timestamp))
    }

    @Test(arguments: [true, false])
    func pendingMapKeepsTrackSegmentsSeparate(storedBreak: Bool) async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("fixtures/history/valid/overland-batch--zone-day.json")
        let raw = try OverlandCodec.decodePoints(Data(contentsOf: fixture))
        var points = Array(raw.filter { $0.source == .phone }.prefix(5))
        try #require(points.count == 5)
        let between = points.remove(at: 2)
        points[2].breakBefore = storedBreak

        let rig = try Rig()
        rig.clock.set(points[3].timestamp.timeIntervalSince1970 + 1)
        _ = try await rig.store.pointSink.commit(points, origin: .phone, endOfStream: true)
        if !storedBreak {
            let circle = ZoneCircle(centre: between.coordinate, radiusMetres: 20)
            _ = try await rig.store.deleteLocally(.area(circle))
        }
        let directory = TempDirectory()
        let tiles = RouteTileStore(tiles: TileHub(), hub: rig.hub, store: rig.store, directory: directory.url)
        let refresh = await tiles.refresh()
        #expect(refresh.pending.flatMap(\.lines).map { $0.coordinates.count } == [2, 2])
    }

    @Test func pendingRunsBreakAtLongGapsAndJumps() {
        let start = makePoint(noon(day1), metresNorth: 0)
        let near = makePoint(noon(day1) + 30, metresNorth: 30)
        let late = makePoint(noon(day1) + 30 + 301, metresNorth: 60)
        let later = makePoint(noon(day1) + 400, metresNorth: 90)
        let far = makePoint(noon(day1) + 430, metresNorth: 6_000)
        let farther = makePoint(noon(day1) + 460, metresNorth: 6_030)
        let lines = PendingTracks.days(from: [start, near, late, later, far, farther]).first?.lines ?? []
        #expect(lines.map(\.coordinates.count) == [2, 2, 2])
    }
}
