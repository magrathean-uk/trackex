import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// The last sighting of an open stay survives a relaunch, so a delayed departure stays stale (#187). The stay
/// opens at 10 s and is seen again at 100 s; the zone covers 150 m to 250 m north.
@MainActor
@Suite struct StayRelaunchTests {
    private let zone = Fix.zone(north: 200, radius: 50)

    /// Runs one launch over `events` with the state in a real file; returns what it sent.
    private func launch(_ events: [LocationEvent], url: URL) async -> [Point] {
        let sink = RecordingPointSink(zones: [zone])
        let engine = PhoneTrackingEngine(
            source: ScriptedLocationSource(events), sink: sink, zones: ScriptedZones([zone]),
            diagnostics: RecordingDiagnostics(), state: FileEngineStateStore(url: url),
            bootTime: { Fix.bootTime }, now: { Fix.start })
        engine.start(launch: .location)
        await engine.finished()
        return sink.points
    }

    @Test func delayedDeparturesAfterARelaunchAreIgnoredAndANewerOneCloses() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-stay-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("engine-state.json")
        _ = await launch([.visit(.arrived, Fix.sample(at: 10, north: 0)), Fix.event(at: 100, north: 0)], url: url)
        let saved = try #require(try FileEngineStateStore(url: url).load()?.stay)
        #expect(saved.lastSeenAt == Fix.time(100))

        // Older than and equal to the sighting: an away fix, a zone transition and a visit departure.
        let delayed = [60.0, 100.0].flatMap { seconds in
            [Fix.event(at: seconds, north: 140), Fix.event(at: seconds, north: 200),
             .visit(.left, Fix.sample(at: seconds, north: 0))]
        }
        #expect(await launch(delayed, url: url).isEmpty)
        #expect(try FileEngineStateStore(url: url).load()?.stay == saved)

        let points = await launch([Fix.event(at: 130, north: 140)], url: url)
        #expect(points.map(\.event) == [.left, nil])
        let departure = try #require(points.first)
        #expect(departure.timestamp >= Fix.time(100) && departure.timestamp < Fix.time(130))
        #expect(try FileEngineStateStore(url: url).load()?.stay == nil)
    }

    /// The first sighting and a newer one change the stay, which the engine saves; an equal or older one does not.
    @Test func onlyANewerSightingChangesTheStay() throws {
        var pipeline = TrackingPipeline()
        _ = pipeline.handle(.visit(.arrived, Fix.sample(at: 10, north: 0)), now: Fix.time(10))
        for (seconds, seen, changes) in [(100.0, 100.0, true), (100, 100, false), (60, 100, false), (110, 110, true)] {
            let before = pipeline.stay
            _ = pipeline.handle(Fix.event(at: seconds, north: 0), now: Fix.time(111))
            #expect(pipeline.stay?.lastSeenAt == Fix.time(seen))
            #expect((pipeline.stay != before) == changes)
        }
    }
}
