import Foundation
import Testing
import TrackexCore
@testable import TrackexHistory

/// A hub that never answers holds the saved map back for one short deadline, not for the timeout of each request.
@Suite struct RouteTileDeadlineTests {
    /// Saves the summary and one tile, as an earlier launch at home did.
    private func saved(_ hub: TileHub, _ directory: TempDirectory) async {
        await hub.set(keyA, segments: 3, etag: "\"a1\"")
        await hub.setSummary(revision: "r1")
        let tiles = makeStore(hub, directory)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA])
    }

    private func relaunched(
        _ hub: TileHub, _ directory: TempDirectory, managedKnown: Bool = false,
        status: @escaping @Sendable () async throws -> HubHistoryStatus
    ) -> RouteTileStore {
        RouteTileStore(
            hub: hub, directory: directory.url, limits: .forDevice(),
            deletionState: { RouteTileDeletionState(fingerprint: "0", hasUnconfirmed: false) },
            historyStatus: status, managedHistoryKnown: { managedKnown }, requiresRecoveryStatus: true,
            replyDeadline: .milliseconds(50))
    }

    @Test func aHubOutOfReachIsAskedOnceAndTheSavedMapShowsAtTheDeadline() async throws {
        let hub = TileHub()
        let directory = TempDirectory()
        await saved(hub, directory)
        let (summaries, requests) = (await hub.summaryRequests.count, await hub.requests.count)

        let tiles = relaunched(hub, directory) {
            try await Task.sleep(for: .seconds(60))
            return .legacy
        }
        let started = ContinuousClock.now
        let refresh = await tiles.refresh()
        #expect(ContinuousClock.now - started < .seconds(20))
        #expect(refresh.recovery == .legacy)
        #expect(refresh.summary?.revision == "r1")
        #expect(refresh.tilesAllowed && refresh.hasCache)
        _ = await tiles.load([keyA])
        #expect(tiles.cachedTile(keyA)?.segmentCount == 3)
        #expect(await hub.summaryRequests.count == summaries, "the summary is not waited for as well")
        #expect(await hub.requests.count == requests, "the hub is left alone")
    }

    @Test func aSlowHubThatWasReachedIsStillAskedForTiles() async throws {
        let hub = TileHub()
        let directory = TempDirectory()
        await saved(hub, directory)
        let requests = await hub.requests.count

        let tiles = relaunched(hub, directory) {
            HubReach.current?.markReached()
            try await Task.sleep(for: .seconds(60))
            return .legacy
        }
        #expect(await tiles.refresh().summary?.revision == "r1")
        await hub.set(keyB, segments: 2, etag: "\"b1\"")
        _ = await tiles.load([keyB])
        #expect(await hub.requests.count == requests + 1)
    }

    /// Nothing saved may be shown for a hub known to manage its history, so a late answer is worth waiting for.
    @Test func aHubKnownToManageItsHistoryIsWaitedFor() async throws {
        let hub = TileHub()
        let directory = TempDirectory()
        let position = HubRecoveryPosition(identity: "fixture", generation: 2, revision: 8)
        let tiles = relaunched(hub, directory, managedKnown: true) {
            try await Task.sleep(for: .milliseconds(300))
            return .managed(position)
        }
        #expect(await tiles.refresh().recovery == .managed(identity: "fixture", generation: 2, revision: 8))
    }
}
