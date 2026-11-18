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

/// In-memory persistence; a test "restarts" the watch by building a new queue on the same value.
final class MemoryPersistence: WatchSyncPersistence, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private var failSaves = false

    func load() throws -> Data? { lock.withLock { data } }

    func save(_ data: Data) throws {
        try lock.withLock {
            if failSaves { throw ScriptedFailure() }
            self.data = data
        }
    }

    func setFailSaves(_ value: Bool) { lock.withLock { failSaves = value } }
}

/// A scripted `PointSink` conformer with the transaction semantics of interface 7: a commit is all
/// or nothing, a repeated `(installID, seq)` writes nothing, and `acked_seq` comes from `AckTracker`.
actor ScriptedPointSink: PointSink {
    struct Key: Hashable {
        var installID: UUID
        var millis: Int
        var source: PointSource
    }

    private(set) var stored: [Key: Point] = [:]
    private(set) var tracker = AckTracker()
    private(set) var commits = 0
    /// Points that arrived again in a batch that was not itself a repeat (a watch that re-batched them).
    private(set) var duplicatePoints = 0
    private var failNext = false

    func failNextCommit() { failNext = true }

    var points: [Point] { stored.values.sorted { $0.timestamp < $1.timestamp } }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        if failNext {
            failNext = false
            throw ScriptedFailure()
        }
        guard case .watch(let batchKey) = origin else { return PointSinkReceipt() }
        if tracker.contains(batchKey) {
            return PointSinkReceipt(ackedSeq: tracker.ackedSeq(installID: batchKey.installID), repeatedBatch: true)
        }
        var nextStored = stored
        var nextTracker = tracker
        var receipt = PointSinkReceipt()
        for point in points {
            let key = Key(installID: batchKey.installID, millis: Int((point.timestamp.timeIntervalSince1970 * 1000).rounded()),
                          source: point.source)
            if nextStored[key] == nil {
                nextStored[key] = point
                receipt.stored += 1
            } else {
                receipt.duplicates += 1
            }
        }
        receipt.ackedSeq = try nextTracker.record(batchKey).ackedSeq
        stored = nextStored
        tracker = nextTracker
        duplicatePoints += receipt.duplicates
        commits += 1
        return receipt
    }

    func ackedSeq(installID: UUID) async throws -> Int { tracker.ackedSeq(installID: installID) }
}

/// Collects the contexts a receiver publishes.
actor PublishedContexts {
    private(set) var all: [PhoneContext] = []
    var last: PhoneContext? { all.last }
    func append(_ context: PhoneContext) { all.append(context) }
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

/// An answer to `id` that puts the phone near (no fixes) or far (fixes 1 km apart).
func presenceAnswer(_ id: UUID, near: Bool) -> WatchTrackingPolicy.Event {
    near
        ? .presenceAnswer(PresenceAnswer(pingID: id, fix: nil), watch: nil)
        : .presenceAnswer(PresenceAnswer(pingID: id, fix: northFix(0)), watch: northFix(1000))
}
