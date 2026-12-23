import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// The UTC offset, and with it the local day, of an imported route: the workout's time zone, else what was recorded
/// near it, else the zone the phone is in now, which the preview then says.
@Suite struct HealthRouteOffsetTests {
    /// 2026-03-02T01:00:00Z: 20:00 the evening before in New York.
    private let evening = Date(timeIntervalSince1970: march1 + 13 * 3600)

    private func recorded(_ time: Date, offset: Int, source: PointSource = .phone) -> Point {
        Point(timestamp: time, utcOffsetMinutes: offset, latitude: 10, longitude: -30, altitude: nil, horizontalAccuracy: 5,
              speed: 1, course: 0, source: source)
    }

    private func importer(_ health: FakeHealth, _ store: PhoneStore) -> HealthRouteImporter {
        HealthRouteImporter(source: health, state: store, sink: store.pointSink, utcOffsetMinutes: { _ in 0 })
    }

    @Test func aWorkoutsTimeZoneDecidesItsDay() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        let id = UUID()
        health.save(id, healthRoute(start: evening))
        health.setTimeZone(try #require(TimeZone(identifier: "America/New_York")), of: id)
        // A point recorded here, at another offset, does not come before the workout's own zone.
        _ = try await store.pointSink.commit([recorded(evening, offset: 60)], origin: .phone, endOfStream: true)
        let preview = try await importer(health, store).preview(with: store.pointSink).preview
        #expect(preview.firstDay == LocalDay("2026-03-01") && preview.lastDay == LocalDay("2026-03-01"))
        #expect(preview.assumedZone == 0 && preview.zoneNote == nil)
        _ = try await importer(health, store).run()
        let points = try await store.pendingPoints().filter { $0.source == .health }
        #expect(points.count == 6 && points.allSatisfy { $0.utcOffsetMinutes == -300 && $0.day == LocalDay("2026-03-01") })
    }

    @Test func withoutAZoneTheNearestRecordingDecides() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute(start: evening))
        let near = [recorded(evening.addingTimeInterval(-5 * 3600), offset: 120), recorded(evening.addingTimeInterval(3600), offset: -300)]
        _ = try await store.pointSink.commit(near, origin: .phone, endOfStream: true)
        #expect(try await importer(health, store).preview(with: store.pointSink).preview.assumedZone == 0)
        _ = try await importer(health, store).run()
        let points = try await store.pendingPoints().filter { $0.source == .health }
        #expect(points.count == 6 && points.allSatisfy { $0.utcOffsetMinutes == -300 })
    }

    @Test func thePresentZoneIsAssumedAndSaid() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute(start: evening))
        // Too long ago to say where the workout was, and an import that only ever took someone's present zone.
        _ = try await store.pointSink.commit(
            [recorded(evening.addingTimeInterval(-7 * 3600), offset: -300)], origin: .phone, endOfStream: true)
        _ = try await store.pointSink.commit(
            [recorded(evening.addingTimeInterval(1800), offset: 600, source: .gpx)], origin: .gpx(routeID: "f#0"), endOfStream: true)
        let preview = try await importer(health, store).preview(with: store.pointSink).preview
        #expect(preview.assumedZone == 1)
        #expect(preview.zoneNote?.hasPrefix("1 route has no time zone of its own") == true)
        #expect(preview.firstDay == LocalDay("2026-03-02"))
    }
}
