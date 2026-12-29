import Foundation
import Synchronization
import TrackexCore

/// What keeps deleted and forgotten history out of the cache folder.
extension HistoryDiskCache {
    /// Writes the reply under `key` back as `scrub` leaves it. A file that cannot be decoded or written back is
    /// removed, so what the scrub takes out never stays. False when the file may still hold it: it cannot be read now
    /// because the phone is locked, or it could not be removed.
    func rewrite<Item: Codable & Sendable & Equatable>(
        _ key: CacheKey, as type: Item.Type, scrub: ([PageRecord<Item>]) -> [PageRecord<Item>]
    ) -> Bool {
        let data: Data
        do {
            data = try disk.read(url(key))
        } catch let error as CocoaError where error.code == .fileReadNoPermission {
            return false
        } catch where CacheDisk.isMissing(error) {
            return true
        } catch {
            return remove(key)
        }
        guard var entry: CacheEntry<Item> = decode(data, as: key) else { return remove(key) }
        let pages = scrub(entry.pages)
        guard pages != entry.pages else { return true }
        entry.pages = pages
        return write(entry) || remove(key)
    }

    /// False when the file is still there.
    @discardableResult
    func remove(_ key: CacheKey) -> Bool {
        do {
            try disk.remove(url(key))
            return true
        } catch {
            return CacheDisk.isMissing(error)
        }
    }

    /// Not a `.json` file, so it is never taken for a reply. There while a `removeAll` is unfinished.
    private var invalidFile: URL { directory.appendingPathComponent("invalid") }

    /// Whether a `removeAll` of this launch or an earlier one has not finished.
    var isDoubtful: Bool {
        if doubt.held.withLock({ $0 }) { return true }
        do {
            _ = try disk.read(invalidFile)
            return true
        } catch {
            return !CacheDisk.isMissing(error)
        }
    }

    /// Removes every saved reply. A marker says first that none is trusted, and goes only once all are gone; when it
    /// cannot be written, a file that cannot be removed is emptied instead. False when some may be left: nothing is
    /// read or saved until a later call removes them.
    @discardableResult
    func removeAll() -> Bool {
        let saved = try? listedKeys()
        if saved?.isEmpty == true, !isDoubtful { return true }
        doubt.held.withLock { $0 = true }
        // Readable while the phone is locked, like the scrub mark; written in place when an atomic write fails.
        let protection = Data.WritingOptions.completeFileProtectionUntilFirstUserAuthentication
        let marked = (try? disk.write(Data("1".utf8), invalidFile, [.atomic, protection])) != nil
            || (try? disk.write(Data("1".utf8), invalidFile, protection)) != nil
        guard let saved else { return false }
        var gone = true
        for key in saved where !remove(key) {
            gone = false
            if !marked { try? disk.write(Data(), url(key), []) }
        }
        guard gone else { return false }
        do {
            try disk.remove(invalidFile)
        } catch {
            guard CacheDisk.isMissing(error) else { return false }
        }
        doubt.held.withLock { $0 = false }
        return true
    }

    private struct SavedFile {
        var key: CacheKey
        var size: Int
        var used: Date
    }

    /// Removes the files about one day past the limits, the ones saved or read longest ago first. A read writes its
    /// file again, so the modification date is the last use. The newest always stays.
    func trimOneDayFiles() {
        let wanted: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = keys().filter { $0.oneDay != nil }.map { key -> SavedFile in
            let values = try? url(key).resourceValues(forKeys: wanted)
            return SavedFile(key: key, size: values?.fileSize ?? 0, used: values?.contentModificationDate ?? .distantPast)
        }
        var bytes = 0
        for (index, file) in files.sorted(by: { $0.used > $1.used }).enumerated() {
            bytes += file.size
            if index > 0, index >= oneDayFiles || bytes > oneDayBytes { remove(file.key) }
        }
    }

    /// The deletions already taken out of the saved replies: each tombstone's sequence with its `deleted_at` in
    /// milliseconds (a repeated deletion of a day moves it on), and the last import undo operation.
    struct ScrubMark: Codable {
        var deletions: [Int64: Int64] = [:]
        var lastUndo: Int64 = 0
    }

    /// Not a `.json` file, so it is never taken for a reply.
    private var scrubMarkFile: URL { directory.appendingPathComponent("scrubbed-deletions") }

    /// Empty when nothing was scrubbed yet.
    func scrubMark() -> ScrubMark {
        guard let data = try? disk.read(scrubMarkFile) else { return ScrubMark() }
        return (try? JSONDecoder().decode(ScrubMark.self, from: data)) ?? ScrubMark()
    }

    /// Readable while the phone is locked, unlike the replies: it holds no day and no place. False when it was not
    /// saved.
    func saveScrubMark(_ mark: ScrubMark) -> Bool {
        guard let data = try? JSONEncoder().encode(mark) else { return false }
        return (try? disk.write(data, scrubMarkFile, [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
    }
}
