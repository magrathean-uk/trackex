import Foundation
import TrackexCore

/// What `RouteTileStore` follows to keep a deleted day out of its tiles: the phone's deletion
/// fingerprint (`deletions.txt`) and the days the hub last listed (`days.txt`), both beside the tiles.
extension RouteTileStore {
    public func checkDeletions() async -> Bool {
        guard let deletions = await readDeletions() else { return false }
        return !deletions.hasUnconfirmed
    }

    /// The deletion state, after dropping the cache when its fingerprint moved; nil when unreadable.
    func readDeletions() async -> RouteTileDeletionState? {
        guard let deletions = try? await deletionState() else { return nil }
        settleDisk()
        if knownFingerprint() != deletions.fingerprint {
            // The summary first: its days and box may hold the deleted day (it was saved under the old print).
            dropSummary()
            // The marker moves only once the old files are gone, so a failed removal is tried again.
            if invalidate(.summary) { writeFingerprint(deletions.fingerprint) }
        }
        return deletions
    }

    /// Checks a hub summary against the cache before it is used or saved: a hub deletion sequence other than the
    /// one the cache was filled under (a deletion on the hub, from any client, including an area purge that
    /// leaves its day listed) drops every tile, as does a cache whose sequence is unknown; then the day rule of
    /// `noteHubDays`, once the hub has built every day: until then it lists days that may turn out to have no line,
    /// and one of them leaving the list is no deletion. The new sequence is written after the drop, so a crash
    /// between them drops again.
    func noteHubSummary(_ summary: RouteTileSummary) async {
        let known = knownHubDeletions()
        let filled = state.withLock { !$0.memory.isEmpty } || countedDiskBytes() > 0
        if known != summary.deletions, known != nil || filled, !invalidate(.tiles) { return }
        if known != summary.deletions { writeHubDeletions(summary.deletions) }
        guard summary.cold == 0 else {
            // Nothing is known of the tiles' days yet: from here the deletion sequence alone vouches for them, until
            // the first whole list.
            if knownDays() == nil { await noteHubDays([]) }
            return
        }
        await noteHubDays(Set(summary.days))
    }

    private var hubDeletionsFile: URL { directory.appendingPathComponent("hub-deletions.txt") }

    private func knownHubDeletions() -> Int64? {
        if let known = state.withLock({ $0.didReadHubDeletions ? Optional($0.hubDeletions) : nil }) { return known }
        let stored = (try? Data(contentsOf: hubDeletionsFile)).flatMap { String(data: $0, encoding: .utf8) }
            .flatMap { Int64($0) }
        state.withLock { state in
            state.hubDeletions = stored
            state.didReadHubDeletions = true
        }
        return stored
    }

    private func writeHubDeletions(_ sequence: Int64) {
        if state.withLock({ $0.recovery.position == nil }) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? disk.write(Data(String(sequence).utf8), hubDeletionsFile, .atomic)
        }
        state.withLock { state in
            state.hubDeletions = sequence
            state.didReadHubDeletions = true
        }
    }

    public func noteHubDays(_ days: Set<LocalDay>) async {
        let known = knownDays()
        let filled = state.withLock { !$0.memory.isEmpty } || countedDiskBytes() > 0
        var dropped = true
        if let known {
            // New days only make tiles stale, which revalidation fixes; a missing day makes them wrong.
            if !known.isSubset(of: days) { dropped = invalidate(.tiles) }
        } else if filled {
            // A cache from before the day list was kept: nothing says which days it holds.
            dropped = invalidate(.tiles)
        }
        if dropped, known != days { writeKnownDays(days) }
    }

    private var fingerprintFile: URL { directory.appendingPathComponent("deletions.txt") }

    func knownFingerprint() -> String? {
        if let known = state.withLock({ $0.fingerprint }) { return known }
        let stored = (try? Data(contentsOf: fingerprintFile)).flatMap { String(data: $0, encoding: .utf8) }
        state.withLock { $0.fingerprint = stored }
        return stored
    }

    func writeFingerprint(_ fingerprint: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? disk.write(Data(fingerprint.utf8), fingerprintFile, .atomic)
        state.withLock { $0.fingerprint = fingerprint }
    }

    private var daysFile: URL { directory.appendingPathComponent("days.txt") }

    private func knownDays() -> Set<LocalDay>? {
        if let known = state.withLock({ $0.didReadKnownDays ? Optional($0.knownDays) : nil }) { return known }
        let stored = (try? Data(contentsOf: daysFile)).flatMap { String(data: $0, encoding: .utf8) }
            .map { Set($0.split(separator: "\n").compactMap { LocalDay(String($0)) }) }
        state.withLock { state in
            state.knownDays = stored
            state.didReadKnownDays = true
        }
        return stored
    }

    private func writeKnownDays(_ days: Set<LocalDay>) {
        if state.withLock({ $0.recovery.position == nil }) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let text = days.sorted().map(\.description).joined(separator: "\n")
            do {
                try disk.write(Data(text.utf8), daysFile, .atomic)
            } catch {
                // An older, shorter list would miss the deletion of a day it lacks. Removed, not emptied: without a
                // list the next launch drops the tiles.
                do {
                    try disk.remove(daysFile)
                } catch where !CacheDisk.isMissing(error) {
                    diskWrites.withLock { _ = removeUntrusted(.derived) }
                } catch {}
            }
        }
        state.withLock { state in
            state.knownDays = days
            state.didReadKnownDays = true
        }
    }
}
