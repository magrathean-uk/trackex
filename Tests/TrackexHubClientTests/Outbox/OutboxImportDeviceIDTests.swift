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

    /// DEC-054, DEC-059, DEC-060 together: one background batch (prepare, then start under the store lock) carries
    /// phone points under the phone install, watch points under their watch install and import points under
    /// `import` with their run token.
    @Test func phoneWatchAndImportPointsKeepTheirIdentitiesInOneBatch() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 2))
        let watchInstall = UUID()
        let watch = outboxTrack(from: 600, count: 2, startMetres: 500).map {
            var point = $0
            point.source = .watch
            return point
        }
        let origin = PointOrigin.watch(WatchBatchKey(installID: watchInstall, seq: 1))
        #expect(try await rig.store.pointSink.commit(watch, origin: origin, endOfStream: true).stored == watch.count)
        let gpx = outboxTrack(from: 1_200, count: 2, startMetres: 1_000).map {
            var point = $0
            point.source = .gpx
            return point
        }
        let sink = rig.store.pointSink.importing(.gpx, title: "a.gpx")
        #expect(try await sink.commit(gpx, origin: .gpx(routeID: "a#0"), endOfStream: true).stored == gpx.count)

        await rig.outbox.flush()
        try await eventually("batch acknowledged") { try await rig.store.pendingPoints().isEmpty }

        let records = try stub.requests.flatMap { try OverlandCodec.decode($0.body) }
        #expect(records.count == 6)
        let tokens = Set(records.filter { $0.point.source == .gpx }.map(\.point.importRun))
        #expect(tokens.count == 1 && tokens.first! != nil, "every import point carries its run's one token")
        for record in records {
            switch record.point.source {
            case .phone:
                #expect(record.deviceID == outboxDeviceID)
                #expect(record.point.importRun == nil)
            case .watch:
                #expect(record.deviceID == watchInstall.uuidString)
                #expect(record.point.importRun == nil)
            default:
                #expect(record.point.source == .gpx)
                #expect(record.deviceID == Contract.importDeviceID)
            }
        }
    }
}
