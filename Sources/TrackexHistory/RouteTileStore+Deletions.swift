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
        if knownFingerprint() != deletions.fingerprint {
            clear()
            writeFingerprint(deletions.fingerprint)
        }
        return deletions
    }

    public func noteHubDays(_ days: Set<LocalDay>) async {
        let known = knownDays()
        let filled = state.withLock { !$0.memory.isEmpty } || countedDiskBytes() > 0
        if let known {
            // New days only make tiles stale, which revalidation fixes; a missing day makes them wrong.
            if !known.isSubset(of: days) { clear() }
        } else if filled {
            // A cache from before the day list was kept: nothing says which days it holds.
            clear()
        }
        if known != days { writeKnownDays(days) }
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
        try? Data(fingerprint.utf8).write(to: fingerprintFile, options: .atomic)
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
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let text = days.sorted().map(\.description).joined(separator: "\n")
        try? Data(text.utf8).write(to: daysFile, options: .atomic)
        state.withLock { state in
            state.knownDays = days
            state.didReadKnownDays = true
        }
    }
}
