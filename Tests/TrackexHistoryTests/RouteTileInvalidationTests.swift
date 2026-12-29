import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHistory

/// A `CacheDisk` over the real one that fails or "dies" on request, and counts what was written.
final class FaultDisk: Sendable {
    enum Operation: Sendable { case list, read, write, remove }

    private struct Plan {
        var rule: (@Sendable (Operation, URL) -> (any Error)?)?
        /// Writes and removals still to succeed before every later one fails, as after the process died.
        var alive: Int?
        var written: [String] = []
    }

    private let plan = Mutex(Plan())

    var written: [String] { plan.withLock { $0.written } }

    func fail(_ rule: @escaping @Sendable (Operation, URL) -> (any Error)?) { plan.withLock { $0.rule = rule } }

    func die(after mutations: Int) { plan.withLock { $0.alive = mutations } }

    func heal() {
        plan.withLock {
            $0.rule = nil
            $0.alive = nil
        }
    }

    private func check(_ operation: Operation, _ url: URL) throws {
        let error: (any Error)? = plan.withLock { plan in
            if let error = plan.rule?(operation, url) { return error }
            guard operation == .write || operation == .remove, let alive = plan.alive else { return nil }
            guard alive > 0 else { return CocoaError(.fileWriteUnknown) }
            plan.alive = alive - 1
            return nil
        }
        if let error { throw error }
    }

    var disk: CacheDisk {
        let real = CacheDisk()
        return CacheDisk(
            list: { [self] in
                try check(.list, $0)
                return try real.list($0)
            },
            read: { [self] in
                try check(.read, $0)
                return try real.read($0)
            },
            write: { [self] data, url, options in
                try check(.write, url)
                try real.write(data, url, options)
                plan.withLock { $0.written.append(url.lastPathComponent) }
            },
            remove: { [self] in
                try check(.remove, $0)
                try real.remove($0)
            })
    }
}

/// Parks the first summary request, then answers it with what the hub held when it was asked.
private actor GatedSummaryHub: HubTileFetching {
    private var revision = "old"
    private var gated = true
    private var parked: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    private var reachable = true

    func setRevision(_ value: String) { revision = value }
    func setReachable(_ value: Bool) { reachable = value }

    func waitUntilParked() async {
        if parked != nil { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        gated = false
        parked?.resume()
        parked = nil
    }

    func tileSummary(ifNoneMatch: String?) async throws -> HubResult<Data> {
        guard reachable else { throw HubError.unreachable }
        let asked = revision
        if gated {
            await withCheckedContinuation {
                parked = $0
                waiter?.resume()
                waiter = nil
            }
        }
        return .fresh(Data(summaryBody(revision: asked, days: ["2025-06-01"]).utf8), etag: "\"\(asked)\"")
    }

    func tile(_ key: RouteTileKey, ifNoneMatch: String?) async throws -> HubResult<Data> {
        guard reachable else { throw HubError.unreachable }
        return .fresh(tilePayload(key, segments: 0), etag: "\"empty\"")
    }
}

/// A deleted or recovered-away tile or summary does not come back, whatever fails or is cut short.
@Suite struct RouteTileInvalidationTests {
    private func store(
        _ hub: any HubTileFetching, _ directory: TempDirectory, _ deletions: DeletionBox, _ fault: FaultDisk? = nil
    ) -> RouteTileStore {
        RouteTileStore(
            hub: hub, directory: directory.url, limits: .forDevice(),
            deletionState: { deletions.state.withLock { $0 } }, disk: fault?.disk ?? CacheDisk())
    }

    private func delete(_ deletions: DeletionBox, _ fingerprint: String = "1") {
        deletions.state.withLock { $0 = RouteTileDeletionState(fingerprint: fingerprint, hasUnconfirmed: false) }
    }

    /// A store with two tiles and a summary saved, and the hub then out of reach.
    private func filled(
        _ directory: TempDirectory, _ deletions: DeletionBox, _ fault: FaultDisk
    ) async -> (TileHub, RouteTileStore) {
        let hub = TileHub()
        await hub.set(keyA, segments: 3, etag: "\"a1\"")
        await hub.set(keyB, segments: 3, etag: "\"b1\"")
        await hub.setSummary(revision: "r1")
        let tiles = store(hub, directory, deletions, fault)
        _ = await tiles.refresh()
        _ = await tiles.load([keyA, keyB])
        #expect(tiles.cachedTile(keyA) != nil && tiles.cachedTile(keyB) != nil)
        await hub.setReachable(false)
        return (hub, tiles)
    }

    private func drawn(_ tiles: RouteTileStore) async -> [RouteTileKey] {
        _ = await tiles.load([keyA, keyB])
        return [keyA, keyB].filter { tiles.cachedTile($0) != nil }
    }

    /// Writes and removals of a deletion check, in order: the summary, the marker, two tiles, the marker again and
    /// the fingerprint. The process dies before each in turn.
    @Test(arguments: 0...6)
    func aDeletionCheckCutShortAtAnyStepNeverBringsATileBack(steps: Int) async {
        let directory = TempDirectory()
        let deletions = DeletionBox()
        let fault = FaultDisk()
        let (hub, tiles) = await filled(directory, deletions, fault)
        delete(deletions)
        fault.die(after: steps)
        _ = await tiles.checkDeletions()

        // Once the marker is written nothing is read, even before the deletions are checked again.
        if steps >= 2 { #expect(await drawn(store(hub, directory, deletions)).isEmpty) }
        let reopened = store(hub, directory, deletions)
        let refresh = await reopened.refresh()
        #expect(refresh.summary == nil)
        #expect(await drawn(reopened).isEmpty)
        #expect(reopened.diskUsage == 0)
    }

    /// A day leaving the hub's list leaves nothing else to check at an offline launch: only the marker protects.
    /// Steps: the marker, two tiles, the marker again, the day list.
    @Test(arguments: 1...5)
    func aHubDrivenDropCutShortStaysDroppedOffline(steps: Int) async {
        let directory = TempDirectory()
        let deletions = DeletionBox()
        let fault = FaultDisk()
        let (hub, tiles) = await filled(directory, deletions, fault)
        await tiles.noteHubDays([day1])
        #expect(tiles.cachedTile(keyA) == nil, "the summary listed another day")
        await hub.setReachable(true)
        _ = await tiles.load([keyA, keyB])
        await tiles.noteHubDays([day1, day2])
        await hub.setReachable(false)

        fault.die(after: steps)
        await tiles.noteHubDays([day1])

        #expect(await drawn(store(hub, directory, deletions)).isEmpty)
    }

    @Test(arguments: [FaultDisk.Operation.remove, .list])
    func aFailedRemovalHoldsTheDiskUntilARetryAndKeepsWhatCameAfter(operation: FaultDisk.Operation) async {
        let directory = TempDirectory()
        let deletions = DeletionBox()
        let fault = FaultDisk()
        let (hub, tiles) = await filled(directory, deletions, fault)
        delete(deletions)
        fault.fail { failing, url in
            guard failing == operation, operation == .list || url.lastPathComponent.hasPrefix("10-426") else { return nil }
            return CocoaError(.fileWriteNoPermission)
        }
        _ = await tiles.checkDeletions()
        #expect(tiles.cachedTile(keyA) == nil)
        #expect(await drawn(tiles).isEmpty)
        #expect(await drawn(store(hub, directory, deletions, fault)).isEmpty, "offline reopen, still failing")

        // A tile fetched while the old files cannot go is drawn, but not kept on disk.
        await hub.setReachable(true)
        await hub.set(keyC, segments: 4, etag: "\"c1\"")
        // A reload ends the quiet time the unreachable hub started.
        _ = await tiles.refresh()
        _ = await tiles.load([keyC])
        #expect(tiles.cachedTile(keyC) != nil)
        #expect(!FileManager.default.fileExists(atPath: tiles.file(keyC).path))

        fault.heal()
        _ = await tiles.checkDeletions()
        _ = await tiles.refresh()
        _ = await tiles.load([keyC])
        #expect(FileManager.default.fileExists(atPath: tiles.file(keyC).path))
        await hub.setReachable(false)
        let reopened = store(hub, directory, deletions)
        _ = await reopened.refresh()
        _ = await reopened.load([keyC])
        #expect(reopened.cachedTile(keyC)?.segmentCount == 4)
        #expect(await drawn(reopened).isEmpty)
    }

    @Test func aMarkerThatCannotBeWrittenLeavesTheFingerprintToAskAgain() async {
        let directory = TempDirectory()
        let deletions = DeletionBox()
        let fault = FaultDisk()
        let (hub, tiles) = await filled(directory, deletions, fault)
        delete(deletions)
        fault.die(after: 0)
        _ = await tiles.checkDeletions()
        #expect(await drawn(tiles).isEmpty, "held in memory")

        let reopened = store(hub, directory, deletions)
        _ = await reopened.refresh()
        #expect(await drawn(reopened).isEmpty)
    }

    /// Steps: the marker, then two tiles, the summary, the day list and the hub sequence, then the marker again.
    @Test(arguments: 1...7)
    func aRecoveryBoundaryCutShortStaysDroppedOffline(steps: Int) async {
        let directory = TempDirectory()
        let deletions = DeletionBox()
        let fault = FaultDisk()
        let (hub, tiles) = await filled(directory, deletions, fault)
        fault.die(after: steps)
        tiles.holdForRecovery(.cannotVerify)

        let reopened = store(hub, directory, deletions)
        #expect(await reopened.refresh().summary == nil)
        #expect(await drawn(reopened).isEmpty)
    }

    @Test func aDownloadEndingAfterAnUnfinishedDropWritesNothing() async {
        let directory = TempDirectory()
        let deletions = DeletionBox()
        let hub = GatedTileHub()
        let fault = FaultDisk()
        let tiles = store(hub, directory, deletions, fault)
        _ = await tiles.checkDeletions()
        let load = Task { await tiles.load([keyA]) }
        await hub.waitForRequest()
        delete(deletions)
        fault.fail { operation, _ in operation == .list ? CocoaError(.fileReadUnknown) : nil }
        _ = await tiles.checkDeletions()
        await hub.open()

        #expect(await load.value.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: tiles.file(keyA).path))
    }

    enum Crossing: Sendable { case deletionSeen, deletionUnseen, recovery }

    @Test(arguments: [Crossing.deletionSeen, .deletionUnseen, .recovery])
    func aSummaryAskedForBeforeABoundaryIsNeverKept(crossing: Crossing) async {
        let directory = TempDirectory()
        let deletions = DeletionBox()
        let hub = GatedSummaryHub()
        let tiles = store(hub, directory, deletions)
        let refresh = Task { await tiles.refresh() }
        await hub.waitUntilParked()
        switch crossing {
        case .deletionSeen:
            delete(deletions)
            _ = await tiles.checkDeletions()
        case .deletionUnseen:
            delete(deletions)
        case .recovery:
            tiles.holdForRecovery(.cannotVerify)
        }
        await hub.release()
        #expect(await refresh.value.summary == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.url.appendingPathComponent("summary-v2.bin").path))

        await hub.setReachable(false)
        #expect(await store(hub, directory, deletions).refresh().summary == nil)

        // The next answer, asked for after the boundary, is kept.
        await hub.setReachable(true)
        await hub.setRevision("new")
        _ = await store(hub, directory, deletions).refresh()
        await hub.setReachable(false)
        #expect(await store(hub, directory, deletions).refresh().summary?.revision == "new")
    }
}
