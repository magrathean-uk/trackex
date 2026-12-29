import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// One millisecond cutoff rule for a Watch batch, however it reaches the store.
@Suite struct HeldCutoffBreakTests {
    enum Delivery: CaseIterable, Sendable { case direct, released, reopened, floorRaised }

    private let acceptance = HubInputAcceptance(
        position: HubRecoveryPosition(identity: "test-hub", generation: 1, revision: 5),
        recordedAtOrAfter: Date(timeIntervalSince1970: noonDay1 + 10.00025))

    private func positionedTimes(_ store: PhoneStore) async throws -> [Int64] {
        try await store.writer.read { db in
            try Int64.fetchAll(db, sql: """
                SELECT p.t_ms FROM point p JOIN point_input_position a ON a.point_id = p.id ORDER BY p.t_ms
                """)
        }
    }

    /// Failing condition with the hold rounding to nearest: every delivery but the direct one stored the cutoff as
    /// the earlier millisecond, so the fix before the cutoff was positioned and the break between the two was lost.
    @Test(arguments: Delivery.allCases)
    func aFixBeforeTheCutoffIsUnpositionedHoweverItArrives(delivery: Delivery) async throws {
        let database = try TempDatabase()
        let before = makePoint(10, source: .watch), after = makePoint(10.001, metresNorth: 20, source: .watch)
        let accepted = acceptance
        let seq = delivery == .direct ? 1 : 2
        var store = try database.open()
        let first = try await GRDBPointSink(store: store, managedInputAcceptance: { accepted })
            .commit([before, after], origin: watchOrigin(seq), endOfStream: true)
        #expect(first.ackedSeq == (delivery == .direct ? 1 : 0))
        if delivery == .reopened {
            try store.close()
            store = try database.open()
        }
        // The release uses the acceptance held with the batch, not one of the releasing commit.
        switch delivery {
        case .direct:
            break
        case .released, .reopened:
            let closing = try await store.pointSink.commit([], origin: watchOrigin(1), endOfStream: true)
            #expect(closing.ackedSeq == 2 && closing.stored == 2)
        case .floorRaised:
            let raised = try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 1)
            #expect(raised.ackedSeq == 2 && raised.stored == 2)
        }

        #expect(try await positionedTimes(store) == [after.timestamp.storeMilliseconds])
        let pending = try await store.pendingPoints()
        #expect(pending.map(\.timestamp) == [before.timestamp, after.timestamp])
        #expect(pending.map(\.breakBefore) == [false, true])

        let retry = try await store.pointSink.commit([before, after], origin: watchOrigin(seq), endOfStream: true)
        #expect(retry == PointSinkReceipt(ackedSeq: seq, repeatedBatch: true))
        #expect(try await store.pendingPoints() == pending)
    }
}
