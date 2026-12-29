import Foundation
import TrackexCore

/// The hub's tile summary (`GET /v1/tiles/summary`) as `RouteTileStore` keeps it, and the revalidation cap it
/// drives: `summary-v2.bin` beside the tiles holds the last summary with its `ETag` and the phone's deletion
/// fingerprint it was saved under, so an offline launch still knows the history's size, days and bounds, and never
/// uses a summary from before a deletion made since. Every summary, fresh, confirmed or saved, is checked against
/// the tile cache (`noteHubSummary`) before it is returned.
extension RouteTileStore {
    /// The app's least time between two revalidations of the tiles. Uploads are drawn from the phone until
    /// the next one (pending points, today's tracks), and the map reloads at most about once a minute.
    public static let defaultRevalidateInterval: TimeInterval = 60

    /// What a summary request started under.
    struct SummaryBoundary {
        var epoch: Int
        var fingerprint: String?
    }

    struct SummaryState {
        /// The summary in memory with its `ETag`; read from disk once (`didRead`).
        var stored: (value: RouteTileSummary, tag: String?)?
        var didRead = false
        /// When the tiles were last marked for revalidation, and the summary revision then (nil: none known).
        var lastRevalidation: Date?
        var revalidatedRevision: String?
        /// A revision that moved inside `revalidateInterval`: the tiles are marked when the interval ends, on the
        /// next load or refresh after it, and `retryDate` (asked with no keys) tells the map when, so an idle map catches up too.
        var deferredRevision: String?
    }

    /// Asks the hub for the summary (304 keeps the saved one) and checks the summary it returns against the tile
    /// cache before anything is drawn (`noteHubSummary`): a hub deletion sequence other than the one the cache
    /// was filled under, or a day the cache was filled under and the summary no longer lists, drops the cache.
    /// A fresh summary is saved only after that check, so a summary on disk never outlives the tiles it
    /// condemns. Unreachable, refused, failed or, with a summary saved, not answered in time: the saved summary,
    /// checked the same way (an offline launch included), and the hub is left alone for `backoff` when it cannot be
    /// reached (not when the read was only interrupted). A hub without the summary (404 or 400) or a reply that does
    /// not decode: nil, and the saved one is removed.
    func readSummary() async -> RouteTileSummary? {
        let stored = storedSummary()
        let recovery = state.withLock { $0.recovery }
        let started = SummaryBoundary(epoch: state.withLock { $0.boundaryEpoch }, fingerprint: knownFingerprint())
        do {
            let summary: RouteTileSummary?
            let validator = stored?.tag
            let hub = self.hub
            let request: @Sendable () async throws -> HubResult<Data> = {
                guard let position = recovery.position else { return try await hub.tileSummary(ifNoneMatch: validator) }
                return try await HubRecoveryRead.$position.withValue(position) {
                    try await hub.tileSummary(ifNoneMatch: nil)
                }
            }
            switch try await stored == nil ? request() : inTime(request) {
            case .notModified:
                guard await stillStands(started) else { return nil }
                // Read again after the wait: what was saved before it may have been replaced meanwhile.
                summary = storedSummary()?.summary
                if let summary { await noteHubSummary(summary) }
            case let .fresh(body, tag):
                summary = await acceptSummary(body, tag: tag, from: started)
            }
            return summary
        } catch let HubError.rejected(status, _, _) where status == 404 || status == 400 {
            dropSummary()
            return nil
        } catch let error as HubError where error.holdsRecoveredHistory {
            holdForRecovery(RouteTileRecoveryHold(error))
            return nil
        } catch HubError.unreachable, HubError.notPaired, HubError.unauthorized, HubError.pinMismatch {
            // An interrupted request says nothing about the hub: the tiles still on screen may go on asking it.
            if Task.isCancelled { return await checkedStored() }
            return await savedSummaryWhileUnreachable()
        } catch {
            return await checkedStored()
        }
    }

    /// A fresh summary, checked and saved. Nil for one that does not decode (the saved one goes too) or that was
    /// asked for before a deletion or recovery boundary.
    private func acceptSummary(_ body: Data, tag: String?, from started: SummaryBoundary) async -> RouteTileSummary? {
        guard let decoded = try? RouteTileSummary.decode(body) else {
            dropSummary()
            return nil
        }
        guard await stillStands(started) else { return nil }
        await noteHubSummary(decoded)
        keepSummary(decoded, body: body, tag: tag, from: started)
        return decoded
    }

    /// Whether no deletion or recovery boundary was crossed since `started`. The deletions are read afresh: one the
    /// store has and the cache has not seen yet counts too.
    private func stillStands(_ started: SummaryBoundary) async -> Bool {
        guard let now = await readDeletions(), now.fingerprint == started.fingerprint else { return false }
        return state.withLock { $0.boundaryEpoch == started.epoch }
    }

    /// The saved summary (read again: a wait may have replaced it), after checking it against the tile cache.
    func checkedStored() async -> RouteTileSummary? {
        guard let stored = storedSummary()?.summary else { return nil }
        await noteHubSummary(stored)
        return stored
    }

    /// The summary after the status read: a hub that could not be reached is not asked again, and one that is slow
    /// only when no summary is saved, so the map never waits through a second deadline to show what it holds.
    func readSummary(at position: HubRecoveryPosition?, after contact: HubContact) async -> RouteTileSummary? {
        if contact == .unreachable { return await savedSummaryWhileUnreachable() }
        if contact == .slow, let saved = await checkedStored() { return saved }
        guard let position else { return await readSummary() }
        return await HubRecoveryRead.$position.withValue(position) { await readSummary() }
    }

    /// The saved summary with the hub left alone for `backoff`, since it cannot be reached.
    func savedSummaryWhileUnreachable() async -> RouteTileSummary? {
        let until = clock().addingTimeInterval(backoff)
        state.withLock { $0.quietUntil = until }
        return await checkedStored()
    }

    /// Marks every tile for one revalidation when the summary's revision moved since the last one (or none is
    /// known) and `revalidateInterval` has passed since it (a clock set back counts as passed). A revision
    /// that moved inside the interval is held (`deferredRevision`) and marked when the interval ends.
    func revalidateIfDue(revision: String?) {
        let now = clock()
        state.withLock { state in
            let due = state.summary.lastRevalidation.map { now.timeIntervalSince($0) >= revalidateInterval || now < $0 } ?? true
            let moved = revision == nil || revision != state.summary.revalidatedRevision
            guard moved else {
                state.summary.deferredRevision = nil
                return
            }
            guard due else {
                if let revision { state.summary.deferredRevision = revision }
                return
            }
            state.generation += 1
            state.summary.lastRevalidation = now
            state.summary.revalidatedRevision = revision
            state.summary.deferredRevision = nil
        }
    }

    /// When a held revision is due (nil: none held).
    func deferredRevalidationDate() -> Date? {
        state.withLock { state in
            guard state.summary.deferredRevision != nil, let last = state.summary.lastRevalidation else { return nil }
            return last.addingTimeInterval(revalidateInterval)
        }
    }

    /// Marks the tiles for revalidation when a held revision has come due.
    func applyDeferredRevalidation(now: Date) {
        state.withLock { state in
            guard let revision = state.summary.deferredRevision, let last = state.summary.lastRevalidation,
                  now.timeIntervalSince(last) >= revalidateInterval || now < last else { return }
            state.generation += 1
            state.summary.lastRevalidation = now
            state.summary.revalidatedRevision = revision
            state.summary.deferredRevision = nil
        }
    }

    /// Tile revalidations since launch, for tests.
    var revalidations: Int { state.withLock { $0.generation } }

    /// The saved summary: its `ETag`, the phone's deletion fingerprint it was saved under, then the body
    /// (`summary.bin`, the layout before the fingerprint, is removed when found).
    private var summaryFile: URL { directory.appendingPathComponent("summary-v2.bin") }
    private var legacySummaryFile: URL { directory.appendingPathComponent("summary.bin") }

    /// The summary in memory, or read from disk the first time. One saved under another deletion fingerprint
    /// than the cache's is removed unread: a deletion made since may be in it (its days and its box).
    private func storedSummary() -> (summary: RouteTileSummary, tag: String?)? {
        let cached = state.withLock { state in state.summary.didRead ? Optional(state.summary.stored) : nil }
        if let cached { return cached.map { ($0.value, $0.tag) } }
        // Not remembered as read: a later call may manage to remove it.
        if let doubt = diskDoubt, doubt >= .summary, !settleDisk() { return nil }
        try? disk.remove(legacySummaryFile)
        var read: (RouteTileSummary, String?)?
        if let data = try? disk.read(summaryFile) {
            var rest = data[...]
            if let tag = Self.takeField(&rest), let fingerprint = Self.takeField(&rest),
               fingerprint == knownFingerprint(), let summary = try? RouteTileSummary.decode(Data(rest)) {
                read = (summary, tag.isEmpty ? nil : tag)
            } else {
                try? disk.remove(summaryFile)
            }
        }
        state.withLock { state in
            state.summary.stored = read.map { (value: $0.0, tag: $0.1) }
            state.summary.didRead = true
        }
        return read
    }

    /// One length-prefixed (2 bytes, little-endian) UTF-8 field off the front of `data`.
    private static func takeField(_ data: inout Data.SubSequence) -> String? {
        guard data.count >= 2 else { return nil }
        let length = Int(data[data.startIndex]) | Int(data[data.startIndex + 1]) << 8
        guard data.count >= 2 + length else { return nil }
        let field = String(data: data[(data.startIndex + 2)..<(data.startIndex + 2 + length)], encoding: .utf8)
        data = data[(data.startIndex + 2 + length)...]
        return field
    }

    private static func field(_ text: String) -> Data {
        let bytes = Data(text.utf8.prefix(Int(UInt16.max)))
        return Data([UInt8(bytes.count & 0xFF), UInt8(bytes.count >> 8)]) + bytes
    }

    /// Keeps a fresh summary in memory and, when it came with an `ETag`, on disk with the deletion fingerprint.
    private func keepSummary(_ summary: RouteTileSummary, body: Data, tag: String?, from started: SummaryBoundary) {
        diskWrites.withLock {
            guard !state.withLock({ $0.stopped || $0.boundaryEpoch != started.epoch }) else { return }
            keepActiveSummary(summary, body: body, tag: tag, fingerprint: started.fingerprint)
        }
    }

    private func keepActiveSummary(_ summary: RouteTileSummary, body: Data, tag: String?, fingerprint: String?) {
        state.withLock { state in
            state.summary.stored = (summary, tag)
            state.summary.didRead = true
        }
        if let doubt = diskDoubt, doubt >= .summary, !settleDiskLocked() { return }
        guard state.withLock({ $0.recovery.position == nil }), let tag, let fingerprint else {
            discardSummaryFileLocked()
            return
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try disk.write(Self.field(tag) + Self.field(fingerprint) + body, summaryFile, .atomic)
        } catch {
            // The older summary, with its days and box, must not come back at the next launch.
            discardSummaryFileLocked()
        }
    }

    /// The caller holds `diskWrites`.
    private func discardSummaryFileLocked() {
        if !disk.discard(summaryFile) { removeUntrusted(.summary) }
    }

    func dropSummary() {
        state.withLock { state in
            state.summary.stored = nil
            state.summary.didRead = true
        }
        diskWrites.withLock { discardSummaryFileLocked() }
    }
}
