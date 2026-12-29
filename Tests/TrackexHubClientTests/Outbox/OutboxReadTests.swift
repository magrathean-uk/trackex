import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
@testable import TrackexStore

@Suite struct OutboxReadTests {
    /// A drain reads one head per step, never the whole list, also past held operations.
    @Test func aDrainReadsOnlyTheHeadOfTheQueue() async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 3))
        await rig.hub.script(.fail(.rejected(status: 400, code: "invalid_body", message: "refused")))
        let held = try #require(try await rig.store.formBatch(limit: 1))
        await rig.outbox.flush()
        #expect(try await rig.store.operation(held.id)?.state == .quarantined)
        try await rig.commit(outboxTrack(from: 100, count: 3))

        let lists = Mutex(0)
        let heads = Mutex(0)
        try await rig.store.writer.write { db in
            db.trace { event in
                guard case .statement(let statement) = event else { return }
                if statement.sql.contains("FROM outbox_operation o WHERE o.state IN") { lists.withLock { $0 += 1 } }
                if statement.sql.contains("FROM outbox_operation o WHERE o.id = (SELECT id") { heads.withLock { $0 += 1 } }
            }
        }
        await rig.outbox.flush()
        try await rig.store.writer.write { db in db.trace(options: []) }

        #expect(lists.withLock { $0 } == 0)
        #expect(heads.withLock { $0 } >= 2)
        #expect(try await rig.store.pendingPoints().count == 1)
    }
}
