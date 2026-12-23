import Foundation
import TrackexWatchSync

/// Only reset delivery metadata lives outside the data being erased. It survives killing the phone app
/// mid-reset and keeps traffic from before the erase out of the new store: what was queued, and what a second paired
/// Watch still holds (`WatchEraseRecord`).
final class WatchEraseJournal: @unchecked Sendable {
    static let didResolve = Notification.Name("trackex.watch.eraseResolved")

    static let shared = WatchEraseJournal(url: AppServices.supportDirectory().deletingLastPathComponent()
        .appendingPathComponent("watch-erase.json"))

    private let url: URL
    /// The Watch installs the phone has heard from: random identifiers, no more.
    private let installsURL: URL
    private let lock = NSLock()
    /// `installsURL` as last read or written.
    private var knownInstalls: Set<UUID>?

    init(url: URL) {
        self.url = url
        installsURL = url.deletingLastPathComponent().appendingPathComponent("watch-installs.json")
    }

    func queue(_ request: WatchErase) throws {
        try lock.withLock {
            var request = request
            let previous = try read()
            if let previous {
                guard previous.request.id != request.id,
                      previous.request.supersededIDs?.contains(request.id) != true else { return }
                if previous.receipt == nil { request = request.superseding(previous.request) }
            }
            // An unreadable list must not stop the reset; a Watch missing from it is still known by its old fixes.
            let seen = (try? installs()) ?? []
            try write(WatchEraseRecord(request: request, after: previous, seenInstalls: seen))
        }
    }

    func pending() -> WatchErase? {
        lock.withLock { (try? read())?.pending }
    }

    func completed(_ request: WatchErase) -> Bool {
        lock.withLock { (try? read()?.receipt?.id) == request.id }
    }

    func acknowledge(_ receipt: WatchErase.Receipt) throws {
        try lock.withLock {
            guard var record = try read(), record.pending?.id == receipt.id else { return }
            record.acknowledge(receipt)
            try write(record)
        }
    }

    /// A successful activation confirmed that the active Watch has no companion app to erase. Another paired Watch
    /// may have one, so the request is kept for it (`verdict`).
    func settleWithoutWatch() throws {
        try lock.withLock {
            guard var record = try read(), record.pending != nil else { return }
            record.settleWithoutWatch()
            try write(record)
        }
    }

    func allowsTraffic(sentAt: Date?) -> Bool {
        lock.withLock {
            do { return try read()?.allowsTraffic(sentAt: sentAt) ?? true } catch { return false }
        }
    }

    /// Whether to take something a Watch sent (`WatchEraseRecord.verdict`). An install whose traffic is taken is noted:
    /// at the next reset it is one that has to erase.
    func verdict(install: UUID?, oldestFix: Date?, sentAt: Date?) -> WatchEraseRecord.Verdict {
        lock.withLock {
            let verdict: WatchEraseRecord.Verdict
            do {
                verdict = try read()?.verdict(install: install, oldestFix: oldestFix, sentAt: sentAt) ?? .accept
            } catch { return .refuse }
            if verdict == .accept, let install { noteLocked(install) }
            return verdict
        }
    }

    /// Notes an install the phone knew before it kept this list.
    func note(_ install: UUID) {
        lock.withLock { noteLocked(install) }
    }

    private func noteLocked(_ install: UUID) {
        // A list that cannot be read now is not written over; the next delivery tries again.
        guard var all = try? installs(), all.insert(install).inserted else { return }
        do {
            try write(JSONEncoder().encode(all), to: installsURL)
            knownInstalls = all
        } catch {}
    }

    private func installs() throws -> Set<UUID> {
        if let knownInstalls { return knownInstalls }
        // One that cannot be decoded starts again; one that cannot be read throws and is read later.
        let stored = try contents(of: installsURL).flatMap { try? JSONDecoder().decode(Set<UUID>.self, from: $0) } ?? []
        knownInstalls = stored
        return stored
    }

    private func read() throws -> WatchEraseRecord? {
        try contents(of: url).map { try JSONDecoder().decode(WatchEraseRecord.self, from: $0) }
    }

    private func write(_ record: WatchEraseRecord) throws {
        try write(JSONEncoder().encode(record), to: url)
    }

    private func contents(of file: URL) throws -> Data? {
        do { return try Data(contentsOf: file) } catch CocoaError.fileReadNoSuchFile { return nil }
    }

    private func write(_ data: Data, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try? AppServices.excludeFromBackup(file)
    }
}
