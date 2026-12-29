import Foundation
import TrackexCore

/// Dropping what is cached so that a failure or an interruption cannot bring it back: a marker file says what is no
/// longer trusted before anything is removed, and goes only once all of it is gone. Until then none of it is read.
extension RouteTileStore {
    /// What is not trusted; each level includes those before it.
    enum DiskDoubt: Int, Comparable, Sendable {
        case tiles = 1
        /// The tiles and the saved summary (a deletion on this phone).
        case summary
        /// Everything derived from the hub (a recovery boundary).
        case derived

        static func < (left: DiskDoubt, right: DiskDoubt) -> Bool { left.rawValue < right.rawValue }

        func covers(_ file: URL) -> Bool {
            if file.pathExtension == "tile" { return true }
            let name = file.lastPathComponent
            if name == "summary-v2.bin" || name == "summary.bin" { return self >= .summary }
            return self == .derived && (name == "days.txt" || name == "hub-deletions.txt")
        }
    }

    private var doubtFile: URL { directory.appendingPathComponent("invalid") }

    /// What an unfinished invalidation left untrusted, by this launch or an earlier one; nil when the disk is clean.
    var diskDoubt: DiskDoubt? {
        let held = state.withLock { $0.diskDoubt }
        var saved: DiskDoubt?
        do {
            let text = String(data: try disk.read(doubtFile), encoding: .utf8)
            saved = text.flatMap { Int($0) }.flatMap(DiskDoubt.init(rawValue:)) ?? .derived
        } catch where CacheDisk.isMissing(error) {
            saved = nil
        } catch {
            saved = .derived
        }
        return [held, saved].compactMap { $0 }.max()
    }

    /// Drops the tiles in memory, then the files `doubt` covers. False when some are left; they are not read, and the
    /// next read, write or deletion check tries again.
    @discardableResult
    func invalidate(_ doubt: DiskDoubt) -> Bool {
        diskWrites.withLock {
            // Memory first, under the lock, so no draw finds a dropped tile while the files go.
            state.withLock { state in
                state.epoch += 1
                if doubt >= .summary { state.boundaryEpoch += 1 }
                state.memory.removeAll()
                state.failed.removeAll()
                state.bytes = 0
                state.clearingDisk += 1
            }
            defer { state.withLock { $0.clearingDisk -= 1 } }
            return removeUntrusted(doubt)
        }
    }

    /// Finishes an unfinished invalidation; false while it cannot.
    @discardableResult
    func settleDisk() -> Bool {
        guard diskDoubt != nil else { return true }
        return diskWrites.withLock { settleDiskLocked() }
    }

    /// `settleDisk` for a caller that holds `diskWrites`.
    func settleDiskLocked() -> Bool {
        guard let doubt = diskDoubt else { return true }
        return removeUntrusted(doubt)
    }

    /// The caller holds `diskWrites`.
    @discardableResult
    func removeUntrusted(_ doubt: DiskDoubt) -> Bool {
        let scope = max(doubt, diskDoubt ?? doubt)
        state.withLock { state in
            state.diskDoubt = scope
            state.diskBytes = nil
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // In place when an atomic write fails; a half-written marker reads as `derived`.
        let marker = Data(String(scope.rawValue).utf8)
        let marked = (try? disk.write(marker, doubtFile, .atomic)) != nil || (try? disk.write(marker, doubtFile, [])) != nil
        var files: [URL] = []
        do {
            files = try disk.list(directory)
        } catch where CacheDisk.isMissing(error) {
            files = []
        } catch {
            return false
        }
        var gone = true
        for file in files where scope.covers(file) {
            if removeCached(file) { continue }
            gone = false
            // With no marker, an emptied file is all that a later launch can be told by.
            if !marked { try? disk.write(Data(), file, []) }
        }
        guard gone, removeCached(doubtFile) else { return false }
        state.withLock { state in
            state.diskDoubt = nil
            state.diskBytes = 0
        }
        return true
    }

    /// False when the file is still there.
    private func removeCached(_ file: URL) -> Bool {
        do {
            try disk.remove(file)
            return true
        } catch {
            return CacheDisk.isMissing(error)
        }
    }
}
