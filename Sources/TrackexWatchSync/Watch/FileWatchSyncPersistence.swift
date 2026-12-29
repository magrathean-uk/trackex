import Foundation
import TrackexCore

/// One file for the main value and a directory beside it (`<name>.batches/<seq>.json`), each written atomically.
/// Beside them `<name>.highwater` holds the highest batch number saved. On the watch they stay readable after first
/// unlock, so background launches can append points while the watch is locked. None is backed up: a copy that comes
/// back later repeats batch numbers the phone has already committed, and the phone takes a repeated number for a
/// repeated batch.
public struct FileWatchSyncPersistence: WatchSyncPersistence {
    private let url: URL

    public init(url: URL) { self.url = url }

    var batchDirectory: URL { url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".batches") }

    public func load() throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    public func save(_ data: Data) throws {
        try Self.write(data, to: url)
        // Every atomic save makes a new file, so it is marked each time.
        Self.excludeFromBackup(url)
    }

    public func loadBatches() throws -> [Int: Data] {
        guard FileManager.default.fileExists(atPath: batchDirectory.path) else { return [:] }
        var batches: [Int: Data] = [:]
        for file in try FileManager.default.contentsOfDirectory(at: batchDirectory, includingPropertiesForKeys: nil)
        where file.pathExtension == "json" {
            // An atomic write's temporary file, or anything else, is not a batch.
            guard let seq = Int(file.deletingPathExtension().lastPathComponent) else { continue }
            batches[seq] = try Data(contentsOf: file)
        }
        return batches
    }

    public func saveBatch(_ data: Data, seq: Int) throws {
        try Self.write(data, to: batchDirectory.appendingPathComponent("\(seq).json"))
        Self.excludeFromBackup(batchDirectory)
    }

    public func removeBatch(seq: Int) throws {
        let file = batchDirectory.appendingPathComponent("\(seq).json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        try FileManager.default.removeItem(at: file)
    }

    private var highWaterURL: URL { url.appendingPathExtension("highwater") }

    public func loadHighWater() throws -> Int? {
        guard FileManager.default.fileExists(atPath: highWaterURL.path) else { return nil }
        let text = String(bytes: try Data(contentsOf: highWaterURL), encoding: .utf8)
        return text.flatMap { Int($0) }.flatMap { (0...Contract.maxWatchSeq).contains($0) ? $0 : nil }
    }

    public func saveHighWater(_ seq: Int) throws {
        try Self.write(Data(String(seq).utf8), to: highWaterURL)
        Self.excludeFromBackup(highWaterURL)
    }

    public func keepMainAside() throws {
        try Self.keepCopy(of: url)
    }

    public func keepBatchAside(seq: Int) throws {
        try Self.keepCopy(of: batchDirectory.appendingPathComponent("\(seq).json"))
    }

    public func setAsideMain() throws {
        try Self.setAside(url)
    }

    public func hasSetAsideMain() throws -> Bool {
        let folder = url.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: folder.path) else { return false }
        return try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .contains { $0.hasPrefix(url.lastPathComponent + "." + Self.asidePrefix) }
    }

    public func setAsideBatch(seq: Int) throws {
        try Self.setAside(batchDirectory.appendingPathComponent("\(seq).json"))
    }

    private static let asidePrefix = "unreadable-"

    /// Renames `file` to an ending under which nothing here reads it. It stays until Trackex is reset.
    private static func setAside(_ file: URL) throws {
        let aside = file.appendingPathExtension(asidePrefix + UUID().uuidString)
        try FileManager.default.moveItem(at: file, to: aside)
        excludeFromBackup(aside)
    }

    /// A copy under an ending nothing here reads. It stays until Trackex is reset. Its ending differs from a set-aside
    /// value's, which without a main value would mean a repair was cut off.
    private static func keepCopy(of file: URL) throws {
        let copy = file.appendingPathExtension("left-out-" + UUID().uuidString)
        try FileManager.default.copyItem(at: file, to: copy)
        excludeFromBackup(copy)
    }

    private static func excludeFromBackup(_ url: URL) {
        var item = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? item.setResourceValues(values)
    }

    private static func write(_ data: Data, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS) || os(watchOS)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: file, options: .atomic)
        #endif
    }
}
