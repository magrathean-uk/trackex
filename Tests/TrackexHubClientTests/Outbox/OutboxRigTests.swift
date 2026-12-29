import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient

/// The test fixtures' own rules: `ScriptedHub` admits, restores and undoes as the hub does, its hold never
/// outlives its waiters, and `RigBox` lets its rig go.
@Suite struct OutboxRigTests {
    private let importer = UploadIdentity(install: outboxDeviceID)

    private func gpx(run: String, metres: Double = 0) -> [Point] {
        outboxTrack(from: 0, count: 2, startMetres: metres).map {
            var point = $0
            point.source = .gpx
            point.importRun = run
            return point
        }
    }

    @Test(arguments: [true, false])
    func theFirstArrivalIsKeptWhicheverPathItTook(lateLandsFirst: Bool) async throws {
        let hub = ScriptedHub()
        let abandoned = gpx(run: "A")
        let other = gpx(run: "B", metres: 100)
        await hub.script(.landLater)
        await #expect(throws: HubError.unreachable) { try await hub.ingest(abandoned, identity: importer) }
        if lateLandsFirst { await hub.landLate() }
        try await hub.ingest(other, identity: importer)
        if !lateLandsFirst { await hub.landLate() }

        let kept = await hub.stored.values.sorted { $0.timestamp < $1.timestamp }
        #expect(kept == (lateLandsFirst ? abandoned : other))
        #expect(await hub.repeatedFeatures == 2)
    }

    @Test func anUndoAfterARestoreAndAReplayRemovesOnlyTheImport() async throws {
        let hub = ScriptedHub()
        let imported = gpx(run: "A")
        let times = imported.map(\.timestamp)
        let phone = outboxTrack(from: 0, count: 2)
        try await hub.ingest(imported + phone, identity: importer)
        let backup = await hub.snapshot()
        // The key route names imports only: the phone's own points at the same times stay.
        #expect(try await hub.deleteKeys(source: .phone, run: "A", timestamps: times).deleted == 0)
        #expect(await hub.stored.count == 4)

        _ = try await hub.deleteKeys(source: .gpx, run: "A", timestamps: times)
        try await hub.ingest(imported, identity: importer)
        #expect(await hub.stored.count == 2, "the tombstones keep a replay out")

        // The backup predates the undo, so it holds the points and none of its tombstones.
        await hub.restore(backup)
        #expect(await hub.undoneKeys.isEmpty)
        #expect(Set(await hub.stored.keys.map(\.device)) == [Contract.importDeviceID, outboxDeviceID])
        try await hub.ingest(imported, identity: importer)
        #expect(await hub.stored.count == 4)
        #expect(await hub.repeatedFeatures == 2)

        let reply = try await hub.deleteKeys(source: .gpx, run: "A", timestamps: times)
        #expect(reply == DeleteKeysReply(deleted: 2, kept: 0))
        #expect(await hub.stored.values.allSatisfy { $0.source == .phone })
        await hub.script(.landLater)
        await #expect(throws: HubError.unreachable) { try await hub.ingest(imported, identity: importer) }
        await hub.landLate()
        #expect(await hub.stored.count == 2)
    }

    @Test func aRestoreKeepsWatchAndImportIdentities() async throws {
        let hub = ScriptedHub()
        var watch = outboxTrack(from: 100, count: 1)[0]
        watch.source = .watch
        watch.uploadDeviceID = "synthetic-watch"
        await hub.setStored(gpx(run: "A") + [watch])
        #expect(Set(await hub.stored.keys.map(\.device)) == [Contract.importDeviceID, "synthetic-watch"])
    }

    /// Delivers a request and requires it to finish; a parked one is released so the test cannot hang.
    private func requireCompletion(_ hub: ScriptedHub) async throws {
        let done = Mutex(false)
        let points = outboxTrack(from: 0, count: 1)
        let identity = importer
        let call = Task {
            try await hub.ingest(points, identity: identity)
            done.withLock { $0 = true }
        }
        try await eventually("the late request completed") { done.withLock { $0 } }
        await hub.release()
        try await call.value
    }

    @Test func aHoldWhoseWaiterTimedOutDoesNotParkALateRequest() async throws {
        let hub = ScriptedHub()
        await hub.hold()
        await withKnownIssue { await hub.waitUntilHeld(timeout: .milliseconds(20)) }
        try await requireCompletion(hub)
    }

    @Test func aReleaseBeforeTheRequestDisarmsTheHold() async throws {
        let hub = ScriptedHub()
        await hub.hold()
        await hub.release()
        try await requireCompletion(hub)
    }

    @Test func theHoldStaysArmedWhileAnotherWaiterRemains() async throws {
        let hub = ScriptedHub()
        await hub.hold()
        let patient = Task { await hub.waitUntilHeld() }
        try await eventually("the patient waiter registered") { await hub.holdWaiterCount == 1 }
        await withKnownIssue { await hub.waitUntilHeld(timeout: .milliseconds(20)) }

        let points = outboxTrack(from: 0, count: 1)
        let identity = importer
        let call = Task { try await hub.ingest(points, identity: identity) }
        await patient.value
        #expect(await hub.stored.isEmpty, "the request is parked")
        await hub.release()
        try await call.value
        #expect(await hub.stored.count == 1)
    }

    @Test(arguments: [false, true])
    func theRigBoxLetsItsOutboxGo(throwing: Bool) async throws {
        final class Probe: @unchecked Sendable { weak var outbox: StoreOutbox? }
        let probe = Probe()
        do {
            try await withRigBox { box in
                let rig = try OutboxRig { _ in _ = box.rig }
                box.rig = rig
                probe.outbox = rig.outbox
                try await rig.commit(outboxTrack(from: 0, count: 1))
                await rig.outbox.flush()
                if throwing { throw SimulatedCrash() }
            }
            #expect(!throwing)
        } catch is SimulatedCrash {
            #expect(throwing)
        }
        try await eventually("the outbox is released") { probe.outbox == nil }
    }
}
