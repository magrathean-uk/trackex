import Foundation

/// Saving a change. The main value is the commit point: once it is saved, an opening finds the change, so the queue
/// takes it in memory too, also when a later write fails. Keeping the old state instead let the next append write the
/// old counter and the sealed points back over it, and after a restart those points went out under two numbers (#88).
///
/// What could not be written stays owed (`unwritten`) and is written by the next seal, reconcile or acknowledgement,
/// or before anything is sent. Until then nothing is sent, so no new number leaves before the high-water mark and the
/// witness cover it. An append does not wait for it: it stays one write of the main value. A restart forgets what is
/// owed, and opening brings up the mark and the witness from the main value; the caller's reconcile redoes the zones.
extension WatchBatchQueue {
    /// Writes that follow a saved main value.
    struct Unwritten: Equatable {
        /// Sealed batches to save again.
        var batches: Set<Int> = []
        var removals: Set<Int> = []
        var highWater = false
        var witness = false
    }

    /// For a change that leaves every sealed batch as it is (an append): the main value alone is compared and saved,
    /// so the cost does not grow with the batches waiting for the phone (#90).
    func commitMain(_ next: Snapshot) throws {
        if next.withoutBatches != snapshot.withoutBatches { try persistence.save(try Self.encodeMain(next)) }
        snapshot = next
    }

    /// Writes what changed: new batches, then the main value (only when it changed), then what `writeOwed` writes,
    /// before any new batch is returned for sending.
    ///
    /// A failure before the main value is saved leaves the queue in memory as it was; repeating the operation writes
    /// the same values again. When the main value did not change and nothing was owed, a failure does that too.
    func commit(_ next: Snapshot) throws {
        let before = Dictionary(uniqueKeysWithValues: snapshot.unacknowledged.map { ($0.seq, $0) })
        let after = Set(next.unacknowledged.map(\.seq))
        var owed = unwritten
        for batch in next.unacknowledged {
            if batch.seq > snapshot.lastSeq {
                try persistence.saveBatch(try JSONEncoder().encode(batch), seq: batch.seq)
            } else if before[batch.seq] != batch {
                owed.batches.insert(batch.seq)
            }
        }
        owed.removals.formUnion(before.keys.filter { !after.contains($0) })
        if next.lastSeq > snapshot.lastSeq { owed.highWater = true }
        if next.lastSeq > snapshot.lastSeq || next.installID != snapshot.installID { owed.witness = true }

        let mainChanged = next.withoutBatches != snapshot.withoutBatches
        if mainChanged { try persistence.save(try Self.encodeMain(next)) }
        let previous = snapshot, stillOwed = unwritten
        (snapshot, unwritten) = (next, owed)
        do {
            try writeOwed()
        } catch {
            if !mainChanged, stillOwed == Unwritten() { (snapshot, unwritten) = (previous, stillOwed) }
            throw error
        }
    }

    /// Writes what is owed, if anything: the changed batches, then removes acknowledged ones in ascending order, then
    /// the high-water mark and the witness. Each is forgotten once written, so a failure resumes there.
    ///
    /// The changed batches go in descending order. The break for points removed at the end of a batch is on a later
    /// batch or in the main value, and once those points are gone nothing shows that it is owed.
    func writeOwed() throws {
        for seq in unwritten.batches.sorted(by: >) {
            if let batch = snapshot.unacknowledged.first(where: { $0.seq == seq }) {
                try persistence.saveBatch(try JSONEncoder().encode(batch), seq: seq)
            }
            unwritten.batches.remove(seq)
        }
        for seq in unwritten.removals.sorted() {
            try persistence.removeBatch(seq: seq)
            unwritten.removals.remove(seq)
        }
        if unwritten.highWater {
            try persistence.saveHighWater(snapshot.lastSeq)
            unwritten.highWater = false
        }
        if unwritten.witness {
            try Self.saveWitness(of: snapshot, persistence)
            unwritten.witness = false
        }
    }
}
