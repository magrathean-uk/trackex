import Foundation
import TrackexCore
@testable import TrackexWatchSync

let watchFixtureRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("fixtures/watch")

func watchFixtures(_ kind: String) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(at: watchFixtureRoot.appendingPathComponent(kind), includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
}

func watchFixture(_ name: String) throws -> Data {
    try Data(contentsOf: watchFixtureRoot.appendingPathComponent("valid/\(name).json"))
}

/// JSON values compared as Foundation objects, so key order and number spelling do not matter.
func sameJSON(_ a: Data, _ b: Data) throws -> Bool {
    let x = try JSONSerialization.jsonObject(with: a) as? NSObject
    let y = try JSONSerialization.jsonObject(with: b) as? NSObject
    return x != nil && x == y
}

struct ScriptedFailure: Error {}

/// In-memory persistence; a test "restarts" the watch by building a new queue on the same values. It counts the
/// writes and can fail every write after a number of them, to stand for a process exit at that point.
final class MemoryPersistence: WatchSyncPersistence, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private var batches: [Int: Data] = [:]
    private var failSaves = false
    private var writesLeft: Int?
    private var failingBatch: Int?
    private(set) var mainWrites = 0
    private(set) var batchWrites = 0
    private(set) var setAsideCount = 0
    private var mainWasSetAside = false
    private var highWater: Int?
    private(set) var highWaterWrites = 0
    private var failHighWater = false
    private(set) var keptAside: [Data] = []
    private var witness: WatchQueueWitness?
    private(set) var witnessWrites = 0
    let keepsWitness: Bool

    /// `witnessed` stands for the watch, which keeps a witness outside the queue's folder (#88).
    init(witnessed: Bool = false) { keepsWitness = witnessed }

    func loadWitness() throws -> WatchQueueWitness? { lock.withLock { witness } }

    func saveWitness(_ value: WatchQueueWitness) throws {
        try lock.withLock {
            try allowWrite()
            witnessWrites += 1
            witness = value
        }
    }

    /// Replaces the witness; nil stands for a queue that never had one.
    func setWitness(_ value: WatchQueueWitness?) { lock.withLock { witness = value } }

    /// Everything in the queue's folder, as a copy of it holds: the witness is not part of it.
    struct Folder {
        fileprivate let data: Data?
        fileprivate let batches: [Int: Data]
        fileprivate let highWater: Int?
    }

    func copyFolder() -> Folder { lock.withLock { Folder(data: data, batches: batches, highWater: highWater) } }

    func restore(_ folder: Folder) {
        lock.withLock { (data, batches, highWater) = (folder.data, folder.batches, folder.highWater) }
    }

    func load() throws -> Data? { lock.withLock { data } }

    func save(_ data: Data) throws {
        try lock.withLock {
            try allowWrite()
            mainWrites += 1
            self.data = data
        }
    }

    func loadBatches() throws -> [Int: Data] { lock.withLock { batches } }

    func saveBatch(_ data: Data, seq: Int) throws {
        try lock.withLock {
            try allowWrite()
            if seq == failingBatch { throw ScriptedFailure() }
            batchWrites += 1
            batches[seq] = data
        }
    }

    func removeBatch(seq: Int) throws {
        try lock.withLock {
            try allowWrite()
            batches[seq] = nil
        }
    }

    func setAsideMain() throws {
        try lock.withLock {
            try allowWrite()
            data = nil
            setAsideCount += 1
            mainWasSetAside = true
        }
    }

    func hasSetAsideMain() throws -> Bool { lock.withLock { mainWasSetAside } }

    func setAsideBatch(seq: Int) throws {
        try lock.withLock {
            try allowWrite()
            batches[seq] = nil
            setAsideCount += 1
        }
    }

    func loadHighWater() throws -> Int? { lock.withLock { highWater } }

    func saveHighWater(_ seq: Int) throws {
        try lock.withLock {
            try allowWrite()
            if failHighWater { throw ScriptedFailure() }
            highWaterWrites += 1
            highWater = seq
        }
    }

    func keepMainAside() throws {
        try lock.withLock {
            try allowWrite()
            if let data { keptAside.append(data) }
        }
    }

    func keepBatchAside(seq: Int) throws {
        try lock.withLock {
            try allowWrite()
            if let batch = batches[seq] { keptAside.append(batch) }
        }
    }

    /// Replaces the high-water mark; nil stands for a queue that never had one.
    func setHighWater(_ value: Int?) { lock.withLock { highWater = value } }

    /// Fails every save of the high-water mark until reset; other writes go through.
    func failHighWaterSaves(_ value: Bool) { lock.withLock { failHighWater = value } }

    /// Replaces a stored batch, as an older build or a damaged file would have left it.
    func setBatch(_ data: Data?, seq: Int) { lock.withLock { batches[seq] = data } }

    /// The stored batch sequences, ascending.
    var storedBatchSeqs: [Int] { lock.withLock { batches.keys.sorted() } }

    /// Replaces the main value as an older build would have written it.
    func setMain(_ data: Data) { lock.withLock { self.data = data } }

    func setFailSaves(_ value: Bool) { lock.withLock { failSaves = value } }

    /// Lets `count` more writes or removals through, then fails every one until reset with nil.
    func failWrites(after count: Int?) { lock.withLock { writesLeft = count } }

    /// Fails every save of batch `seq` until reset with nil; other writes go through.
    func failSaves(ofBatch seq: Int?) { lock.withLock { failingBatch = seq } }

    private func allowWrite() throws {
        if failSaves { throw ScriptedFailure() }
        if let left = writesLeft {
            guard left > 0 else { throw ScriptedFailure() }
            writesLeft = left - 1
        }
    }
}

func watchPoint(_ second: Int, lat: Double = 50.0) -> Point {
    Point(
        timestamp: Date(timeIntervalSince1970: 1_781_604_000 + Double(second)), utcOffsetMinutes: 60,
        latitude: lat + Double(second) * 0.00001, longitude: 10.2, altitude: 180, horizontalAccuracy: 6, speed: 5,
        course: 0, source: .watch)
}

/// A synthetic fix `metres` north of an arbitrary origin, for presence tests.
func northFix(_ metres: Double, accuracy: Double = 10) -> PresenceAnswer.Fix {
    let metresPerDegree = 2 * Double.pi * Contract.earthRadiusMetres / 360
    return PresenceAnswer.Fix(
        latitude: 10 + metres / metresPerDegree, longitude: 20, horizontalAccuracy: accuracy,
        timestamp: Date(timeIntervalSince1970: 1_781_604_000))
}

/// An answer to `id` with a near or far verdict; a near one is proven by current fixes unless `proven` says not.
func presenceAnswer(_ id: UUID, near: Bool, proven: Bool? = nil) -> WatchTrackingPolicy.Event {
    .presenceAnswer(pingID: id, verdict: near ? .near : .far, proven: proven ?? near)
}
