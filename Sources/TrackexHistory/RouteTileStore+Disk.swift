import Foundation
import TrackexCore

/// The disk cache of `RouteTileStore`: one file per final tile under its folder, capped at `diskLimit`
/// bytes, least recently used first out (the modification date, set on every write, disk read and 304).
extension RouteTileStore {
    /// One file per tile, `z-x-y.tile`: a `u16` ETag length, the ETag, then the payload as the hub sent it.
    func file(_ key: RouteTileKey) -> URL {
        directory.appendingPathComponent("\(key.z)-\(key.x)-\(key.y).tile")
    }

    /// A tile file without an ETag (written before partial tiles were kept off disk) is not final and is
    /// removed. Nothing is read while a clear removes the files,
    /// or after one that could not finish.
    func readDisk(_ key: RouteTileKey) -> (RouteTile, String?)? {
        guard state.withLock({ $0.clearingDisk == 0 && $0.recoveryVerified && $0.recovery.position == nil }) else { return nil }
        guard settleDisk(), let data = try? Data(contentsOf: file(key)), data.count >= 2 else { return nil }
        let length = Int(data[data.startIndex]) | Int(data[data.startIndex + 1]) << 8
        guard length > 0, data.count >= 2 + length else {
            removeFile(key)
            return nil
        }
        let tagBytes = data.subdata(in: (data.startIndex + 2)..<(data.startIndex + 2 + length))
        let payload = data.subdata(in: (data.startIndex + 2 + length)..<data.endIndex)
        guard let tile = try? RouteTilePayload.decode(payload, for: key) else {
            removeFile(key)
            return nil
        }
        touch(key)
        return (tile, String(data: tagBytes, encoding: .utf8))
    }

    /// Writes a final tile (one with an ETag), then trims the folder when it is past `diskLimit`.
    func writeDisk(_ key: RouteTileKey, payload: Data, etag: String, epoch: Int) {
        diskWrites.withLock {
            guard !state.withLock({ $0.stopped }) else { return }
            writeActiveTile(key, payload: payload, etag: etag, epoch: epoch)
        }
    }

    private func writeActiveTile(_ key: RouteTileKey, payload: Data, etag: String, epoch: Int) {
        guard state.withLock({ $0.epoch == epoch && $0.recoveryVerified && $0.recovery.position == nil }),
              settleDiskLocked()
        else { return }
        let tag = Data(etag.utf8.prefix(Int(UInt16.max)))
        var data = Data([UInt8(tag.count & 0xFF), UInt8(tag.count >> 8)])
        data.append(tag)
        data.append(payload)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = file(key)
        _ = countedDiskBytes()
        let previous = Self.fileSize(url)
        guard (try? disk.write(data, url, .atomic)) != nil else {
            // The older tile and its tag must not stand in for the one that could not be saved.
            if !disk.discard(url) { removeUntrusted(.tiles) }
            state.withLock { $0.diskBytes = nil }
            return
        }
        // Clears wait for this write (`diskWrites`); the epoch is checked again all the same.
        if state.withLock({ $0.epoch != epoch }) {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try? FileManager.default.setAttributes([.modificationDate: clock()], ofItemAtPath: url.path)
        let total = state.withLock { state -> Int in
            let total = (state.diskBytes ?? 0) + data.count - previous
            state.diskBytes = total
            return total
        }
        if total > diskLimit { trimDisk() }
    }

    /// Marks the file of `key` as just used (its modification date), the disk cache's LRU order.
    func touch(_ key: RouteTileKey) {
        try? FileManager.default.setAttributes([.modificationDate: clock()], ofItemAtPath: file(key).path)
    }

    func removeFile(_ key: RouteTileKey) {
        let url = file(key)
        let size = Self.fileSize(url)
        guard (try? FileManager.default.removeItem(at: url)) != nil else { return }
        state.withLock { state in state.diskBytes = state.diskBytes.map { max(0, $0 - size) } }
    }

    private static func fileSize(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    /// A tile file with its size and last use.
    private struct TileFile {
        var url: URL
        var size: Int
        var used: Date
    }

    /// The tile files with their size and last use.
    private func tileFiles() -> [TileFile] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        return files.filter { $0.pathExtension == "tile" }.map { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            return TileFile(url: url, size: values?.fileSize ?? 0, used: values?.contentModificationDate ?? .distantPast)
        }
    }

    /// Bytes of tile files on disk, counted from the folder the first time.
    func countedDiskBytes() -> Int {
        if let known = state.withLock({ $0.diskBytes }) { return known }
        let total = tileFiles().reduce(0) { $0 + $1.size }
        return state.withLock { state in
            if state.diskBytes == nil { state.diskBytes = total }
            return state.diskBytes ?? total
        }
    }

    /// Removes the least recently used tile files until the folder is at 90 % of `diskLimit`, so a trim
    /// does not run on every write. One trim at a time.
    private func trimDisk() {
        guard state.withLock({ state -> Bool in
            guard !state.trimmingDisk else { return false }
            state.trimmingDisk = true
            return true
        }) else { return }
        defer { state.withLock { $0.trimmingDisk = false } }
        let files = tileFiles().sorted { $0.used < $1.used }
        var total = files.reduce(0) { $0 + $1.size }
        let target = diskLimit / 10 * 9
        for file in files where total > target {
            if (try? FileManager.default.removeItem(at: file.url)) != nil { total -= file.size }
        }
        state.withLock { $0.diskBytes = total }
    }
}
