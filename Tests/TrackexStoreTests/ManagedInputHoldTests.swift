import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

@Suite struct ManagedInputHoldTests {
    private func batchIDs(_ store: PhoneStore) async throws -> [Int64?] {
        try await store.writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT u.batch_id AS batch FROM pending_upload u JOIN point p ON p.id = u.point_id ORDER BY p.t_ms
                """).map { $0["batch"] as Int64? }
        }
    }

    /// A cutoff a hair after a whole millisecond does not take the fix at that millisecond. `ceil` of the cutoff in
    /// seconds times 1,000 can round back down to it, which bound a fix recorded before the cutoff.
    @Test func theCutoffLeavesOutTheFixJustBeforeIt() async throws {
        func justAfter(_ millisecond: Int64) -> Date {
            Date(timeIntervalSince1970: (Double(millisecond) / 1000).nextUp)
        }
        let start = Date(timeIntervalSince1970: noonDay1).storeMilliseconds
        let boundary = try #require((start + 1000..<start + 2000).first {
            ceil(justAfter($0).timeIntervalSince1970 * 1000) == Double($0)
        })
        let offset = Double(boundary) / 1000 - noonDay1
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(
            [makePoint(offset, metresNorth: 0), makePoint(offset + 0.001, metresNorth: 1000)],
            origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())

        let position = HubRecoveryPosition(identity: "test-hub", generation: 1, revision: 5)
        try await store.bindUnpositionedInput(
            batch.id, acceptance: HubInputAcceptance(position: position, recordedAtOrAfter: justAfter(boundary)))

        #expect(try await batchIDs(store) == [nil, batch.id])
        #expect(try await store.managedInputPosition(for: batch.id) == position)
    }
}
