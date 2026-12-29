import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// A managed upload through the concrete client is encoded once, and the bytes sent are the bytes its digest was
/// taken from. Before, the client encoded the points a second time.
@Suite struct ManagedBodyTests {
    enum Change: CaseIterable, Sendable { case retry, members, imports, gaps }

    private static let position = HubRecoveryPosition(identity: "current-hub", generation: 2, revision: 13)

    /// A managed hub that refuses the first two uploads for now and takes the third.
    private static func responder() -> TLSStub.Responder {
        let uploads = Mutex(0)
        return { request in
            var headers = ["Trackex-Recovery-Id": "current-hub", "Trackex-Restore-Generation": "2",
                           "Trackex-History-Revision": "13"]
            if request.path == "/v1/history/status" { return .json(200, "{}", headers: headers) }
            if request.path.hasPrefix("/v1/history/inputs/") {
                return .json(404, #"{"error":{"code":"not_found","message":"unknown operation"}}"#, headers: headers)
            }
            let upload = uploads.withLock { count in count += 1; return count }
            guard upload > 2 else { return .json(503, #"{"error":{"code":"temporary","message":"try again"}}"#) }
            headers["Trackex-History-Revision"] = "14"
            let received = (try? OverlandCodec.decode(request.body).count) ?? 0
            let operation = request.header("Trackex-Operation-Id") ?? "missing"
            return .json(200, """
                {"result":"ok","received":\(received),"receipt_id":"\(operation)","applied_revision":14}
                """, headers: headers)
        }
    }

    /// Three fixes 300 m apart, so that a circle round one covers no other.
    private static func points() -> [Point] {
        outboxTrack(from: 20, count: 3).enumerated().map { index, point in
            var point = point
            point.latitude = outboxNorth(Double(index) * 300)
            return point
        }
    }

    /// Stores what the case uploads and returns the upload's path.
    private func fill(_ store: PhoneStore, for change: Change) async throws -> String {
        let position = Self.position
        let sink = store.pointSink(managedInputPosition: { position })
        var points = Self.points()
        switch change {
        case .retry, .members:
            _ = try await sink.commit(points, origin: .phone, endOfStream: true)
        case .imports:
            for index in points.indices { points[index].source = .gpx }
            _ = try await sink.commit(points, origin: .gpx(routeID: "synthetic"), endOfStream: true)
        case .gaps:
            for index in points.indices { points[index].source = .watch }
            let area = ZoneCircle(centre: points[1].coordinate, radiusMetres: 20)
            let deletion = try await store.deleteLocally(.area(area))
            try await store.markInFlight(deletion.id.rawValue)
            try await store.acknowledgeDelete(deletion.id.rawValue, hubDeleted: 0)
            _ = try await sink.commit(points, origin: .watch(WatchBatchKey(installID: UUID(), seq: 1)), endOfStream: true)
            return "/v1/ingest/watch-gaps"
        }
        return "/v1/ingest/overland"
    }

    @Test(arguments: Change.allCases)
    func eachRunEncodesOnceAndSendsThoseBytes(change: Change) async throws {
        let (client, stub) = try await paired(Self.responder())
        _ = try await client.historyStatus()
        let store = try PhoneStore.inMemory()
        let path = try await fill(store, for: change)
        let outbox = StoreOutbox(store: store, hub: client, deviceID: outboxDeviceID, sleep: RetryRecorder().sleep)

        var bodies: [Data] = []
        var operations: [String] = []
        for run in 1...3 {
            if change == .members, run == 2 {
                try await store.zoneStore.save(Zone(id: UUID(), name: "Synthetic", circle: ZoneCircle(
                    centre: Self.points()[2].coordinate, radiusMetres: 20)))
            }
            let encoded = Mutex<[Data]>([])
            let before = stub.requests.count
            let observe: @Sendable (Data) -> Void = { body in encoded.withLock { $0.append(body) } }
            await PreparedUpload.$onEncode.withValue(observe, operation: { await outbox.flush(trigger: .relaunch) })
            let uploads = stub.requests.dropFirst(before).filter { $0.method == "POST" }
            #expect(uploads.map(\.path) == [path], "run \(run)")
            #expect(encoded.withLock { $0 } == uploads.map(\.body), "run \(run)")
            bodies += uploads.map(\.body)
            operations += uploads.compactMap { $0.header("Trackex-Operation-Id") }
        }

        try #require(bodies.count == 3 && operations.count == 3)
        #expect(bodies[1] == bodies[2] && operations[1] == operations[2])
        if change == .members {
            #expect(bodies[0] != bodies[1] && operations[0] != operations[1])
            #expect(try OverlandCodec.decode(bodies[1]).count == 2)
        } else {
            #expect(bodies[0] == bodies[1] && operations[0] == operations[1])
        }
        #expect(try await store.pendingPoints().isEmpty)
    }

    /// Any other `HubAPI` still takes the points, after the one encode the attempt's digest needs.
    @Test func aGenericClientStillTakesThePoints() async throws {
        let rig = try OutboxRig()
        await rig.hub.setRecovery(.managed(Self.position))
        _ = try await fill(rig.store, for: .retry)
        let encodes = Mutex(0)
        let observe: @Sendable (Data) -> Void = { _ in encodes.withLock { $0 += 1 } }
        await PreparedUpload.$onEncode.withValue(observe, operation: { await rig.outbox.flush() })
        #expect(encodes.withLock { $0 } == 1)
        #expect(await rig.hub.calls == [.ingest(3)])
        #expect(try await rig.store.pendingPoints().isEmpty)
    }
}
