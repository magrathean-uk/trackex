import Foundation
import TrackexCore
import TrackexHubClient

/// 10,000 points through the real outbox: a lost reply with a hub stop, a hub stop before a request,
/// a start refused because the certificate is away, a restart under a new certificate (pin mismatch) and the
/// restore after each; then the hub must hold exactly 10,000 points and match the phone store day by day.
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
            if call == 6 || call == 8 { hub.stop(); log("hub stopped before request \(call)") }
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

    try await certificateSteps(phone: phone, hub: hub, total: total)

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

/// The hub without its certificate, with it back, and under a new one. Starts with 4,000 points on the hub and
/// ends with 5,000, the hub running under the new certificate.
private func certificateSteps(phone: Phone, hub: ScratchHub, total: Int) async throws {
    // Without its certificate the hub refuses to start, because the phone trusts only that one.
    try hub.takeCertificateAway()
    try hub.expectStartRefusedWithoutCertificate()
    log("hub refused to start without its certificate")

    // Restart 2 with the certificate back: the phone gets through without pairing again (batch 5 lands), and the
    // hub stops before batch 6.
    try hub.restoreCertificate()
    await phone.outbox.flush(trigger: .relaunch)
    try expect(phone.hub.errors.last == .unreachable, "batch 6 did not fail unreachable: \(phone.hub.errors)")
    try expectHub(hub, holds: 5000, "with the certificate back")
    try expect(try await phone.outbox.status().pendingPoints == total - 5000, "pending points after restart 2")

    // Restart 3 under a new certificate: the client refuses it before sending anything.
    try hub.takeCertificateAway()
    try hub.startWithNewIdentity()
    await phone.outbox.flush(trigger: .relaunch)
    try expect(phone.hub.errors.last == .pinMismatch, "a new certificate gave \(phone.hub.errors) not pinMismatch")
    try expectHub(hub, holds: 5000, "under a pin mismatch")
    try expect(try await phone.outbox.status().pendingPoints == total - 5000, "pending points after the pin mismatch")
}

private func expectHub(_ hub: ScratchHub, holds expected: Int, _ moment: String) throws {
    let held = try hub.storedPoints()
    try expect(held == expected, "hub holds \(held) points \(moment), expected \(expected)")
}
