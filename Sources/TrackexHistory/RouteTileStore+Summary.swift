import Foundation
import TrackexCore

/// The hub's tile summary (`GET /v1/tiles/summary`) as `RouteTileStore` keeps it, and the revalidation cap it
/// drives: `summary.bin` beside the tiles holds the last summary with its `ETag` (the tile file layout), so an
/// offline launch still knows the history's size, days and bounds.
extension RouteTileStore {
    /// The app's least time between two revalidations of the tiles. Uploads are drawn from the phone until
    /// the next one (pending points, today's tracks), and the map reloads at most about once a minute.
    public static let defaultRevalidateInterval: TimeInterval = 60

    struct SummaryState {
        /// The summary in memory with its `ETag`; read from disk once (`didRead`).
        var stored: (value: RouteTileSummary, tag: String?)?
        var didRead = false
        /// When the tiles were last marked for revalidation, and the summary revision then (nil: none known).
        var lastRevalidation: Date?
        var revalidatedRevision: String?
    }

    /// Asks the hub for the summary (304 keeps the saved one); a day the cache was filled under and the summary
    /// no longer lists drops the cache (`noteHubDays`). Unreachable, refused or failed: the saved summary, and
    /// the hub is left alone for `backoff` when it cannot be reached. A hub without the summary (404 or 400):
    /// nil, and the saved one is removed.
    func readSummary() async -> RouteTileSummary? {
        let stored = storedSummary()
        do {
            let summary: RouteTileSummary?
            switch try await hub.tileSummary(ifNoneMatch: stored?.tag) {
            case .notModified:
                // Read again after the wait: what was saved before it may have been replaced meanwhile.
                summary = storedSummary()?.summary
            case let .fresh(body, tag):
                let decoded = try RouteTileSummary.decode(body)
                keepSummary(decoded, body: body, tag: tag)
                summary = decoded
            }
            if let summary { await noteHubDays(Set(summary.days)) }
            return summary
        } catch let HubError.rejected(status, _, _) where status == 404 || status == 400 {
            dropSummary()
            return nil
        } catch HubError.unreachable, HubError.notPaired, HubError.unauthorized, HubError.pinMismatch {
            let until = clock().addingTimeInterval(backoff)
            state.withLock { $0.quietUntil = until }
            return stored?.summary
        } catch {
            return stored?.summary
        }
    }

    /// Marks every tile for one revalidation when the summary's revision moved since the last one (or none is
    /// known) and `revalidateInterval` has passed since it (a clock set back counts as passed). A revision
    /// that moved inside the interval is revalidated on the first refresh after it.
    func revalidateIfDue(revision: String?) {
        let now = clock()
        state.withLock { state in
            let due = state.summary.lastRevalidation.map { now.timeIntervalSince($0) >= revalidateInterval || now < $0 } ?? true
            let moved = revision == nil || revision != state.summary.revalidatedRevision
            guard due, moved else { return }
            state.generation += 1
            state.summary.lastRevalidation = now
            state.summary.revalidatedRevision = revision
        }
    }

    /// Tile revalidations since launch, for tests.
    var revalidations: Int { state.withLock { $0.generation } }

    private var summaryFile: URL { directory.appendingPathComponent("summary.bin") }

    /// The summary in memory, or read from disk the first time.
    private func storedSummary() -> (summary: RouteTileSummary, tag: String?)? {
        let cached = state.withLock { state in state.summary.didRead ? Optional(state.summary.stored) : nil }
        if let cached { return cached.map { ($0.value, $0.tag) } }
        var read: (RouteTileSummary, String?)?
        if let data = try? Data(contentsOf: summaryFile), data.count >= 2 {
            let length = Int(data[data.startIndex]) | Int(data[data.startIndex + 1]) << 8
            if length > 0, data.count >= 2 + length,
               let summary = try? RouteTileSummary.decode(data.subdata(in: (data.startIndex + 2 + length)..<data.endIndex)) {
                let tag = String(data: data.subdata(in: (data.startIndex + 2)..<(data.startIndex + 2 + length)), encoding: .utf8)
                read = (summary, tag)
            }
        }
        state.withLock { state in
            state.summary.stored = read.map { (value: $0.0, tag: $0.1) }
            state.summary.didRead = true
        }
        return read
    }

    /// Keeps a fresh summary in memory and, when it came with an `ETag`, on disk.
    private func keepSummary(_ summary: RouteTileSummary, body: Data, tag: String?) {
        state.withLock { state in
            state.summary.stored = (summary, tag)
            state.summary.didRead = true
        }
        guard let tag else {
            try? FileManager.default.removeItem(at: summaryFile)
            return
        }
        let tagBytes = Data(tag.utf8.prefix(Int(UInt16.max)))
        var data = Data([UInt8(tagBytes.count & 0xFF), UInt8(tagBytes.count >> 8)])
        data.append(tagBytes)
        data.append(body)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: summaryFile, options: .atomic)
    }

    private func dropSummary() {
        state.withLock { state in
            state.summary.stored = nil
            state.summary.didRead = true
        }
        try? FileManager.default.removeItem(at: summaryFile)
    }
}
