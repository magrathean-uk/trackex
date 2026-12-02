import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexHubClient

private let pairReply = """
{"device_id":"0b8f7d52-6a3c-4e19-b7d4-2c5e8f1a9b30","token":"trkx_fixturetokenNOTREAL_000000000000000",\
"expires_at":"2026-07-16T10:00:00Z"}
"""

/// A paired client in front of a stub that answers every non-pairing request with `responder`.
private func paired(secure: InMemorySecureItemStore = InMemorySecureItemStore(),
                    _ responder: @escaping TLSStub.Responder) async throws -> (HubClient, TLSStub) {
    let certificate = try StubCertificate.hub.get()
    let stub = try await TLSStub(certificate: certificate) { request in
        request.path == "/v1/pair" ? .json(200, pairReply) : responder(request)
    }
    let client = HubClient(secureStore: secure, requestTimeout: 5)
    let invitation = HubInvitation(hubURL: stub.url, tlsPin: certificate.pin, code: "Q2hhbmdlTWVJbkFUZXN0MDE",
                                   expiresAt: Date(timeIntervalSinceNow: 600))
    _ = try await client.pair(invitation, deviceName: "G iPhone")
    return (client, stub)
}

private let june14 = LocalDay(year: 2026, month: 6, day: 14)!

@Suite("HubClient typed requests for interfaces 2, 4 and 5")
struct HubClientRequestTests {
    @Test func ingestSendsAnOverlandBatchAndReturnsOnlyOnExactOK() async throws {
        let (client, stub) = try await paired { _ in .file(200, fixture("hub/valid/ingest-ok--reply.json")) }
        let points = [samplePoint(), samplePoint(source: .watch)]
        try await client.ingest(points, deviceID: "install-1")
        let request = try #require(stub.requests.last)
        #expect(request.method == "POST")
        #expect(request.path == "/v1/ingest/overland")
        #expect(request.header("Content-Type") == "application/json")
        let records = try OverlandCodec.decode(request.body)
        #expect(records.map(\.point) == points)
        #expect(Set(records.map(\.deviceID)) == ["install-1"])
    }

    @Test func ingestSendsImportedPointsUnderImportAndLivePointsUnderTheInstall() async throws {
        let (client, stub) = try await paired { _ in .file(200, fixture("hub/valid/ingest-ok--reply.json")) }
        let points = PointSource.allCases.map { samplePoint(source: $0) }
        try await client.ingest(points, deviceID: "install-1")
        let records = try OverlandCodec.decode(try #require(stub.requests.last).body)
        #expect(records.map(\.point) == points)
        let ids = Dictionary(uniqueKeysWithValues: records.map { ($0.point.source, $0.deviceID) })
        #expect(ids == [.phone: "install-1", .watch: "install-1", .overland: "install-1",
                        .health: "import", .gpx: "import", .timeline: "import"])
    }

    /// DEC-059: a watch point goes out under the watch install it came from.
    @Test func ingestSendsWatchPointsUnderTheirWatchInstall() async throws {
        let (client, stub) = try await paired { _ in .file(200, fixture("hub/valid/ingest-ok--reply.json")) }
        var watch = samplePoint(source: .watch)
        watch.uploadDeviceID = "watch-1"
        let points = [samplePoint(), watch, samplePoint(source: .health)]
        try await client.ingest(points, identity: UploadIdentity(install: "install-1"))
        let records = try OverlandCodec.decode(try #require(stub.requests.last).body)
        #expect(records.map(\.deviceID) == ["install-1", "watch-1", "import"])
    }

    @Test func foregroundSplitPreservesEqualTimeWatchInstallsAndLegacyFallback() async throws {
        let (client, stub) = try await paired { request in
            let count = (try? OverlandCodec.decode(request.body).count) ?? 0
            return count == 3
                ? .json(422, #"{"error":{"code":"invalid_feature","message":"split"}}"#)
                : .json(200, #"{"result":"ok"}"#)
        }
        let store = try PhoneStore.inMemory()
        let watch = samplePoint(source: .watch)
        let installs = [UUID(), UUID()]
        // A Watch point stored without a Watch origin models a legacy row with null watch_install.
        #expect(try await store.pointSink.commit([watch], origin: .phone, endOfStream: true).stored == 1)
        for install in installs {
            let origin = PointOrigin.watch(WatchBatchKey(installID: install, seq: 1))
            #expect(try await store.pointSink.commit([watch], origin: origin, endOfStream: true).stored == 1)
        }
        let expected = Set(installs.map(\.uuidString) + ["phone-install"])
        let outbox = StoreOutbox(store: store, hub: client, deviceID: "phone-install")
        await outbox.flush()

        let requests = stub.requests.filter { $0.path == "/v1/ingest/overland" }
        #expect(requests.count == 3)
        let original = try OverlandCodec.decode(try #require(requests.first).body)
        #expect(original.count == 3)
        #expect(original.allSatisfy { $0.point.source == .watch && $0.point.timestamp == watch.timestamp })
        #expect(Set(original.map(\.deviceID)) == expected)
        let repacked = try requests.dropFirst().flatMap { try OverlandCodec.decode($0.body) }
        #expect(repacked.count == 3)
        #expect(repacked.allSatisfy { $0.point.source == .watch && $0.point.timestamp == watch.timestamp })
        #expect(Set(repacked.map(\.deviceID)) == expected)
        #expect(try await store.pendingPoints().isEmpty)
    }

    @Test func ingestPreservesEachRescuedRecordsDeviceID() async throws {
        let (client, stub) = try await paired { _ in .json(200, #"{"result":"ok"}"#) }
        var watchA = samplePoint(source: .watch)
        watchA.uploadDeviceID = "watch-a"
        var watchB = watchA
        watchB.uploadDeviceID = "watch-b"
        var phone = samplePoint(source: .phone)
        phone.uploadDeviceID = "old-phone"
        var imported = samplePoint(source: .gpx)
        imported.uploadDeviceID = "old-import"
        try await client.ingest([watchA, watchB, phone, imported], identity: UploadIdentity(install: "new-phone"))
        let records = try OverlandCodec.decode(try #require(stub.requests.last).body)
        #expect(records.map(\.deviceID) == ["watch-a", "watch-b", "old-phone", "old-import"])
    }

    @Test(arguments: ["ingest-ok--not-ok.json", "ingest-ok--extra-member.json"])
    func ingestRefusesAnythingButExactOK(_ name: String) async throws {
        let (client, stub) = try await paired { _ in .file(200, fixture("hub/invalid/\(name)")) }
        await #expect(throws: HubError.malformedReply) { try await client.ingest([samplePoint()], deviceID: "install-1") }
        #expect(stub.requests.last?.path == "/v1/ingest/overland")
    }

    @Test func ingestRejectsAnEmptyOrOverlongBatchWithoutSending() async throws {
        let (client, stub) = try await paired { _ in .json(200, #"{"result":"ok"}"#) }
        let before = stub.requests.count
        await #expect(throws: HubError.rejected(status: 400, code: "invalid_body", message: "invalid body: locations is empty")) {
            try await client.ingest([], deviceID: "install-1")
        }
        let tooMany = Array(repeating: samplePoint(), count: Contract.maxOverlandFeatures + 1)
        await #expect(throws: HubError.rejected(status: 400, code: "too_many_features", message: "1001 features")) {
            try await client.ingest(tooMany, deviceID: "install-1")
        }
        #expect(stub.requests.count == before)
    }

    @Test func historySendsIfNoneMatchAndPassesTheCursorThroughUnchanged() async throws {
        let (client, stub) = try await paired { request in
            if request.header("If-None-Match") == "\"v1\"" { return StubResponse(status: 304, body: Data()) }
            return .file(200, fixture("hub/valid/days--first-page-with-cursor.json"),
                              headers: ["ETag": "\"v2\""])
        }
        let end = LocalDay(year: 2026, month: 6, day: 30)!
        let fresh = try await client.days(from: june14, to: end, cursor: "a+b/c=", ifNoneMatch: nil)
        guard case let .fresh(page, etag) = fresh else { Issue.record("expected a fresh page"); return }
        #expect(etag == "\"v2\"")
        #expect(page.cursor == "eyJhZnRlciI6IjIwMjYtMDYtMTUifQ")
        #expect(page.days.map(\.pointCount) == [51, 1])
        #expect(page.days[1].maxSpeed == nil)
        #expect(stub.requests.last?.target == "/v1/days?from=2026-06-14&to=2026-06-30&cursor=a%2Bb%2Fc%3D")

        let cached = try await client.days(from: june14, to: end, cursor: nil, ifNoneMatch: "\"v1\"")
        #expect(cached == .notModified)
    }

    @Test func dayDetailAndTracksDecodeTheHandComputedDay() async throws {
        let (client, stub) = try await paired { request in
            let name = request.path == "/v1/tracks" ? "tracks--zone-day-level3.json" : "day-detail--zone-day.json"
            return .file(200, fixture("history/valid/\(name)"), headers: ["ETag": "\"t\""])
        }
        guard case let .fresh(detail, _) = try await client.day(june14, cursor: nil, ifNoneMatch: nil) else {
            Issue.record("expected a fresh day"); return
        }
        #expect(detail.points.count == 51)
        #expect(stub.requests.last?.target == "/v1/days/2026-06-14")

        guard case let .fresh(tracks, etag) = try await client.tracks(period: .day(june14), level: 3, cursor: nil, ifNoneMatch: nil)
        else { Issue.record("expected fresh tracks"); return }
        #expect(etag == "\"t\"")
        #expect(stub.requests.last?.target == "/v1/tracks?period=day&at=2026-06-14&level=3")
        #expect(tracks.period == .day(june14))
        #expect(tracks.level == 3)
        #expect(tracks.days.first?.lines.first?.coordinates.count == 4)

        _ = try await client.tracks(period: .all, level: 0, cursor: "c1", ifNoneMatch: nil)
        #expect(stub.requests.last?.target == "/v1/tracks?period=all&level=0&cursor=c1")
        #expect(!tracks.partial)
    }

    /// #96: a tracks reply past the hub's cold-day build budget (`no-store`, no tag) comes back marked partial.
    @Test func aNoStoreTracksReplyIsMarkedPartial() async throws {
        let (client, stub) = try await paired { _ in
            .file(200, fixture("history/valid/tracks--zone-day-level3.json"), headers: ["Cache-Control": "no-store"])
        }
        guard case let .fresh(tracks, etag) = try await client.tracks(period: .day(june14), level: 3, cursor: nil, ifNoneMatch: nil)
        else { Issue.record("expected fresh tracks"); return }
        #expect(tracks.partial)
        #expect(etag == nil)
        #expect(stub.requests.last?.path == "/v1/tracks")
    }

    @Test func deletionsSendTheirRequestsAndReturnTheCount() async throws {
        let (client, stub) = try await paired { _ in .file(200, fixture("history/valid/deleted--detour-circle.json")) }
        #expect(try await client.deleteDay(june14) == 2)
        #expect(stub.requests.last?.method == "DELETE")
        #expect(stub.requests.last?.path == "/v1/days/2026-06-14")

        let circle = ZoneCircle(centre: Coordinate(latitude: 49.9992805, longitude: 10.0419728), radiusMetres: 100)
        #expect(try await client.deleteArea(circle) == 2)
        let request = try #require(stub.requests.last)
        #expect(request.path == "/v1/points/delete-area")
        let sent = try #require(JSONSerialization.jsonObject(with: request.body) as? [String: Double])
        let expected = try #require(JSONSerialization.jsonObject(
            with: Data(contentsOf: fixture("history/valid/delete-area--detour-circle.json"))) as? [String: Double])
        #expect(sent == expected)
    }

    @Test func deleteKeysSendsTheContractBodyWithoutCoordinates() async throws {
        let (client, stub) = try await paired { _ in .json(200, #"{"deleted":2,"kept":1}"#) }
        let expected = try #require(JSONSerialization.jsonObject(
            with: Data(contentsOf: fixture("hub/valid/delete-keys--gpx-import.json"))) as? [String: Any])
        let texts = try #require(expected["timestamps"] as? [String])
        let run = try #require(expected["run"] as? String)
        let dates = try texts.map { text in
            try #require(HubWire.utcDate(text))
        }
        #expect(try await client.deleteKeys(source: .gpx, run: run, timestamps: dates) == DeleteKeysReply(deleted: 2, kept: 1))
        let request = try #require(stub.requests.last)
        #expect(request.method == "POST")
        #expect(request.path == "/v1/points/delete-keys")
        let sent = try #require(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        #expect(Set(sent.keys) == ["source", "run", "timestamps"])
        #expect(sent["source"] as? String == "gpx")
        #expect(sent["run"] as? String == run)
        #expect(sent["timestamps"] as? [String] == texts)
        let before = stub.requests.count
        await #expect(throws: HubError.self) { _ = try await client.deleteKeys(source: .phone, run: run, timestamps: dates) }
        await #expect(throws: HubError.self) { _ = try await client.deleteKeys(source: .gpx, run: run, timestamps: []) }
        await #expect(throws: HubError.self) { _ = try await client.deleteKeys(source: .gpx, run: "not a token", timestamps: dates) }
        #expect(stub.requests.count == before)
    }

    /// #217: an empty body that the route refuses as 400 tells a hub with import undo from an older one (404).
    @Test func theImportUndoProbeTellsACurrentHubFromAnOlderOne() async throws {
        let (current, currentStub) = try await paired { _ in
            .json(400, #"{"error":{"code":"invalid_body","message":"missing field"}}"#)
        }
        #expect(try await current.supportsImportUndo())
        let probe = try #require(currentStub.requests.last)
        #expect(probe.method == "POST")
        #expect(probe.path == "/v1/points/delete-keys")
        #expect(probe.body == Data("{}".utf8))

        let (older, olderStub) = try await paired { _ in
            .json(404, #"{"error":{"code":"not_found","message":"unknown route"}}"#)
        }
        #expect(try await !older.supportsImportUndo())
        #expect(olderStub.requests.last?.path == "/v1/points/delete-keys")

        let (busy, busyStub) = try await paired { _ in .json(503, #"{"error":{"code":"busy","message":"busy"}}"#) }
        await #expect(throws: HubError.server(status: 503, code: "busy")) { _ = try await busy.supportsImportUndo() }
        #expect(busyStub.requests.last?.path == "/v1/points/delete-keys")
    }

    @Test func aDeleteKeysReplyWithoutKeptIsMalformed() async throws {
        let (client, stub) = try await paired { _ in .json(200, #"{"deleted":2}"#) }
        let date = try #require(HubWire.utcDate("2026-06-16T08:00:00Z"))
        await #expect(throws: HubError.malformedReply) {
            _ = try await client.deleteKeys(source: .gpx, run: "A1B2-C3", timestamps: [date])
        }
        #expect(stub.requests.last?.path == "/v1/points/delete-keys")
    }

    @Test func uploadsCarryTheRunTokenOfImportPointsOnly() throws {
        func point(_ source: PointSource, run: String?) -> Point {
            Point(
                timestamp: Date(timeIntervalSince1970: 1_781_420_400), utcOffsetMinutes: 0, latitude: 50, longitude: 10,
                altitude: nil, horizontalAccuracy: 5, speed: 1, course: 0, source: source, importRun: run)
        }
        let body = try OverlandCodec.encodeUpload(
            [point(.gpx, run: "RUN-1"), point(.phone, run: "RUN-2"), point(.health, run: nil)], install: "install")
        let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let features = try #require(object["locations"] as? [[String: Any]])
        let runs = features.map { ($0["properties"] as? [String: Any])?["trackex_import_run"] as? String }
        #expect(runs == ["RUN-1", nil, nil])
        #expect(try OverlandCodec.decodePoints(body).map(\.importRun) == ["RUN-1", nil, nil])
        #expect(throws: OverlandCodecError.self) {
            _ = try OverlandCodec.encodeUpload([point(.gpx, run: "bad token")], install: "install")
        }
    }

}

extension HubClientRequestTests {
    @Test func recoveryStatusUsesThePinnedBearerAndAllThreeHeaders() async throws {
        let (client, stub) = try await paired { _ in
            .json(200, "{}", headers: [
                "Trackex-Recovery-Id": "fixture-recovery-id", "Trackex-Restore-Generation": "2", "Trackex-History-Revision": "13"
            ])
        }
        #expect(try await client.historyStatus() == .managed(.init(identity: "fixture-recovery-id", generation: 2, revision: 13)))
        let pairing = try #require(stub.requests.first)
        #expect(pairing.header("Trackex-Recovery") == "1")
        let status = try #require(stub.requests.last)
        #expect(status.target == "/v1/history/status")
        #expect(status.header("Trackex-Recovery") == "1")
        #expect(status.header("Authorization")?.hasPrefix("Bearer ") == true)
    }

    @Test func aMissingLegacyEndpointIsDifferentFromAHeldOrIncompleteRecoveryReply() async throws {
        let (legacy, legacyStub) = try await paired { _ in
            .json(404, #"{"error":{"code":"not_found","message":"unknown route"}}"#)
        }
        #expect(try await legacy.historyStatus() == .legacy)
        #expect(legacyStub.requests.last?.target == "/v1/history/status")
        let (partial, partialStub) = try await paired { _ in
            .json(200, "{}", headers: ["Trackex-Recovery-Id": "fixture-recovery-id"])
        }
        await #expect(throws: HubError.malformedReply) { try await partial.historyStatus() }
        #expect(partialStub.requests.count == 2)
        let (held, heldStub) = try await paired { _ in
            .json(503, #"{"error":{"code":"history_unavailable","message":"held"}}"#)
        }
        await #expect(throws: HubError.server(status: 503, code: "history_unavailable")) { try await held.historyStatus() }
        #expect(await held.managedHistoryKnown())
        #expect(heldStub.requests.count == 2)
    }

    @Test func managedHistoryBindsRequestAndRejectsATileFromAnotherRevision() async throws {
        let expected = HubRecoveryPosition(identity: "current-hub", generation: 2, revision: 13)
        let (client, stub) = try await paired { request in
            let revision = request.path == "/v1/days" ? "13" : "14"
            return .json(200, #"{"days":[],"cursor":null}"#, headers: [
                "Trackex-Recovery-Id": "current-hub", "Trackex-Restore-Generation": "2", "Trackex-History-Revision": revision
            ])
        }
        try await HubRecoveryRead.$position.withValue(expected) {
            _ = try await client.days(from: june14, to: june14, cursor: nil, ifNoneMatch: nil)
            let error = HubError.rejected(status: 409, code: "history_recovery_changed", message: "history recovery changed")
            await #expect(throws: error) { try await client.tileSummary(ifNoneMatch: "\"old-tag\"") }
        }
        let requests = Array(stub.requests.dropFirst())
        #expect(requests.count == 2)
        for request in requests {
            #expect(request.header("Trackex-Recovery") == "1")
            #expect(request.header("Trackex-Recovery-Id") == "current-hub")
            #expect(request.header("Trackex-Restore-Generation") == "2")
            #expect(request.header("Trackex-History-Revision") == "13")
        }
    }

    @Test func recoveryStatusCannotGoBackwardsOrBecomeLegacyAfterRelaunch() async throws {
        let secure = InMemorySecureItemStore()
        let replies = Mutex(0)
        let (client, stub) = try await paired(secure: secure) { _ in
            let reply = replies.withLock { seen in seen += 1; return seen }
            if reply == 3 {
                return .json(404, #"{"error":{"code":"not_found","message":"unknown route"}}"#)
            }
            return .json(200, "{}", headers: [
                "Trackex-Recovery-Id": "current-hub", "Trackex-Restore-Generation": reply == 1 ? "2" : "1",
                "Trackex-History-Revision": reply == 1 ? "13" : "12"
            ])
        }
        let expected: HubHistoryStatus = .managed(.init(identity: "current-hub", generation: 2, revision: 13))
        #expect(try await client.historyStatus() == expected)
        let relaunched = HubClient(secureStore: secure, requestTimeout: 5)
        let error = HubError.rejected(status: 409, code: "history_recovery_changed", message: "history recovery changed")
        await #expect(throws: error) { try await relaunched.historyStatus() }
        await #expect(throws: error) { try await relaunched.historyStatus() }
        #expect(stub.requests.count == 4)
    }

    @Test func errorRepliesMapToHubErrors() async throws {
        let (client, stub) = try await paired { request in
            switch request.path {
            case "/v1/days/2026-06-14": .file(400, fixture("hub/valid/error--too-many-features.json"))
            case "/v1/tracks": .json(500, #"{"error":{"code":"internal","message":"boom"}}"#)
            case "/v1/days": .json(200, #"{"days":[]}"#)
            default: .json(418, "not json")
            }
        }
        await #expect(throws: HubError.rejected(status: 400, code: "too_many_features",
                                                message: "a batch holds at most 1000 features")) {
            try await client.deleteDay(june14)
        }
        await #expect(throws: HubError.server(status: 500, code: "internal")) {
            try await client.tracks(period: .all, level: 3, cursor: nil, ifNoneMatch: nil)
        }
        await #expect(throws: HubError.malformedReply) {
            try await client.days(from: june14, to: june14, cursor: nil, ifNoneMatch: nil)
        }
        await #expect(throws: HubError.rejected(status: 418, code: "unknown", message: "")) {
            try await client.deleteArea(ZoneCircle(centre: Coordinate(latitude: 0, longitude: 0), radiusMetres: 10))
        }
        // None of these is a revoked bearer.
        #expect(await pairedCredential(client) != nil)
        #expect(stub.requests.count == 5)
    }

    @Test func aHubThatIsDownIsUnreachable() async throws {
        let (client, stub) = try await paired { _ in .json(200, #"{"deleted":0}"#) }
        stub.stop()
        await #expect(throws: HubError.unreachable) { try await client.deleteDay(june14) }
    }
}
