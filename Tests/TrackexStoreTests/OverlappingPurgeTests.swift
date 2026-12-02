import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

@Suite struct OverlappingPurgeTests {
    private func exercise(refuseFirst: Bool, refuseBeforePlanning: Bool = false) async throws {
        let store = try PhoneStore.inMemory()
        let first = makePoint(0)
        var held = makePoint(10, metresNorth: 50)
        held.longitude += 40 / (Contract.earthRadiusMetres * cos(held.latitude * .pi / 180) * .pi / 180)
        let successor = makePoint(20, metresNorth: 100)
        let legitimate = makePoint(30, metresNorth: 1000)
        let area = ZoneCircle(centre: Coordinate(
            latitude: (held.latitude + successor.latitude) / 2,
            longitude: (held.longitude + successor.longitude) / 2), radiusMetres: 10)
        _ = try await store.pointSink.commit([first, successor], origin: .phone, endOfStream: true)
        let synced = try #require(try await store.formBatch())
        try await store.markInFlight(synced.id)
        try await store.acknowledgeBatch(synced.id)
        _ = try await store.pointSink.commit([held, legitimate], origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        try await store.quarantine(batch.id, errorCode: "invalid_body")
        let a = try await store.deleteLocally(.area(area))
        if refuseBeforePlanning {
            try await store.markInFlight(a.id.rawValue)
            try await store.quarantine(a.id.rawValue, errorCode: "invalid_radius")
        }
        let b = try await store.deleteLocally(.area(area))
        if !refuseBeforePlanning {
            try await store.markInFlight(a.id.rawValue)
            if refuseFirst {
                try await store.quarantine(a.id.rawValue, errorCode: "invalid_radius")
            } else {
                try await store.acknowledgeDelete(a.id.rawValue, hubDeleted: 0)
            }
        }
        try await store.markInFlight(b.id.rawValue)
        if refuseFirst {
            try await store.acknowledgeDelete(b.id.rawValue, hubDeleted: 0)
        } else {
            try await store.quarantine(b.id.rawValue, errorCode: "invalid_radius")
        }
        #expect(try await store.requeueQuarantined() == 1)
        let queued = try #require(try await store.operations().first { $0.kind == .batch && $0.state == .queued })
        let sent = try await store.batchPoints(queued.id)
        #expect(sent.map(\.timestamp) == [legitimate.timestamp])
        #expect(try await store.outboxStatus().quarantineReasons.contains(PhoneStore.deletedAreaCode))
        let holds = try await store.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM area_delete_hold") ?? 0
        }
        #expect(holds == 2)
    }

    @Test func firstRefusedAfterSecondPlanned() async throws { try await exercise(refuseFirst: true) }
    @Test func secondRefusedAfterFirstAccepted() async throws { try await exercise(refuseFirst: false) }
    @Test func firstRefusedBeforeSecondPlanned() async throws {
        try await exercise(refuseFirst: true, refuseBeforePlanning: true)
    }

    @Test(arguments: [false, true]) func areaKeepsAnEarlierErasedDetourCovered(refuseBeforePlanning: Bool) async throws {
        let store = try PhoneStore.inMemory()
        let held = makePoint(10, metresNorth: 40)
        var detour = makePoint(20, metresNorth: 60)
        let metresPerLongitudeDegree = Contract.earthRadiusMetres * .pi / 180 * cos(detour.latitude * .pi / 180)
        detour.longitude += 60 / metresPerLongitudeDegree
        let successor = makePoint(30, metresNorth: 80)
        let legitimate = makePoint(40, metresNorth: 1000)
        let aArea = ZoneCircle(centre: detour.coordinate, radiusMetres: 15)
        let bArea = ZoneCircle(centre: .init(latitude: detour.latitude, longitude: detour.longitude + 6 / metresPerLongitudeDegree),
                               radiusMetres: 20)
        #expect(!PhoneStore.entersCircle(from: held.coordinate, to: successor.coordinate, circle: bArea))
        _ = try await store.pointSink.commit([detour, successor], origin: .phone, endOfStream: true)
        let sent = try #require(try await store.formBatch())
        try await store.markInFlight(sent.id)
        try await store.acknowledgeBatch(sent.id)
        _ = try await store.pointSink.commit([held, legitimate], origin: .phone, endOfStream: true)
        let pending = try #require(try await store.formBatch())
        try await store.quarantine(pending.id, errorCode: "invalid_body")
        let a = try await store.deleteLocally(.area(aArea))
        #expect(a.localDeleted == 1)
        try await store.markInFlight(a.id.rawValue)
        if refuseBeforePlanning { try await store.quarantine(a.id.rawValue, errorCode: "invalid_radius") }
        let b = try await store.deleteLocally(.area(bArea))
        #expect(b.localDeleted == 0)
        let gapEvidence = try await store.writer.read { db in
            try Int64.fetchAll(db, sql: "SELECT operation_id FROM area_delete_hold WHERE removed_gap = 1")
        }
        #expect(gapEvidence == [a.id.rawValue])
        if !refuseBeforePlanning { try await store.quarantine(a.id.rawValue, errorCode: "invalid_radius") }
        try await store.markInFlight(b.id.rawValue)
        try await store.acknowledgeDelete(b.id.rawValue, hubDeleted: 1)
        #expect(try await store.requeueQuarantined() == 1)
        let ready = try #require(try await store.operations().first { $0.kind == .batch && $0.state == .queued })
        #expect(try await store.batchPoints(ready.id).map(\.timestamp) == [legitimate.timestamp])
    }

    @Test func migratesOldHoldAndKeepsItEffective() throws {
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: "0022-watch-point-identity")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO point (t_ms, utc_offset_min, day, lat, lon, horizontal_accuracy, speed, course,
                                   source, synthetic, break_before, keep)
                VALUES (1, 0, '2026-01-01', 0, 0, 1, 0, 0, 'phone', 0, 0, 1);
                INSERT INTO outbox_operation (id, kind, state, created_ms) VALUES (1, 'delete', 'acknowledged', 1);
                INSERT INTO pending_upload (point_id, held_by) VALUES (1, 1);
                """)
        }
        try Schema.migrator.migrate(queue)
        try queue.read { db in
            let holds = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM area_delete_hold WHERE point_id = 1 AND operation_id = 1")
            let eligible = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_upload WHERE \(PhoneStore.notHeld)")
            #expect(holds == 1)
            #expect(eligible == 0)
        }
    }
}
