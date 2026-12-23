import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient

private let day = LocalDay(year: 2026, month: 6, day: 14)!
private let firstBearer = "Bearer trkx_fixturetokenNOTREAL_000000000000000"
private let nextBearer = "Bearer trkx_fixturetokenNOTREAL_111111111111111"
private let successor = #"{"device_id":"0b8f7d52-6a3c-4e19-b7d4-2c5e8f1a9b30","token":"trkx_fixturetokenNOTREAL_111111111111111","#
    + #""expires_at":"2026-08-15T10:00:00Z"}"#
private let refusal = StubResponse.json(401, #"{"error":{"code":"unauthorized","message":"expired"}}"#)

@Suite("Every request keeps the state of the pairing true")
struct HubConnectionChangeTests {
    @Test func aRefusedUploadShowsTheChangedCertificateAndTheNextOneThatReachesTheHubEndsIt() async throws {
        let secure = InMemorySecureItemStore()
        let (client, stub) = try await paired(secure: secure) { _ in .json(200, #"{"result":"ok"}"#) }
        let ticks = Mutex(0)
        let changes = client.connectionChanges()
        let reader = Task { for await _ in changes { ticks.withLock { $0 += 1 } } }
        defer { reader.cancel() }
        try await eventually("the current state is announced") { ticks.withLock { $0 } == 1 }

        let impostor = try await TLSStub(certificate: try StubCertificate.other.get()) { _ in .json(200, #"{"result":"ok"}"#) }
        try repoint(secure, to: impostor.url)
        await #expect(throws: HubError.pinMismatch) { try await client.ingest([samplePoint()], deviceID: "install-1") }
        #expect(await isCertificateChanged(client))
        #expect(await pairedCredential(client) != nil, "the pairing itself is kept")
        #expect(await isCertificateChanged(HubClient(secureStore: secure)), "a relaunch still knows")
        try await eventually("the change is announced") { ticks.withLock { $0 } >= 2 }

        // A hub that cannot be reached says nothing about its certificate.
        impostor.stop()
        await #expect(throws: HubError.unreachable) { try await client.ingest([samplePoint()], deviceID: "install-1") }
        #expect(await isCertificateChanged(client))

        try repoint(secure, to: stub.url)
        try await client.ingest([samplePoint()], deviceID: "install-1")
        #expect(await !isCertificateChanged(client))
        try await eventually("its end is announced too") { ticks.withLock { $0 } >= 3 }
    }

    /// The reply to a rotation was lost days ago: the hub takes the old bearer only to repeat that rotation.
    @Test func aBearerWhoseSuccessorWasLostIsRenewedAndTheRequestSentAgain() async throws {
        let (client, stub) = try await paired { request in
            let renewed = request.header("Authorization") == nextBearer
            if request.path == "/v1/device/rotate" { return renewed ? refusal : .json(200, successor) }
            return renewed ? .json(200, #"{"deleted":2}"#) : refusal
        }
        #expect(try await client.deleteDay(day) == 2)
        let sent = stub.requests.dropFirst()
        #expect(sent.map(\.path) == ["/v1/days/2026-06-14", "/v1/device/rotate", "/v1/days/2026-06-14"])
        #expect(sent.map { $0.header("Authorization") } == [firstBearer, firstBearer, nextBearer])
        #expect(await pairedCredential(client)?.expiresAt == Date(timeIntervalSince1970: 1_786_788_000))
    }

    /// The connection drops between the refusal and the rotation: whether there is a successor stays open.
    @Test func aRenewalWithoutAnAnswerIsTriedAgainInsteadOfEndingThePairing() async throws {
        let (client, stub) = try await paired { $0.path == "/v1/device/rotate" ? .dropped : refusal }
        await #expect(throws: HubError.unreachable) { try await client.deleteDay(day) }
        #expect(await pairedCredential(client) != nil)

        stub.respond { _ in refusal }
        await #expect(throws: HubError.unauthorized) { try await client.deleteDay(day) }
        #expect(await pairedCredential(client) == nil, "refused as a rotation too: expired or revoked")
    }

    /// The background uploader flags the pairing on its own; the outbox then asks for the successor.
    @Test func aPairingTheUploaderFlaggedIsRenewed() async throws {
        let secure = InMemorySecureItemStore()
        let (client, stub) = try await paired(secure: secure) { _ in .json(200, successor) }
        let records = HubCredentialStore(secureStore: secure)
        var flagged = try #require(try records.load())
        flagged.rePairRequired = true
        try records.save(flagged)
        await client.renewFlaggedPairing()
        #expect(await pairedCredential(client) != nil)
        #expect(try records.load()?.bearer == "trkx_fixturetokenNOTREAL_111111111111111")

        let sent = stub.requests.count
        await client.renewFlaggedPairing()
        #expect(stub.requests.count == sent, "a pairing that works is left alone")
    }

    private func isCertificateChanged(_ client: HubClient) async -> Bool {
        if case .certificateChanged = await client.connectionState() { return true }
        return false
    }
}

/// Without the mark a restored hub is never noticed, and nothing else fails.
@Suite("HubClient reads the hub's store mark")
struct HubStoreMarkHeaderTests {
    @Test func aHistoryReadAndADeleteReplyBothCarryIt() async throws {
        let (client, stub) = try await paired { request in
            request.method == "DELETE"
                ? .json(200, #"{"deleted":1}"#, headers: ["Trackex-Store-Mark": "0123abcd.8"])
                : .file(200, fixture("history/valid/days--zone-day.json"), headers: ["Trackex-Store-Mark": "0123abcd.7"])
        }
        let marks = HubStoreMarks()
        try await HubStoreMarks.$current.withValue(marks) {
            _ = try await client.days(from: day, to: day, cursor: nil, ifNoneMatch: nil)
            #expect(marks.latest == HubStoreMark(instance: "0123abcd", deletions: 7))
            _ = try await client.deleteDay(day)
        }
        #expect(marks.latest == HubStoreMark(instance: "0123abcd", deletions: 8))
        #expect(stub.requests.count >= 2)
    }
}
