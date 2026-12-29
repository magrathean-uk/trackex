import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// The import undo in the outbox FIFO (DEC-058): the hub delete of the undone keys goes behind every
/// earlier operation, a point still waiting is never uploaded after its undo, and a relaunch mid-undo
/// sends the delete. Synthetic coordinates only.
@Suite struct OutboxImportUndoTests {
    private func gpx(from start: TimeInterval, count: Int) -> [Point] {
        outboxTrack(from: start, count: count).map { p in
            var p = p
            p.source = .gpx
            return p
        }
    }

    /// Imports `points` as one gpx import run and returns its id.
    private func importRun(_ store: PhoneStore, _ points: [Point], title: String) async throws -> Int64 {
        let receipt = try await store.pointSink.importing(.gpx, title: title)
            .commit(points, origin: .gpx(routeID: "\(title)#0"), endOfStream: true)
        #expect(receipt.stored == points.count)
        return try #require(try await store.importRuns().first { $0.title == title }).id
    }

    @Test func managedImportUndoRetainsItsKeysAndSettlesFromAReceiptAfterRestore() async throws {
        let rig = try OutboxRig()
        let run = try await importRun(rig.store, gpx(from: 0, count: 3), title: "fixture.gpx")
        await rig.outbox.flush()
        let original = HubRecoveryPosition(identity: "test-hub", generation: 2, revision: 10)
        await rig.hub.setRecovery(.managed(original))
        let removed = try await ImportUndoRecovery.$position.withValue(original) { try await rig.store.undoImport(run) }
        #expect(removed == 3)
        let operation = try #require(try await rig.store.operations().first)
        let binding = try #require(try await rig.store.recoveryDelete(operation.id))
        #expect(binding.position == original)
        await rig.hub.setRecovery(.managed(.init(identity: "test-hub", generation: 2, revision: 12)))
        await rig.hub.script(.applyThenLose)
        await rig.outbox.flush()
        #expect(await rig.hub.deletionBindings.map(\.operationID) == [binding.operationID])
        await rig.hub.setRecovery(.managed(.init(identity: "test-hub", generation: 3, revision: 14)))
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.calls == [.ingest(3), .deleteKeys(.gpx, 3)])
        #expect(try await rig.store.operations().isEmpty)
        #expect(try await rig.store.importRuns().first { $0.id == run }?.hubUndo == .done)
    }

    /// Undone while the hub could not be reached: the undo carries no position and gets one when it is first sent.
    @Test func anUndoMadeOfflineIsAuthorisedWhenAManagedHubReturns() async throws {
        let rig = try OutboxRig()
        let run = try await importRun(rig.store, gpx(from: 0, count: 3), title: "fixture.gpx")
        await rig.outbox.flush()
        #expect(await rig.hub.stored.count == 3)
        await rig.hub.setRecoveryError(.unreachable)
        try await rig.store.undoImport(run)
        await rig.outbox.flush()
        #expect(try await rig.store.importRuns().first { $0.id == run }?.hubUndo == .pending)

        let position = HubRecoveryPosition(identity: "test-hub", generation: 2, revision: 10)
        await rig.hub.setRecovery(.managed(position))
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.deletionBindings.map(\.position) == [position])
        #expect(await rig.hub.stored.isEmpty)
        #expect(try await rig.store.importRuns().first { $0.id == run }?.hubUndo == .done)
    }

    /// An undo the hub refused because its history changed goes with "Send again", under a new authorisation.
    @Test func aRefusedUndoIsSentAgainWithANewAuthorisation() async throws {
        let rig = try OutboxRig()
        let run = try await importRun(rig.store, gpx(from: 0, count: 3), title: "fixture.gpx")
        await rig.outbox.flush()
        let old = HubRecoveryPosition(identity: "test-hub", generation: 2, revision: 10)
        try await ImportUndoRecovery.$position.withValue(old) { _ = try await rig.store.undoImport(run) }
        let current = HubRecoveryPosition(identity: "test-hub", generation: 3, revision: 12)
        await rig.hub.setRecovery(.managed(current))
        await rig.outbox.flush()
        #expect(try await rig.store.importRuns().first { $0.id == run }?.hubUndo == .refused("history_recovery_changed"))

        #expect(try await rig.outbox.sendQuarantinedAgain() == 1, "the undo counts, so it is sent at once")
        #expect(await rig.hub.deletionBindings.map(\.position) == [current])
        #expect(await rig.hub.stored.isEmpty)
        #expect(try await rig.store.importRuns().first { $0.id == run }?.hubUndo == .done)
    }

    @Test func aBatchInFlightIsUploadedFirstAndThenItsKeysAreDeleted() async throws {
        let rig = try OutboxRig()
        let a = gpx(from: 0, count: 6)
        try await rig.commit(outboxTrack(from: 3_600, count: 3))
        let runA = try await importRun(rig.store, a, title: "a.gpx")
        await rig.hub.hold()
        let flush = Task { await rig.outbox.flush() }
        await rig.hub.waitUntilHeld()
        #expect(await rig.hub.calls == [.ingest(9)])

        #expect(try await rig.store.undoImport(runA) == 6)
        #expect(await rig.hub.calls == [.ingest(9)], "the delete waits for the batch in flight")

        await rig.hub.release()
        await flush.value
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(9), .deleteKeys(.gpx, 6)])
        // The batch landed with A's points; the delete removed exactly those and kept the tracking points.
        #expect(await rig.hub.stored.keys.map(\.source).sorted { $0.rawValue < $1.rawValue } == [.phone, .phone, .phone])
        #expect(try await rig.store.operations().isEmpty)
        #expect(try await rig.store.importRuns().first { $0.id == runA }?.hubUndo == .done)
    }

    /// Round 3: an import upload that got no reply may still land, so the undo's key delete is not sent until it cannot.
    @Test func anUndoWaitsUntilAnUploadWithoutReplyCanNoLongerLand() async throws {
        let rig = try OutboxRig()
        let a = gpx(from: 0, count: 6)
        let runA = try await importRun(rig.store, a, title: "a.gpx")
        await rig.hub.script(.landLater)
        await rig.outbox.flush()
        #expect(try await rig.store.undoImport(runA) == 6)

        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.calls == [.ingest(6)], "the key delete waits for the window")
        await rig.hub.landLate()

        rig.clock.advance(PhoneStore.landingWindow)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(6), .deleteKeys(.gpx, 6)])
        #expect(await rig.hub.stored.isEmpty)
        #expect(try await rig.store.importRuns().first { $0.id == runA }?.hubUndo == .done)
    }

    @Test func aPointStillWaitingIsNeverUploadedAfterItsUndo() async throws {
        let rig = try OutboxRig()
        let a = gpx(from: 0, count: 5)
        let b = gpx(from: 1_000, count: 4)
        let runA = try await importRun(rig.store, a, title: "a.gpx")
        _ = try await importRun(rig.store, b, title: "b.gpx")
        try await rig.store.undoImport(runA)

        await rig.outbox.flush()
        await rig.outbox.flush()
        // Only B was uploaded, and the delete went before it (it was queued before B's batch was formed).
        #expect(await rig.hub.calls == [.deleteKeys(.gpx, 5), .ingest(4)])
        let uploaded = await rig.hub.stored.values.map(\.timestamp)
        #expect(Set(uploaded) == Set(b.map(\.timestamp)))
        // Even a late copy of A (a resent batch) stays out on the hub.
        try await rig.hub.ingest(a, deviceID: "import")
        #expect(await rig.hub.stored.count == 4)
    }

    @Test func aRelaunchMidUndoSendsTheDelete() async throws {
        let db = try OutboxDatabase()
        let a = gpx(from: 0, count: 7)
        let hub = ScriptedHub()
        let runA: Int64
        do {
            let store = try db.open()
            let rig = try OutboxRig(store: store, hub: hub)
            runA = try await importRun(store, a, title: "a.gpx")
            await rig.outbox.flush()
            #expect(await hub.stored.count == 7)
            try await store.undoImport(runA)
            // The process dies once the delete is marked in flight, before anything is sent.
            let probe = DieOnceInFlight()
            let dying = try OutboxRig(store: store, hub: hub, fault: probe.hook)
            await dying.outbox.flush()
            #expect(probe.fired)
            #expect(await hub.calls == [.ingest(7)])
        }
        let relaunched = try OutboxRig(store: try db.open(), hub: hub)
        #expect(try await relaunched.store.operations().map(\.state) == [.inFlight])
        await relaunched.outbox.flush(trigger: .relaunch)
        #expect(await hub.calls == [.ingest(7), .deleteKeys(.gpx, 7)])
        #expect(await hub.stored.isEmpty)
        #expect(try await relaunched.store.importRuns().first { $0.id == runA }?.hubUndo == .done)
    }

    @Test func aLostReplyIsSentAgainAndStillConfirms() async throws {
        let rig = try OutboxRig()
        let a = gpx(from: 0, count: 3)
        let runA = try await importRun(rig.store, a, title: "a.gpx")
        await rig.outbox.flush()
        try await rig.store.undoImport(runA)
        await rig.hub.script(.applyThenLose)
        await rig.outbox.flush()
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.calls == [.ingest(3), .deleteKeys(.gpx, 3), .deleteKeys(.gpx, 3)])
        #expect(try await rig.store.operations().isEmpty)
        #expect(try await rig.store.importRuns().first { $0.id == runA }?.hubUndo == .done)
        #expect(await rig.hub.stored.isEmpty)
    }

    /// DEC-060: an import on a fresh install whose key the hub already holds from an earlier import is kept
    /// by the hub when the later import is undone, and the run shows the kept count.
    @Test func undoAfterAReinstallKeepsTheEarlierImportsPointsOnTheHub() async throws {
        let hub = ScriptedHub()
        let a = gpx(from: 0, count: 3)
        let first = try OutboxRig(hub: hub)
        _ = try await importRun(first.store, a, title: "a.gpx")
        await first.outbox.flush()
        #expect(await hub.stored.count == 3)

        // A reinstall: a fresh store imports B, whose first point has the key of A's last.
        let second = try OutboxRig(hub: hub)
        let b = [a[2]] + gpx(from: 1_000, count: 3)
        let runB = try await importRun(second.store, b, title: "b.gpx")
        await second.outbox.flush()
        #expect(await hub.stored.count == 6)
        try await second.store.undoImport(runB)
        await second.outbox.flush()

        #expect(Set(await hub.stored.values.map(\.timestamp)) == Set(a.map(\.timestamp)), "A is untouched")
        let run = try #require(try await second.store.importRuns().first { $0.id == runB })
        #expect(run.hubUndo == .done)
        #expect(run.hubKept == 1)
    }
}

/// DEC-060: the background uploader reads the batch again after its last suspension, so a point an undo
/// removed while the upload was being prepared is never submitted.
@Suite("Import undo while a background upload is prepared", .serialized, .stopsUploadRigs)
struct OutboxUndoDuringUploadTests {
    private func gpx(from start: TimeInterval, count: Int) -> [Point] {
        outboxTrack(from: start, count: count).map { p in
            var p = p
            p.source = .gpx
            return p
        }
    }

    private func importRun(_ rig: UploadRig, _ points: [Point]) async throws -> Int64 {
        _ = try await rig.store.pointSink.importing(.gpx, title: "a.gpx")
            .commit(points, origin: .gpx(routeID: "a#0"), endOfStream: true)
        return try #require(try await rig.store.importRuns().first).id
    }

    @Test func pointsUndoneWhileTheUploadIsPreparedAreLeftOutOfItsBody() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        let tracking = outboxTrack(from: 3_600, count: 2)
        try await rig.commit(tracking)
        let run = try await importRun(rig, gpx(from: 0, count: 4))
        let store = rig.store
        rig.uploader.setAfterPrepare { _ in _ = try? await store.undoImport(run) }
        defer { rig.uploader.setAfterPrepare(nil) }

        await rig.outbox.flush()
        try await eventually("the batch acknowledged") { try await rig.store.pendingPoints().isEmpty }
        let bodies = try stub.requests.map { try OverlandCodec.decodePoints($0.body) }
        #expect(bodies.count == 1)
        #expect(bodies.first?.map(\.timestamp) == tracking.map(\.timestamp))
        try await eventually("the undo reached the hub") { await rig.hub.calls == [.deleteKeys(.gpx, 4)] }
    }

    @Test func aBatchTheUndoEmptiedWhileItsUploadWasPreparedIsRetiredUnsent() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        let run = try await importRun(rig, gpx(from: 0, count: 4))
        let store = rig.store
        rig.uploader.setAfterPrepare { _ in _ = try? await store.undoImport(run) }
        defer { rig.uploader.setAfterPrepare(nil) }

        await rig.outbox.flush()
        try await eventually("the undo reached the hub") { await rig.hub.calls == [.deleteKeys(.gpx, 4)] }
        #expect(stub.requests.isEmpty, "no upload task was created for the emptied batch")
        #expect(try await rig.store.operations().isEmpty)
    }
}

/// Fires once: the first `inFlight` step throws, as if the process died there.
private final class DieOnceInFlight: Sendable {
    private let state = Mutex(false)

    var fired: Bool { state.withLock { $0 } }

    var hook: @Sendable (OutboxStep) async throws -> Void {
        { [self] step in
            guard case .inFlight = step else { return }
            let fire = state.withLock { fired -> Bool in
                defer { fired = true }
                return !fired
            }
            if fire { throw SimulatedCrash() }
        }
    }
}
