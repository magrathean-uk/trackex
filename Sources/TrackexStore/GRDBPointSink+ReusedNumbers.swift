import Foundation
import GRDB
import TrackexCore

/// A Watch whose queue file was replaced by an older copy counts on from the older number, under the same install. The
/// batches it seals then carry numbers this phone has committed with other fixes. Once the Watch's counter is level
/// with the acknowledgement it cannot notice, and it deletes the batch on the next one, so the phone must not pass it
/// over as a repeat.
extension GRDBPointSink {
    /// Commits what is new in a batch whose number this phone has committed, or returns nil for a plain repeat. New is
    /// every fix later than the latest raw fix the stream has taken in, dropped ones included: a batch sent again,
    /// also one shortened or split by the Watch since, holds none. The number stays recorded and the acknowledgement
    /// where it is. A stream without a watermark (a store from an older build) gives no evidence, so nothing is added.
    func commitReused(
        _ key: WatchBatchKey, points: [Point], endOfStream: Bool, acceptance: HubInputAcceptance?, _ db: Database
    ) throws -> PointSinkReceipt? {
        let stream = Self.streamKey(.watch(key))
        guard let latest = try FilterStateRows.watermark(stream, db) else { return nil }
        let fresh = points.filter { $0.timestamp.storeMilliseconds > latest }
        guard !fresh.isEmpty else { return nil }
        try store.step(.batchChecked)
        var receipt = PointSinkReceipt()
        try write(fresh, stream: stream, watchInstall: key.installID.uuidString, endOfStream: endOfStream,
                  inputAcceptance: acceptance, into: &receipt, db)
        receipt.ackedSeq = try Self.ackedSeq(key.installID, db)
        return receipt
    }
}
