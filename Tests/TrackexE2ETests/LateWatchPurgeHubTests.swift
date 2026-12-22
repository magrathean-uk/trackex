import Foundation
import Testing
import TrackexCore
@testable import TrackexE2E

@Suite struct LateWatchPurgeHubTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TRACKEX_TEST_HUB_BINARY"] != nil))
    func lateWatchDeliveriesAcrossAnEmptyPurge() async throws {
        let binary = try #require(ProcessInfo.processInfo.environment["TRACKEX_TEST_HUB_BINARY"])
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-gap-\(UUID())")
        defer { try? FileManager.default.removeItem(at: work) }
        let hub = try ScratchHub(binary: URL(fileURLWithPath: binary), directory: work.appendingPathComponent("hub"))
        defer { hub.stop() }
        try hub.start()
        let phone = try Phone(directory: work.appendingPathComponent("phone"))
        _ = try await phone.client.pair(hub.invite(), deviceName: "synthetic")
        let circle = ZoneCircle(centre: Track.coordinate(5), radiusMetres: 20)
        _ = try await phone.coordinator.delete(.area(circle))
        await phone.outbox.flush(trigger: .relaunch)
        try #require(try await phone.outbox.status().queuedOperations == 0)
        for day in [0, 1, 2] {
            let install = UUID()
            // Day zero has a dropped fix. Day one has only the two outside
            // endpoints, so the hub never had an interior key or a run.
            // On day two the first endpoint already carries a derived break.
            // A new edge after that endpoint still needs its own break.
            let indices = [[0, 5, 10], [0, 10], [5, 0, 10]][day]
            for (index, position) in indices.enumerated() {
                let point = Track.point(day: day, index: index, step: 60, source: .watch,
                                        at: Track.coordinate(position))
                let origin = PointOrigin.watch(WatchBatchKey(installID: install, seq: index + 1))
                let receipt = try await phone.store.pointSink.commit([point], origin: origin, endOfStream: true)
                #expect(receipt.droppedByTombstone == (position == 5 ? 1 : 0))
                await phone.outbox.flush(trigger: .relaunch)
                try #require(try await phone.outbox.status().pendingPoints == 0)
            }
            let date = Track.point(day: day, index: 0, step: 20).day
            let points = try await hubDayPoints(phone.client, date)
            try #require(points.count == 2)
            if day == 2 { #expect(points[0].breakBefore) }
            #expect(points[1].breakBefore, "Missing break on synthetic day \(day)")
            let lines = try await hubTrackLines(phone.client, date, level: 0)
            #expect(lines == .complete([]), "Unexpected route across purge on synthetic day \(day)")
        }
        try await checkSimplifiedDetour(phone)
    }

    private func checkSimplifiedDetour(_ phone: Phone) async throws {
        let centre = Track.coordinate(5)
        let bend = Coordinate(latitude: centre.latitude, longitude: centre.longitude + 0.0004)
        let points = [Track.coordinate(0), bend, Track.coordinate(10)].enumerated().map { index, coordinate in
            Track.point(day: 3, index: index, step: 60, source: .watch, at: coordinate)
        }
        let origin = PointOrigin.watch(WatchBatchKey(installID: UUID(), seq: 1))
        _ = try await phone.store.pointSink.commit(points, origin: origin, endOfStream: true)
        await phone.outbox.flush(trigger: .relaunch)
        try #require(try await phone.outbox.status().pendingPoints == 0)
        guard case let .complete(lines) = try await hubTrackLines(phone.client, points[0].day, level: 3) else {
            Issue.record("Hub did not complete the synthetic detour")
            return
        }
        try #require(lines.count == 1)
        #expect(lines[0].coordinates.count == 3)
    }
}
