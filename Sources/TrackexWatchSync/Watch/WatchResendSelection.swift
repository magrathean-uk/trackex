import Foundation
import TrackexCore

extension WatchBatchQueue {
    /// The batches to send now, reconciled with the zones the caller holds at the moment it sends (round 3
    /// blocker 4). A phone context can change those zones while this waits on the queue; the zones are read again
    /// after the last await, and on a change the queue is reconciled and the batches chosen again. Nil after
    /// `maxRounds` changes in a row: nothing is sent, and the zone change's own reconcile sends later.
    ///
    /// The caller must hand the result to the transport without awaiting in between, so no context can slip in.
    @MainActor
    public static func batchesUnderCurrentZones(
        _ queue: WatchBatchQueue, zones: @MainActor () -> [ZoneCircle], outstanding: @MainActor () -> Set<Int>,
        maxRounds: Int = 3
    ) async throws -> [WatchBatch]? {
        for _ in 0..<maxRounds {
            let used = zones()
            try await queue.reconcile(zones: used)
            let batches = await queue.batchesToSend(outstanding: outstanding())
            if zones() == used { return batches }
        }
        return nil
    }
}
