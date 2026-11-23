import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient

/// DEC-054: one outbox batch carries each point under `Contract.uploadDeviceID(for:install:)`.
extension OutboxBackgroundUploadTests {
    @Test func aBatchMixingPhoneAndHealthPointsCarriesPerPointDeviceIDs() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 3))
        let health = outboxTrack(from: 600, count: 3, startMetres: 500).map {
            var point = $0
            point.source = .health
            return point
        }
        let receipt = try await rig.store.pointSink.commit(health, origin: .health(routeID: "route-1"), endOfStream: true)
        #expect(receipt.stored == health.count)

        await rig.outbox.flush()
        try await eventually("batch acknowledged") { try await rig.store.pendingPoints().isEmpty }

        let records = try stub.requests.flatMap { try OverlandCodec.decode($0.body) }
        #expect(records.count == 6)
        #expect(records.filter { $0.point.source == .phone }.allSatisfy { $0.deviceID == outboxDeviceID })
        #expect(records.filter { $0.point.source == .health }.allSatisfy { $0.deviceID == Contract.importDeviceID })
        #expect(records.filter { $0.point.source == .health }.count == 3)
    }

    /// DEC-059: watch points go out under the watch install that sent their batch, through the background upload.
    @Test func watchPointsGoOutUnderTheirWatchInstall() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 2))
        let watchInstall = UUID()
        let watch = outboxTrack(from: 600, count: 3, startMetres: 500).map {
            var point = $0
            point.source = .watch
            return point
        }
        let origin = PointOrigin.watch(WatchBatchKey(installID: watchInstall, seq: 1))
        #expect(try await rig.store.pointSink.commit(watch, origin: origin, endOfStream: true).stored == watch.count)

        await rig.outbox.flush()
        try await eventually("batch acknowledged") { try await rig.store.pendingPoints().isEmpty }

        let records = try stub.requests.flatMap { try OverlandCodec.decode($0.body) }
        #expect(records.filter { $0.point.source == .phone }.allSatisfy { $0.deviceID == outboxDeviceID })
        #expect(records.filter { $0.point.source == .watch }.map(\.deviceID) == Array(repeating: watchInstall.uuidString, count: 3))
    }
}
