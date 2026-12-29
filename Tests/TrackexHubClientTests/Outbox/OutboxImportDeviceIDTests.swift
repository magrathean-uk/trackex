import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexHubClient
@testable import TrackexStore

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

        #expect(stub.requests.count == 1)
        let records = try stub.requests.flatMap { try OverlandCodec.decode($0.body) }
        var expected = outboxTrack(from: 0, count: 3).map { SentRecord($0, outboxDeviceID) }
        expected += health.map { SentRecord($0, Contract.importDeviceID) }
        #expect(records.map { SentRecord($0) } == expected)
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

        #expect(stub.requests.count == 1)
        let records = try stub.requests.flatMap { try OverlandCodec.decode($0.body) }
        var expected = outboxTrack(from: 0, count: 2).map { SentRecord($0, outboxDeviceID) }
        expected += watch.map { SentRecord($0, watchInstall.uuidString) }
        #expect(records.map { SentRecord($0) } == expected)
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

        // The expected token is the stored run's: `pendingPoints()` is a drawing read and carries none.
        let token = try await storedRunToken(rig, title: "a.gpx")

        await rig.outbox.flush()
        try await eventually("batch acknowledged") { try await rig.store.pendingPoints().isEmpty }

        #expect(stub.requests.count == 1)
        let records = try stub.requests.flatMap { try OverlandCodec.decode($0.body) }
        var expected = outboxTrack(from: 0, count: 2).map { SentRecord($0, outboxDeviceID) }
        expected += watch.map { SentRecord($0, watchInstall.uuidString) }
        expected += gpx.map { SentRecord($0, Contract.importDeviceID, run: token) }
        #expect(records.map { SentRecord($0) } == expected)
    }

    /// An import point stored under no run (no `import_id`) goes out under `import` with no token, and takes none
    /// from a run in the same batch.
    @Test func anImportPointWithoutARunGoesOutWithoutAToken() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        let legacy = outboxTrack(from: 0, count: 2).map {
            var point = $0
            point.source = .gpx
            return point
        }
        let plain = rig.store.pointSink
        #expect(try await plain.commit(legacy, origin: .gpx(routeID: "old#0"), endOfStream: true).stored == legacy.count)
        let health = outboxTrack(from: 600, count: 2, startMetres: 500).map {
            var point = $0
            point.source = .health
            return point
        }
        let sink = rig.store.pointSink.importing(.health, title: "Health")
        #expect(try await sink.commit(health, origin: .health(routeID: "route-1"), endOfStream: true).stored == health.count)
        let token = try await storedRunToken(rig, title: "Health")

        await rig.outbox.flush()
        try await eventually("batch acknowledged") { try await rig.store.pendingPoints().isEmpty }

        #expect(stub.requests.count == 1)
        let records = try stub.requests.flatMap { try OverlandCodec.decode($0.body) }
        var expected = legacy.map { SentRecord($0, Contract.importDeviceID) }
        expected += health.map { SentRecord($0, Contract.importDeviceID, run: token) }
        #expect(records.map { SentRecord($0) } == expected)
    }

    /// The token of the one stored import run titled `title`, read from its row and not from any point read.
    private func storedRunToken(_ rig: UploadRig, title: String) async throws -> String {
        let tokens = try await rig.store.writer.read { db in
            try String.fetchAll(db, sql: "SELECT token FROM import_run WHERE title = ?", arguments: [title])
        }
        #expect(tokens.count == 1)
        return try #require(tokens.first)
    }
}

/// What identifies one uploaded record: its source, time, device ID and import run token.
private struct SentRecord: Equatable {
    let source: PointSource
    let milliseconds: Int64
    let deviceID: String
    let run: String?

    init(_ point: Point, _ deviceID: String, run: String? = nil) {
        source = point.source
        milliseconds = point.timestamp.epochMilliseconds
        self.deviceID = deviceID
        self.run = run
    }

    init(_ record: OverlandRecord) {
        self.init(record.point, record.deviceID, run: record.point.importRun)
    }
}
