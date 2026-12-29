import Foundation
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

    /// Removes every saved reply.
    func removeAll() { keys().forEach { remove($0) } }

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
