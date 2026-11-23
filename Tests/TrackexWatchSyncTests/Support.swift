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
