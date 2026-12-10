import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHistory

/// APP-04: the app hands the map `SampleSwitchedRouteTiles` around the real store, so both recovery methods have
/// to cross it; the protocol's empty defaults would leave old hub history on the map after a tile-found hold.
@Suite struct SampleSwitchedRecoveryTests {
    @Test func aTileFoundHoldReachesTheObserverThroughTheSampleSwitch() async throws {
        let hub = TileHub()
        await hub.set(keyA, segments: 2, etag: "\"a\"")
        await hub.setSummary(revision: "r1")
        let directory = TempDirectory()
        let recovery = TileRecoveryFixture()
        recovery.status.withLock { $0 = .managed(HubRecoveryPosition(identity: "fixture", generation: 1, revision: 1)) }
        recovery.known.withLock { $0 = true }
        let sampleData = SampleDataSwitch(isOn: false)
        let tiles = SampleSwitchedRouteTiles(
            real: makeStore(hub, directory, recovery: recovery), sampleData: sampleData)
        let seen = Mutex<[RouteTileRecoveryHold]>([])
        tiles.observeRecoveryHolds { reason in seen.withLock { $0.append(reason) } }

        #expect(await tiles.refresh().tilesAllowed)
        _ = await tiles.load([keyA])
        #expect(tiles.cachedTile(keyA)?.segmentCount == 2)

        await hub.setTileFailure(.server(status: 503, code: "history_unavailable"))
        _ = await tiles.load([keyB])

        #expect(seen.withLock { $0 } == [.recoveryInProgress])
        #expect(tiles.cachedTile(keyA) == nil)
    }

    @Test func theMapsHoldReachesTheRealStoreAndSampleModeKeepsTheObserverForLater() async throws {
        let hub = TileHub()
        await hub.set(keyA, segments: 2, etag: "\"a\"")
        await hub.setSummary(revision: "r1")
        let directory = TempDirectory()
        let recovery = TileRecoveryFixture()
        recovery.status.withLock { $0 = .managed(HubRecoveryPosition(identity: "fixture", generation: 1, revision: 1)) }
        recovery.known.withLock { $0 = true }
        let real = makeStore(hub, directory, recovery: recovery)
        let sampleData = SampleDataSwitch(isOn: true)
        let tiles = SampleSwitchedRouteTiles(real: real, sampleData: sampleData)
        let seen = Mutex<[RouteTileRecoveryHold]>([])
        // Registered while the sample is on: kept, so the real store reports holds once the sample ends.
        tiles.observeRecoveryHolds { reason in seen.withLock { $0.append(reason) } }

        sampleData.set(false)
        #expect(await tiles.refresh().tilesAllowed)
        _ = await tiles.load([keyA])
        #expect(real.cachedTile(keyA)?.segmentCount == 2)

        // The track reader's hold, passed on by the map, drops the real cache.
        tiles.holdForRecovery(.recoveryInProgress)
        #expect(real.cachedTile(keyA) == nil)
        #expect(seen.withLock { $0 } == [.recoveryInProgress])
    }
}
