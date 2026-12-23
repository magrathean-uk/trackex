import GRDB
import Synchronization
import TrackexCore

/// The rules revision of the last committed transaction, kept in memory. The map and the Day compare it on the main
/// thread, where a read of the database would wait for everything queued before it: an import, a deletion, an upload.
/// It is set on the store's own queue as a transaction ends, so no later read can carry a newer revision.
final class RulesRevisionMemory: TransactionObserver, Sendable {
    private struct State {
        var value: Int64?
        var changed = false
    }

    private let state = Mutex(State())

    /// Nil until `follow` ran, or when the counter could not be read after a commit that raised it.
    var value: Int64? { state.withLock { $0.value } }

    /// Reads the stored counter and follows every commit from here on. The database holds the observer weakly.
    func follow(_ writer: DatabaseQueue) throws {
        writer.add(transactionObserver: self)
        try writer.read { db in try take(db) }
    }

    private func take(_ db: Database) throws {
        let read = try GRDBPointSink.rulesRevision(db).value
        state.withLock { $0.value = read }
    }

    /// The counter's triggers count too: their writes are part of the statement that fires them.
    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { eventKind.tableName == "rules_revision" }

    func databaseDidChange(with event: DatabaseEvent) { state.withLock { $0.changed = true } }

    func databaseDidCommit(_ db: Database) {
        let changed = state.withLock { state in
            defer { state.changed = false }
            return state.changed
        }
        guard changed else { return }
        do { try take(db) } catch { state.withLock { $0.value = nil } }
    }

    func databaseDidRollback(_ db: Database) { state.withLock { $0.changed = false } }
}
