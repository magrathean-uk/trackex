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
