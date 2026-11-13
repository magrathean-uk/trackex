import Foundation
import TrackexCore
import TrackexHubClient

/// 10,000 points through the real outbox: a lost reply with a hub stop, a hub stop before a request,
/// a restart under a foreign certificate (pin mismatch) and the restore; then the hub must hold exactly
/// 10,000 points and match the phone store day by day.
func uploadScenario(hubBinary: URL, work: URL, fault: String?) async throws {
    let total = 10_000
    let hub = try ScratchHub(binary: hubBinary, directory: work.appendingPathComponent("hub"))
    try hub.start()
    defer { hub.stop() }
    let phone = try Phone(directory: work.appendingPathComponent("phone"))
    _ = try await phone.client.pair(hub.invite(), deviceName: "e2e upload")

    let stored = try await phone.record(Track.points(day: 0, count: total, step: 20))
    try expect(stored == total, "phone store kept \(stored) of \(total) points")

    phone.hub.setHooks(.init(
        beforeIngest: { call, _ in
            if call == 6 { hub.stop(); log("hub stopped before request \(call)") }
        },
        afterIngest: { call, _ in
            if call == 3 {
                hub.stop()
                log("hub stopped after request \(call) reached it; the reply is lost")
                throw HubError.unreachable
            }
        }))

    // Batches 1 and 2 land; batch 3 lands but its reply is lost, so it stays in flight.
    await phone.outbox.flush(trigger: .relaunch)
    try expect(!hub.isRunning, "the first hub stop did not happen (\(phone.hub.ingestCalls) requests)")
    try expectHub(hub, holds: 3000, "after the lost reply")
    try expect(try await phone.outbox.status().pendingPoints == total - 2000, "pending points after the lost reply")

    // Restart 1: batch 3 is resent (the hub keeps one copy), batch 4 lands, the hub stops before batch 5.
    try hub.start()
    await phone.outbox.flush(trigger: .relaunch)
    try expect(phone.hub.errors.last == .unreachable, "batch 5 did not fail unreachable: \(phone.hub.errors)")
    try expectHub(hub, holds: 4000, "after the resend")
    try expect(try await phone.outbox.status().pendingPoints == total - 4000, "pending points after restart 1")

    // Restart 2 under another certificate: the client refuses it before sending anything.
    try hub.startWithForeignCertificate()
    await phone.outbox.flush(trigger: .relaunch)
    try expect(phone.hub.errors.last == .pinMismatch, "foreign certificate gave \(phone.hub.errors) not pinMismatch")
    try expectHub(hub, holds: 4000, "under a pin mismatch")
    try expect(try await phone.outbox.status().pendingPoints == total - 4000, "pending points after the pin mismatch")

    // Restore the paired certificate: everything else lands.
    try hub.restoreCertificate()
    await phone.outbox.flush(trigger: .relaunch)
    let status = try await phone.outbox.status()
    try expect(status.pendingPoints == 0 && status.queuedOperations == 0 && status.quarantinedOperations == 0,
               "outbox not drained: \(status)")
    log("\(phone.hub.ingestCalls) ingest requests, errors \(phone.hub.errors)")

    if fault == "extra-hub-point" {
        try await phone.client.ingest([Track.point(day: 0, index: 0, step: 20, shift: 7)], deviceID: Phone.deviceID)
    }
    try await compareDays(phone: phone, hub: hub, expectedTotal: total)
    print("e2e-upload: hub holds exactly \(total) points; GET /v1/days matches the phone store on every day")
}

private func expectHub(_ hub: ScratchHub, holds expected: Int, _ moment: String) throws {
    let held = try hub.storedPoints()
    try expect(held == expected, "hub holds \(held) points \(moment), expected \(expected)")
}
