import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHistory

@Suite struct RouteTileStoreRecoveryTests {
    @Test func managedRecoveryClearsLegacyDiskAndUsesTheVerifiedPositionForFreshTiles() async throws {
        let hub = TileHub()
        await hub.set(keyA, segments: 2, etag: "\"legacy\"")
        await hub.setSummary(revision: "legacy")
        let directory = TempDirectory()
        let recovery = TileRecoveryFixture()
        let tiles = makeStore(hub, directory, recovery: recovery)

        #expect(await tiles.refresh().recovery == .legacy)
        _ = await tiles.load([keyA])
        #expect(tiles.diskUsage > 0)
        let legacyFiles = try FileManager.default.contentsOfDirectory(atPath: directory.url.path)
        #expect(legacyFiles.contains("summary-v2.bin"))

        let position = HubRecoveryPosition(identity: "trackex_recovery_1", generation: 2, revision: 8)
        recovery.status.withLock { $0 = .managed(position) }
        recovery.known.withLock { $0 = true }
        let refreshed = await tiles.refresh()

        #expect(refreshed.recovery == .managed(
            identity: position.identity, generation: position.generation, revision: position.revision))
        #expect(refreshed.tilesAllowed)
        #expect(refreshed.summary != nil)
        #expect(tiles.cachedTile(keyA) == nil)
        #expect(tiles.diskUsage == 0)
        let managedFiles = try FileManager.default.contentsOfDirectory(atPath: directory.url.path)
        #expect(!managedFiles.contains("summary-v2.bin"))

        _ = await tiles.load([keyA])
        #expect(tiles.cachedTile(keyA)?.segmentCount == 2)
        #expect(tiles.diskUsage == 0)
        let summaryRequests = await hub.summaryRequests
        let summaryPositions = await hub.summaryPositions
        let tilePositions = await hub.tilePositions
        #expect(summaryRequests.last == .some(nil))
        #expect(summaryPositions.last == position)
        #expect(tilePositions.last == position)
    }

    @Test func recoveryHoldDropsTilesAndStopsFurtherRequests() async throws {
        let hub = TileHub()
        await hub.set(keyA, segments: 2, etag: "\"legacy\"")
        await hub.setSummary(revision: "legacy")
        let directory = TempDirectory()
        let recovery = TileRecoveryFixture()
        let tiles = makeStore(hub, directory, recovery: recovery)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        #expect(tiles.diskUsage > 0)

        recovery.known.withLock { $0 = true }
        recovery.failure.withLock { $0 = .server(status: 503, code: "history_unavailable") }
        let held = await tiles.refresh()

        #expect(held.recovery.hold == .recoveryInProgress)
        #expect(held.summary == nil)
        #expect(!held.hasCache)
        #expect(tiles.cachedTile(keyA) == nil)
        #expect(tiles.diskUsage == 0)
        let requests = await hub.requests.count
        _ = await tiles.load([keyB])
        #expect(await hub.requests.count == requests)
    }

    /// F-006: the map's tab is left while the hub is asked, so the read is cancelled. That is no answer: nothing is
    /// held or dropped, and the next refresh of a hub without managed recovery draws the history.
    @Test func aCancelledStatusReadHoldsNothing() async throws {
        let hub = TileHub()
        await hub.set(keyA, segments: 2, etag: "\"a\"")
        let directory = TempDirectory()
        let interrupted = Mutex(false)
        let tiles = RouteTileStore(
            hub: hub, directory: directory.url, limits: .forDevice(),
            deletionState: { RouteTileDeletionState(fingerprint: "0", hasUnconfirmed: false) },
            historyStatus: {
                if interrupted.withLock({ $0 }) { throw CancellationError() }
                return .legacy
            }, requiresRecoveryStatus: true)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])

        interrupted.withLock { $0 = true }
        #expect(await tiles.refresh() == RouteTileRefresh.none)
        #expect(tiles.cachedTile(keyA) != nil)
        #expect(tiles.diskUsage > 0)

        interrupted.withLock { $0 = false }
        let next = await tiles.refresh()
        #expect(next.recovery == .legacy)
        #expect(next.tilesAllowed)
    }

    /// F-006: a hold without proof of a managed hub (a reply that did not decode) ends with the next good answer; one
    /// of a hub known to be managed does not.
    @Test(arguments: [false, true])
    func aHoldEndsWithALegacyAnswerUnlessTheHubIsKnownToBeManaged(known: Bool) async throws {
        let hub = TileHub()
        let directory = TempDirectory()
        let recovery = TileRecoveryFixture()
        let tiles = makeStore(hub, directory, recovery: recovery)
        recovery.failure.withLock { $0 = .malformedReply }
        #expect(await tiles.refresh().recovery == .held(.cannotVerify))

        recovery.failure.withLock { $0 = nil }
        recovery.known.withLock { $0 = known }
        let expected: RouteTileRecovery = known ? .held(.cannotVerify) : .legacy
        #expect(await tiles.refresh().recovery == expected)
    }

    @Test func anInFlightLegacyTileCannotCrossIntoManagedRecovery() async throws {
        let hub = GatedTileHub()
        let directory = TempDirectory()
        let tiles = RouteTileStore(
            hub: hub, directory: directory.url, limits: .forDevice(),
            deletionState: { RouteTileDeletionState(fingerprint: "0", hasUnconfirmed: false) })
        let load = Task { await tiles.load([keyA]) }
        await hub.waitForRequest()

        _ = tiles.installRecovery(.managed(identity: "fixture", generation: 2, revision: 4))
        await hub.open()

        #expect(await load.value.isEmpty)
        #expect(tiles.cachedTile(keyA) == nil)
        #expect(tiles.diskUsage == 0)
    }

    /// H4: uploads move the managed revision on every few seconds while recording. That is new history, not a
    /// recovery: tiles and the summary stay, and a tile in flight across it is kept. A new generation still
    /// withdraws everything.
    @Test func aNewRevisionOfTheSameRecoveryKeepsTilesButANewGenerationDropsThem() async throws {
        let hub = TileHub()
        await hub.set(keyA, segments: 2, etag: "\"a\"")
        await hub.setSummary(revision: "r8")
        let directory = TempDirectory()
        let recovery = TileRecoveryFixture()
        recovery.known.withLock { $0 = true }
        recovery.status.withLock { $0 = .managed(HubRecoveryPosition(identity: "fixture", generation: 2, revision: 8)) }
        let tiles = makeStore(hub, directory, recovery: recovery)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
        #expect(tiles.cachedTile(keyA) != nil)

        recovery.status.withLock { $0 = .managed(HubRecoveryPosition(identity: "fixture", generation: 2, revision: 9)) }
        let advanced = await tiles.refresh()
        #expect(advanced.recovery == .managed(identity: "fixture", generation: 2, revision: 9))
        #expect(advanced.summary != nil)
        #expect(tiles.cachedTile(keyA) != nil)

        recovery.status.withLock { $0 = .managed(HubRecoveryPosition(identity: "fixture", generation: 3, revision: 10)) }
        _ = await tiles.refresh()
        #expect(tiles.cachedTile(keyA) == nil)
    }

    @Test func aTileInFlightAcrossARevisionAdvanceIsKept() async throws {
        let hub = GatedTileHub()
        let directory = TempDirectory()
        let tiles = RouteTileStore(
            hub: hub, directory: directory.url, limits: .forDevice(),
            deletionState: { RouteTileDeletionState(fingerprint: "0", hasUnconfirmed: false) })
        _ = tiles.installRecovery(.managed(identity: "fixture", generation: 2, revision: 4))
        let load = Task { await tiles.load([keyA]) }
        await hub.waitForRequest()
        _ = tiles.installRecovery(.managed(identity: "fixture", generation: 2, revision: 5))
        await hub.open()
        #expect(await load.value == [keyA])
        #expect(tiles.cachedTile(keyA)?.segmentCount == 2)
    }
}
