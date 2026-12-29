import Foundation
import GRDB
import TrackexCore

extension GRDBPointSink {
    /// `commit` of an import that also gives the stored points of the origin's source at `startingLines` a break, so
    /// that nothing it stores just before them is joined to them. Both are one write transaction: with `rules` that no
    /// longer hold, or after any other failure, no point, break or pending upload changes.
    public func commit(
        _ points: [Point], origin: PointOrigin, endOfStream: Bool, startingLines: [Int64], rules: StoreRulesRevision?
    ) async throws -> PointSinkReceipt {
        let nowMs = store.clock().storeMilliseconds
        let acceptance = points.isEmpty ? nil : await managedInputAcceptance()
        return try await store.writer.write { db in
            if let rules, try Self.rulesRevision(db) != rules { throw StoreError.rulesChanged }
            let released = try self.releaseReplaced(by: origin, nowMs: nowMs, db)
            let receipt = try self.commit(
                points, origin: origin, endOfStream: endOfStream, nowMs: nowMs, acceptance: acceptance, db)
            for time in startingLines {
                let ids = try Int64.fetchAll(
                    db, sql: "SELECT id FROM point WHERE t_ms = ? AND source = ?",
                    arguments: [time, origin.source.rawValue])
                for id in ids { try PhoneStore.markBreak(id, db) }
            }
            return receipt.adding(released)
        }
    }
}
