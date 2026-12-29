import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// Review round 3 of #143: when the engine writes its state file, and what it does when a write fails.
@MainActor
@Suite struct EngineStateWriteTests {
    /// Covers 900 m to 1100 m north of the track's origin.
    let home = Fix.zone(north: 1000, radius: 100)

    private func stay(north metres: Double) -> Stay {
        let fix = Fix.sample(at: 0, north: metres)
        return Stay(latitude: fix.latitude, longitude: fix.longitude, altitude: nil, horizontalAccuracy: 5,
                    utcOffsetMinutes: 60, arrivedAt: Fix.time(0))
    }

    /// High 1: a build 14 or 15 phone saved a visit arrival 25 m inside a zone under the old defaults key. The first
    /// write of the file waits for the store's first zone list, so the stay never reaches the file, and the old key
    /// is cleared only by that write.
    @Test func theFirstFileWriteWaitsForTheFirstZoneList() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-engine-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "trackex-engine-round3-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = UserDefaultsEngineStateStore(defaults: defaults)
        try legacy.save(EngineSnapshot(bootTime: Fix.bootTime, stay: stay(north: 1025)))
        let url = root.appendingPathComponent("engine-state.json")
        let zones = GatedZones()
        let engine = PhoneTrackingEngine(
            source: ScriptedLocationSource([], holdsOpen: true), sink: RecordingPointSink(), zones: zones,
            diagnostics: RecordingDiagnostics(), state: FileEngineStateStore(url: url, legacy: legacy),
            bootTime: { Fix.bootTime }, now: { Fix.start })
        engine.start(launch: .location)
        await waitUntil(seconds: 0.2) { FileManager.default.fileExists(atPath: url.path) }
        #expect(!FileManager.default.fileExists(atPath: url.path), "nothing is written before a zone list")
        #expect(try legacy.load()?.stay != nil, "the old copy stays until the file holds the state")

        zones.release([home])
        await waitUntil { FileManager.default.fileExists(atPath: url.path) }
        let written = try #require(try FileEngineStateStore(url: url).load())
        #expect(written.stay == nil, "the stay inside the zone is not copied")
        #expect(written.bootTime == Fix.bootTime)
        #expect(try legacy.load() == nil)
        #expect(engine.stay != nil, "the stay stays open in memory")
        engine.stop()
    }

    /// A stay the zones withhold is left out of the file whole: its last sighting does not reach it either.
    @Test func aWithheldStayKeepsNoLastSighting() async throws {
        var seen = stay(north: 1025)
        seen.lastSeenAt = Fix.time(100)
        let idle = IdleEngine(retryBase: .seconds(3600), stay: seen)
        idle.zones.set([home])
        await waitUntil { idle.state.stored?.stay == nil }
        let data = try JSONEncoder().encode(try #require(idle.state.stored))
        let saved = try #require(String(bytes: data, encoding: .utf8))
        #expect(!saved.contains("lastSeenAt"))
        #expect(idle.engine.stay == seen)
    }

    /// High 4, with recording stopped: a saved stay 25 m from the centre of a newly added zone, and the write that
    /// scrubs it fails once. With no further activity the owed write is retried and the stay leaves the file.
    @Test func aFailedScrubIsRetriedWhileIdle() async throws {
        let idle = IdleEngine(retryBase: .milliseconds(20), stay: stay(north: 0))
        let (state, zones) = (idle.state, idle.zones)
        await waitUntil { state.writes >= 1 }
        state.failNext(1)
        zones.set([Fix.zone(north: 25, radius: 100)])
        await waitUntil { state.failures >= 1 }
        #expect(state.stored?.stay != nil, "the failed write left the stay")
        await waitUntil { state.stored?.stay == nil }
        #expect(state.stored?.stay == nil, "retried without any other activity")
        #expect(state.stored?.bootTime == Fix.bootTime)
        withExtendedLifetime(idle.engine) {}
    }

    /// High 4: the same list delivered again after writes work is compared with what was last written, not with
    /// what the engine adopted in memory, so the owed write is made.
    @Test func theSameZoneListAgainWritesWhatAFailedWriteOwed() async throws {
        let idle = IdleEngine(retryBase: .seconds(3600), stay: stay(north: 0))
        let (state, zones) = (idle.state, idle.zones)
        await waitUntil { state.writes >= 1 }
        state.failNext(1)
        let covering = Fix.zone(north: 25, radius: 100)
        zones.set([covering])
        await waitUntil { state.failures >= 1 }
        zones.set([covering])
        await waitUntil { state.stored?.stay == nil }
        #expect(state.stored?.stay == nil)
        withExtendedLifetime(idle.engine) {}
    }

}

/// An engine that never records, with a saved stay and an empty zone list.
@MainActor
struct IdleEngine {
    let state: FlakyEngineState
    let zones = LiveZones()
    let engine: PhoneTrackingEngine

    init(retryBase: Duration, stay: Stay) {
        state = FlakyEngineState(EngineSnapshot(bootTime: Fix.bootTime, stay: stay))
        engine = PhoneTrackingEngine(
            source: ScriptedLocationSource([], holdsOpen: true), sink: RecordingPointSink(), zones: zones,
            diagnostics: RecordingDiagnostics(), state: state, bootTime: { Fix.bootTime }, now: { Fix.start })
        engine.journalWrites.retryBase = retryBase
    }
}

/// A state store whose next writes can be made to fail.
final class FlakyEngineState: EngineStateStoring, @unchecked Sendable {
    struct WriteFailed: Error {}

    private let lock = NSLock()
    private var value: EngineSnapshot?
    private var failing = 0
    private(set) var writes = 0
    private(set) var failures = 0

    init(_ snapshot: EngineSnapshot?) { value = snapshot }

    var stored: EngineSnapshot? { lock.withLock { value } }
    func failNext(_ count: Int) { lock.withLock { failing = count } }
    func load() throws -> EngineSnapshot? { lock.withLock { value } }
    func save(_ snapshot: EngineSnapshot) throws {
        try lock.withLock {
            if failing > 0 {
                failing -= 1
                failures += 1
                throw WriteFailed()
            }
            writes += 1
            value = snapshot
        }
    }
}

/// Waits on the clock, not on a count of yields, for `condition` to hold.
@MainActor
func waitUntil(seconds: Double = 5, _ condition: () throws -> Bool) async rethrows {
    let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
    while try !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
}

/// A zone store that publishes nothing until the test releases a list, as a store whose first read is slow.
final class GatedZones: ZoneStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Zone]?
    private var feeds: [AsyncStream<[Zone]>.Continuation] = []

    func release(_ circles: [ZoneCircle]) {
        let zones = circles.map { Zone(id: UUID(), name: "zone", circle: $0) }
        let current = lock.withLock {
            list = zones
            return feeds
        }
        for feed in current { feed.yield(zones) }
    }

    func zones() async throws -> [Zone] { lock.withLock { list ?? [] } }
    func save(_ zone: Zone) async throws {}
    func remove(id: UUID) async throws {}
    func updates() -> AsyncStream<[Zone]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [Zone].self)
        lock.withLock {
            feeds.append(continuation)
            if let list { continuation.yield(list) }
        }
        return stream
    }
}
