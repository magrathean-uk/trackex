import Foundation
import Synchronization
import TrackexCore
import TrackexHubClient

/// Day deletion with one batch in flight and one queued, an old batch retried after the delete, a late
/// watch batch for the deleted day, and an area deletion while the hub is stopped. The hub must end with
/// no point of the deleted day or inside the circle, and the coordinator must report pending until the
/// hub answered each delete.
func deletionScenario(hubBinary: URL, work: URL, fault: String?) async throws {
    let hub = try ScratchHub(binary: hubBinary, directory: work.appendingPathComponent("hub"))
    try hub.start()
    defer { hub.stop() }
    let phone = try Phone(directory: work.appendingPathComponent("phone"))
    _ = try await phone.client.pair(hub.invite(), deviceName: "e2e deletions")

    // Day 0: 500 points, day 1: 1200, day 2: 800. Batch A = day 0 and the first 500 of day 1,
    // batch B = the other 700 of day 1 and 300 of day 2.
    let days = [Track.points(day: 0, count: 500, step: 30), Track.points(day: 1, count: 1200, step: 30),
                Track.points(day: 2, count: 800, step: 30)]
    let stored = try await phone.record(days.flatMap { $0 })
    try expect(stored == 2500, "phone store kept \(stored) of 2500 points")
    let deletedDay = days[1][0].day
    let circle = ZoneCircle(centre: days[2][400].coordinate, radiusMetres: 300)
    // Taken from the generated tracks before anything is deleted.
    let survivors = expectedSurvivors(days, deletedDay: deletedDay, circle: circle)

    let violations = Violations()
    let gate = Gate()
    phone.hub.setHooks(deletionHooks(phone.coordinator, gate: gate, violations: violations))
    let batchA = try await deleteDayAroundBatches(deletedDay, phone: phone, gate: gate)
    try await deliverLate(batchA, deletedDay: deletedDay, phone: phone, hub: hub)
    try await deleteAreaWhileStopped(circle, phone: phone, hub: hub)
    try expect(phone.hub.deleteReplies == 2, "\(phone.hub.deleteReplies) delete replies, expected 2")
    let broken = violations.all
    try expect(broken.isEmpty, "coordinator reported done early: \(broken)")

    switch fault {
    case "resurrect-day":
        try await phone.client.ingest([Track.point(day: 1, index: 3, step: 30, shift: 9)], deviceID: "e2e-fault")
    case "resurrect-area":
        try await phone.client.ingest([Track.point(day: 0, index: 3, step: 30, shift: 9, at: circle.centre)],
                                      deviceID: "e2e-fault")
    case "lose-survivor":
        // One point outside both deletions leaves both stores, through the real deletion path.
        _ = try await phone.coordinator.delete(.area(ZoneCircle(centre: days[2][700].coordinate, radiusMetres: 10)))
        await phone.outbox.flush(trigger: .relaunch)
    default:
        break
    }
    try await expectDayGone(deletedDay, phone: phone, hub: hub)
    try await expectAreaGone(circle, phone: phone, hub: hub)
    try expectSurvivors(survivors, phone: phone, hub: hub)
    try await compareDays(phone: phone, hub: hub, expectedTotal: survivors.values.reduce(0) { $0 + $1.count })
    print("e2e-upload --deletions: no point of the deleted day or circle on the hub, every other point kept; "
        + "pending until the hub answered")
}

/// The keys (milliseconds) each day must still hold: every generated point outside the deleted day and circle.
private func expectedSurvivors(_ tracks: [[Point]], deletedDay: LocalDay, circle: ZoneCircle) -> [String: Set<Int64>] {
    var survivors: [String: Set<Int64>] = [:]
    for point in tracks.joined() where point.day != deletedDay && !Plane.inside(point.coordinate, circle) {
        survivors[point.day.description, default: []]
            .insert(Int64((point.timestamp.timeIntervalSince1970 * 1000).rounded()))
    }
    return survivors
}

/// Both stores must hold exactly the expected keys, day by day: agreeing with each other is not enough.
private func expectSurvivors(_ expected: [String: Set<Int64>], phone: Phone, hub: ScratchHub) throws {
    let stores = [("hub database", hub.database, "SELECT day, ts_ms FROM points"),
                  ("phone store", phone.database, "SELECT day, t_ms FROM point")]
    for (name, database, query) in stores {
        var held: [String: [Int64]] = [:]
        for row in try sqlite(database, query) {
            guard row.count == 2, let key = Int64(row[1]) else { throw E2EFailure("\(name): unreadable point row") }
            held[row[0], default: []].append(key)
        }
        for day in Set(expected.keys).union(held.keys).sorted() {
            let want = expected[day] ?? []
            let have = held[day] ?? []
            let missing = want.subtracting(have).count
            try expect(have.count == want.count && missing == 0,
                       "\(name) day \(day): \(have.count) points, expected \(want.count) (\(missing) missing)")
        }
    }
}

/// Holds the first ingest at `gate`; every delete request must find its deletion still pending, before
/// and just after the hub answers it.
private func deletionHooks(_ coordinator: OutboxDeletionCoordinator, gate: Gate, violations: Violations)
    -> ScriptedHub.Hooks {
    let pendingCheck: @Sendable (String) -> ScriptedHub.DeleteHook = { moment in
        { target in
            let pending = try await coordinator.pending().map(\.target)
            if !pending.contains(target) {
                violations.add("\(target) not pending \(moment) the hub answered")
            }
        }
    }
    return .init(beforeIngest: { call, _ in if call == 1 { await gate.wait() } },
                 beforeDelete: pendingCheck("before"), afterDelete: pendingCheck("just after"))
}

/// Deletes the day while batch A is held in flight and batch B is queued; returns batch A's points.
private func deleteDayAroundBatches(_ deletedDay: LocalDay, phone: Phone, gate: Gate) async throws -> [Point] {
    let coordinator = phone.coordinator
    let flushA = Task { await phone.outbox.flush(trigger: .relaunch) }
    try await gate.untilReached(seconds: 10)
    guard let batchB = try await phone.store.formBatch() else { throw E2EFailure("no second batch formed") }
    let operations = try await phone.store.operations()
    try expect(operations.map(\.state) == [.inFlight, .queued], "outbox before the delete: \(operations)")
    try expect(try await phone.store.batchPoints(batchB.id).contains { $0.day == deletedDay },
               "queued batch B holds no point of the day to delete")

    let ticket = try await coordinator.delete(.day(deletedDay))
    let states = collect(coordinator.updates(for: ticket.id))
    try expect(try await coordinator.state(of: ticket.id) == .pending(localDeleted: ticket.localDeleted),
               "day deletion not pending after the local delete")
    try expect(try await phone.store.batchPoints(batchB.id).allSatisfy { $0.day != deletedDay },
               "queued batch B still holds points of the deleted day")

    gate.open()
    await flushA.value
    let batchA = phone.hub.payloads[0]
    let inFlightOfDay = batchA.filter { $0.day == deletedDay }.count
    try expect(inFlightOfDay == 500, "batch A carried \(inFlightOfDay) points of the deleted day, expected 500")
    let state = try await coordinator.state(of: ticket.id)
    try expect(state == .confirmed(localDeleted: ticket.localDeleted, hubDeleted: inFlightOfDay),
               "day deletion ended \(state), expected confirmed with \(inFlightOfDay) hub deletions")
    try expectPendingUntilConfirmed(await states.value, "day deletion")
    return batchA
}

/// An old batch retried after the delete (the hub drops the deleted keys) and a late watch batch for the
/// deleted day (the phone drops it against the tombstone).
private func deliverLate(_ batchA: [Point], deletedDay: LocalDay, phone: Phone, hub: ScratchHub) async throws {
    try await phone.client.ingest(batchA, deviceID: Phone.deviceID)
    let late = Track.points(day: 1, count: 300, step: 30, shift: 15, source: .watch)
    let receipt = try await phone.store.pointSink.commit(
        late, origin: .watch(WatchBatchKey(installID: UUID(), seq: 1)), endOfStream: true)
    try expect(receipt.droppedByTombstone == late.count && receipt.stored == 0,
               "late watch batch: \(receipt.stored) stored, \(receipt.droppedByTombstone) dropped by the tombstone")
    await phone.outbox.flush(trigger: .relaunch)
    try await expectDayGone(deletedDay, phone: phone, hub: hub)
}

/// Area deletion while the hub is stopped: pending until the hub is back and answers.
private func deleteAreaWhileStopped(_ circle: ZoneCircle, phone: Phone, hub: ScratchHub) async throws {
    let coordinator = phone.coordinator
    hub.stop()
    let ticket = try await coordinator.delete(.area(circle))
    let states = collect(coordinator.updates(for: ticket.id))
    await phone.outbox.flush(trigger: .relaunch)
    try expect(phone.hub.errors.last == .unreachable, "a delete with the hub stopped gave \(phone.hub.errors)")
    try expect(try await coordinator.state(of: ticket.id) == .pending(localDeleted: ticket.localDeleted),
               "area deletion not pending while the hub is stopped")
    try expect(try await phone.outbox.status().pendingDeletions == 1, "pending deletions while the hub is stopped")
    try hub.start()
    await phone.outbox.flush(trigger: .relaunch)
    let state = try await coordinator.state(of: ticket.id)
    guard case .confirmed = state else { throw E2EFailure("area deletion ended \(state)") }
    try expectPendingUntilConfirmed(await states.value, "area deletion")
}

/// Messages recorded from hooks on other tasks.
final class Violations: Sendable {
    private let items = Mutex<[String]>([])
    func add(_ message: String) { items.withLock { $0.append(message) } }
    var all: [String] { items.withLock { $0 } }
}

private func collect(_ stream: AsyncStream<DeletionState>) -> Task<[DeletionState], Never> {
    Task {
        var states: [DeletionState] = []
        for await state in stream { states.append(state) }
        return states
    }
}

private func expectPendingUntilConfirmed(_ states: [DeletionState], _ name: String) throws {
    guard case .confirmed = states.last else { throw E2EFailure("\(name) updates did not end confirmed: \(states)") }
    for state in states.dropLast() {
        guard case .pending = state else { throw E2EFailure("\(name) updates reported \(state) before confirming") }
    }
    try expect(states.count >= 2, "\(name) updates never reported pending: \(states)")
}

private func expectDayGone(_ day: LocalDay, phone: Phone, hub: ScratchHub) async throws {
    let rows = try sqlite(hub.database, "SELECT COUNT(*) FROM points WHERE day = '\(day)'")
    try expect(rows.first?.first == "0", "hub database holds \(rows.first?.first ?? "?") points of deleted day \(day)")
    let served = try await hubDayPoints(phone.client, day)
    try expect(served.isEmpty, "GET /v1/days/\(day) serves \(served.count) points of the deleted day")
    try expect(try await hubDayCounts(phone.client)[day.description] == nil, "GET /v1/days still lists \(day)")
    try expect(try countsByDay(phone.database, table: "point")[day.description] == nil,
               "phone store holds points of deleted day \(day)")
}

private func expectAreaGone(_ circle: ZoneCircle, phone: Phone, hub: ScratchHub) async throws {
    let rows = try sqlite(hub.database, "SELECT lat, lon FROM points")
    let inside = rows.filter { row in
        guard row.count == 2, let lat = Double(row[0]), let lon = Double(row[1]) else { return true }
        return Plane.inside(Coordinate(latitude: lat, longitude: lon), circle)
    }
    try expect(inside.isEmpty, "hub database holds \(inside.count) points inside the deleted circle")
    for day in try await hubDayCounts(phone.client).keys.sorted() {
        guard let local = LocalDay(day) else { continue }
        let served = try await hubDayPoints(phone.client, local).filter { Plane.inside($0.coordinate, circle) }
        try expect(served.isEmpty, "GET /v1/days/\(day) serves \(served.count) points inside the deleted circle")
    }
    let phoneRows = try sqlite(phone.database, "SELECT lat, lon FROM point")
    let phoneInside = phoneRows.filter { row in
        guard row.count == 2, let lat = Double(row[0]), let lon = Double(row[1]) else { return true }
        return Plane.inside(Coordinate(latitude: lat, longitude: lon), circle)
    }
    try expect(phoneInside.isEmpty, "phone store holds \(phoneInside.count) points inside the deleted circle")
}
