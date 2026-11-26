import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient

/// The repository's `fixtures/` folder, found from this file's path.
let fixturesRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("fixtures")

func fixture(_ path: String) -> URL { fixturesRoot.appendingPathComponent(path) }

private let pairReply = """
{"device_id":"0b8f7d52-6a3c-4e19-b7d4-2c5e8f1a9b30","token":"trkx_fixturetokenNOTREAL_000000000000000",\
"expires_at":"2026-07-16T10:00:00Z"}
"""

private func invitation(_ stub: TLSStub, pin: String) -> HubInvitation {
    HubInvitation(hubURL: stub.url, tlsPin: pin, code: "Q2hhbmdlTWVJbkFUZXN0MDE", expiresAt: Date(timeIntervalSinceNow: 600))
}

/// A stub that answers pairing, then `then` for everything else.
private func pairingStub(_ certificate: StubCertificate, then: @escaping TLSStub.Responder) async throws -> TLSStub {
    try await TLSStub(certificate: certificate) { request in
        request.path == "/v1/pair" ? .json(200, pairReply) : then(request)
    }
}

private func pairedClient(_ stub: TLSStub, _ certificate: StubCertificate,
                          store: InMemorySecureItemStore = InMemorySecureItemStore()) async throws -> HubClient {
    let client = HubClient(secureStore: store, requestTimeout: 5)
    _ = try await client.pair(invitation(stub, pin: certificate.pin), deviceName: "G iPhone")
    return client
}

private let day = LocalDay(year: 2026, month: 6, day: 14)!

@Suite("HubClient pairing and pinned TLS against a local TLS stub")
struct HubClientPairingTests {
    @Test func pairingPinsTheInvitationCertificateAndKeepsTheBearerInTheSecureStore() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await pairingStub(certificate) { _ in .json(200, #"{"deleted":3}"#) }
        let store = InMemorySecureItemStore()
        let client = HubClient(secureStore: store, requestTimeout: 5)
        #expect(await client.pairingState() == .unpaired)

        let credential = try await client.pair(invitation(stub, pin: certificate.pin), deviceName: "G iPhone")
        #expect(credential.tlsPin == certificate.pin)
        #expect(credential.hubURL == stub.url)
        #expect(credential.deviceID == UUID(uuidString: "0b8f7d52-6a3c-4e19-b7d4-2c5e8f1a9b30"))
        #expect(await client.pairingState() == .paired(credential))
        let pairRequest = try #require(stub.requests.first)
        #expect(pairRequest.method == "POST")
        #expect(pairRequest.header("Authorization") == nil)
        let sent = try #require(JSONSerialization.jsonObject(with: pairRequest.body) as? [String: String])
        #expect(sent == ["code": "Q2hhbmdlTWVJbkFUZXN0MDE", "device_name": "G iPhone"])
        let record = try #require(try store.load(account: HubCredentialStore.account))
        #expect(String(bytes: record, encoding: .utf8)?.contains("trkx_fixturetokenNOTREAL_000000000000000") == true)

        #expect(try await client.deleteDay(day) == 3)
        #expect(stub.requests.last?.header("Authorization") == "Bearer trkx_fixturetokenNOTREAL_000000000000000")

        // A new client over the same store reads the pairing back.
        #expect(await HubClient(secureStore: store).pairingState() == .paired(credential))
    }

    @Test func wrongFingerprintFailsClosedBeforeTheCodeIsSent() async throws {
        let stub = try await pairingStub(try StubCertificate.hub.get()) { _ in .json(500, "{}") }
        let store = InMemorySecureItemStore()
        let client = HubClient(secureStore: store, requestTimeout: 5)
        await #expect(throws: HubError.pinMismatch) {
            try await client.pair(invitation(stub, pin: try StubCertificate.other.get().pin), deviceName: "G iPhone")
        }
        #expect(stub.requests.isEmpty)
        #expect(try store.load(account: HubCredentialStore.account) == nil)
        #expect(await client.pairingState() == .unpaired)
    }

    @Test func aHubPresentingAnotherCertificateGetsNoBearer() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await pairingStub(certificate) { _ in .json(200, #"{"result":"ok"}"#) }
        let client = try await pairedClient(stub, certificate)
        let impostor = try await TLSStub(certificate: try StubCertificate.other.get()) { _ in .json(200, #"{"result":"ok"}"#) }
        _ = try await client.updateHubURL(impostor.url)

        await #expect(throws: HubError.pinMismatch) { try await client.ingest([samplePoint()], deviceID: "install-1") }
        await #expect(throws: HubError.pinMismatch) {
            try await client.days(from: day, to: day, cursor: nil, ifNoneMatch: nil)
        }
        #expect(impostor.requests.isEmpty)
        // The pinned pairing itself is untouched.
        if case .paired = await client.pairingState() {} else { Issue.record("pairing lost after a pin mismatch") }
    }

    @Test func revokedBearerSurfacesARePairState() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await pairingStub(certificate) { _ in .json(401, #"{"error":{"code":"unauthorized","message":"revoked"}}"#) }
        let store = InMemorySecureItemStore()
        let client = try await pairedClient(stub, certificate, store: store)
        let paired = try #require(await pairedCredential(client))

        await #expect(throws: HubError.unauthorized) { try await client.ingest([samplePoint()], deviceID: "install-1") }
        #expect(await client.connectionState() == .rePairRequired(paired))
        #expect(await client.pairingState() == .unpaired)
        #expect(await HubClient(secureStore: store).connectionState() == .rePairRequired(paired))

        // Fails closed: no further bearer request reaches the hub.
        let sent = stub.requests.count
        await #expect(throws: HubError.unauthorized) { try await client.deleteDay(day) }
        await #expect(throws: HubError.unauthorized) { try await client.rotate() }
        #expect(stub.requests.count == sent)

        // Pairing again clears the state.
        _ = try await client.pair(invitation(stub, pin: certificate.pin), deviceName: "G iPhone")
        #expect(await client.connectionState() == .paired(paired))
    }

    @Test func theHubAddressIsConfigurable() async throws {
        let certificate = try StubCertificate.hub.get()
        let first = try await pairingStub(certificate) { _ in .json(200, #"{"deleted":1}"#) }
        let client = try await pairedClient(first, certificate)
        let moved = try await TLSStub(certificate: certificate) { _ in .json(200, #"{"deleted":2}"#) }
        first.stop()

        let credential = try await client.updateHubURL(moved.url.appendingPathComponent("hub/"))
        #expect(credential.hubURL.absoluteString == "https://127.0.0.1:\(moved.port)/hub/")
        #expect(try await client.deleteDay(day) == 2)
        #expect(moved.requests.map(\.target) == ["/hub/v1/days/2026-06-14"])
        await #expect(throws: HubError.pinMismatch) { _ = try await client.updateHubURL(URL(string: "http://127.0.0.1:1")!) }
    }

    @Test func usedInvitationIsRejectedWithItsCode() async throws {
        let stub = try await TLSStub(certificate: try StubCertificate.hub.get()) { _ in
            .json(401, #"{"error":{"code":"invitation_invalid","message":"used"}}"#)
        }
        let client = HubClient(secureStore: InMemorySecureItemStore(), requestTimeout: 5)
        await #expect(throws: HubError.rejected(status: 401, code: "invitation_invalid", message: "used")) {
            try await client.pair(invitation(stub, pin: try StubCertificate.hub.get().pin), deviceName: "G iPhone")
        }
        #expect(await client.connectionState() == .unpaired)
    }

    @Test func rotateStoresTheSuccessorAndFlagsMaxLifetime() async throws {
        let certificate = try StubCertificate.hub.get()
        let reply = try String(contentsOf: fixture("hub/valid/pair-response--rotate-max-lifetime.json"), encoding: .utf8)
        let stub = try await pairingStub(certificate) { request in
            request.path == "/v1/device/rotate" ? .json(200, reply) : .json(200, #"{"deleted":0}"#)
        }
        let client = try await pairedClient(stub, certificate)
        let rotated = try await client.rotate()
        #expect(rotated.atMaxLifetime)
        #expect(rotated.expiresAt == Date(timeIntervalSince1970: 1_797_156_000))
        #expect(stub.requests.last?.body.isEmpty == true)
        #expect(await client.pairingState() == .paired(rotated))
    }

    @Test func rotateStoresTheNewExpiryAndAFailedRotateChangesNothing() async throws {
        let certificate = try StubCertificate.hub.get()
        let successor = #"{"device_id":"0b8f7d52-6a3c-4e19-b7d4-2c5e8f1a9b30","token":"trkx_fixturetokenNOTREAL_111111111111111","#
            + #""expires_at":"2026-08-15T10:00:00Z"}"#
        let stub = try await pairingStub(certificate) { request in
            request.path == "/v1/device/rotate" ? .json(200, successor) : .json(200, #"{"deleted":0}"#)
        }
        let store = InMemorySecureItemStore()
        let client = try await pairedClient(stub, certificate, store: store)

        let rotated = try await client.rotate()
        #expect(rotated.expiresAt == Date(timeIntervalSince1970: 1_786_788_000))
        #expect(!rotated.atMaxLifetime)
        #expect(await HubClient(secureStore: store).pairingState() == .paired(rotated), "the new expiry is stored")
        _ = try await client.deleteDay(day)
        #expect(stub.requests.last?.header("Authorization") == "Bearer trkx_fixturetokenNOTREAL_111111111111111")

        let record = try store.load(account: HubCredentialStore.account)
        stub.stop()
        await #expect(throws: HubError.unreachable) { try await client.rotate() }
        #expect(await client.pairingState() == .paired(rotated))
        #expect(try store.load(account: HubCredentialStore.account) == record, "an offline rotate changes nothing")
    }

    @Test func aRePairFlaggedByTheBackgroundUploaderShowsAtOnce() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await pairingStub(certificate) { _ in .json(200, #"{"deleted":0}"#) }
        let store = InMemorySecureItemStore()
        let client = try await pairedClient(stub, certificate, store: store)
        let paired = try #require(await pairedCredential(client))
        _ = try await client.deleteDay(day)

        // The uploader writes the flag straight to the store after a 401.
        let records = HubCredentialStore(secureStore: store)
        var flagged = try #require(try records.load())
        flagged.rePairRequired = true
        try records.save(flagged)

        #expect(await client.connectionState() == .rePairRequired(paired))
        #expect(await client.pairingState() == .unpaired)
        let sent = stub.requests.count
        await #expect(throws: HubError.unauthorized) { try await client.deleteDay(day) }
        #expect(stub.requests.count == sent, "no bearer request after the uploader's 401")
    }

    @Test func forgetPairingRemovesItFromThisDeviceWithoutContactingTheHub() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await pairingStub(certificate) { _ in .json(200, #"{"deleted":0}"#) }
        let store = InMemorySecureItemStore()
        let client = try await pairedClient(stub, certificate, store: store)
        let sent = stub.requests.count

        try await client.forgetPairing()
        #expect(await client.pairingState() == .unpaired)
        #expect(try store.load(account: HubCredentialStore.account) == nil)
        #expect(stub.requests.count == sent)
        try await client.forgetPairing()
        await #expect(throws: HubError.notPaired) { try await client.deleteDay(day) }
    }

    @Test func pairingChangesWriteSessionEventsWithoutSecrets() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await pairingStub(certificate) { _ in .json(401, #"{"error":{"code":"unauthorized","message":"x"}}"#) }
        let log = TransferLog()
        let client = HubClient(secureStore: InMemorySecureItemStore(), requestTimeout: 5, diagnostics: log)
        let invite = invitation(stub, pin: certificate.pin)
        _ = try await client.pair(invite, deviceName: "G iPhone")
        await #expect(throws: HubError.unauthorized) { try await client.deleteDay(day) }
        await #expect(throws: HubError.unauthorized) { try await client.deleteDay(day) }
        try await client.forgetPairing(source: "settings")
        #expect(log.names == ["paired", "re_pair_required", "pairing_forgotten"], "one re_pair_required per transition")
        #expect(log.events[1].fields["endpoint"] == .string("delete_day") && log.events[1].fields["status"] == .int(401))
        #expect(log.events[2].fields["source"] == .string("settings"))
        #expect(log.events.allSatisfy { $0.kind == .session })
        let text = String(describing: log.events)
        #expect(!text.contains(certificate.pin) && !text.contains("127.0.0.1"))
        #expect(!text.contains(invite.code) && !text.contains("trkx_fixturetokenNOTREAL_000000000000000"))
    }

    @Test func aRefusedPairingWritesPairFailedWithTheStatus() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in
            .json(400, #"{"error":{"code":"bad_code","message":"x"}}"#)
        }
        let log = TransferLog()
        let client = HubClient(secureStore: InMemorySecureItemStore(), requestTimeout: 5, diagnostics: log)
        await #expect(throws: HubError.self) {
            _ = try await client.pair(invitation(stub, pin: certificate.pin), deviceName: "G iPhone")
        }
        #expect(log.names == ["pair_failed"] && log.events[0].fields["http_status"] == .int(400))
    }

    @Test(arguments: [204, 401])
    func revokeRemovesTheBearerWhenTheHubConfirmsOrAlreadyRevoked(status: Int) async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await pairingStub(certificate) { _ in
            status == 204 ? StubResponse(status: 204, body: Data()) : .json(401, #"{"error":{"code":"unauthorized","message":"x"}}"#)
        }
        let store = InMemorySecureItemStore()
        let client = try await pairedClient(stub, certificate, store: store)
        try await client.revoke()
        #expect(stub.requests.last?.path == "/v1/device/revoke")
        #expect(stub.requests.last?.body.isEmpty == true)
        #expect(await client.pairingState() == .unpaired)
        #expect(try store.load(account: HubCredentialStore.account) == nil)
    }

    @Test func revokeKeepsTheBearerWhenTheHubCannotBeReached() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await pairingStub(certificate) { _ in .json(503, #"{"error":{"code":"not_ready","message":"db"}}"#) }
        let client = try await pairedClient(stub, certificate)
        await #expect(throws: HubError.server(status: 503, code: "not_ready")) { try await client.revoke() }
        stub.stop()
        await #expect(throws: HubError.unreachable) { try await client.revoke() }
        if case .paired = await client.pairingState() {} else { Issue.record("bearer dropped before the hub confirmed") }
    }

    @Test func anUnreachableHubKeepsTheURLErrorBehindHubErrorUnreachable() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await pairingStub(certificate) { _ in .json(200, #"{"result":"ok"}"#) }
        let client = try await pairedClient(stub, certificate)
        stub.stop()
        let cause = HubFailureCause()
        await #expect(throws: HubError.unreachable) {
            try await HubFailureCause.$current.withValue(cause) {
                try await client.ingest(outboxTrack(from: 0, count: 1), deviceID: outboxDeviceID)
            }
        }
        let recorded = try #require(cause.recorded)
        #expect(recorded.domain == NSURLErrorDomain)
        #expect(recorded.code < 0)
        #expect(Set(cause.fields.keys).isSubset(of: [
            "error_domain", "error_code", "underlying_error_domain", "underlying_error_code"
        ]))
        #expect(!String(describing: cause.fields).contains("127.0.0.1"))
    }

    @Test func callsBeforePairingFailWithNotPaired() async throws {
        let client = HubClient(secureStore: InMemorySecureItemStore())
        await #expect(throws: HubError.notPaired) { try await client.deleteDay(day) }
        await #expect(throws: HubError.notPaired) { _ = try await client.updateHubURL(URL(string: "https://127.0.0.1:1")!) }
    }
}

@Suite("HubClient writes only the pairing a request started with")
struct HubClientCredentialRaceTests {
    @Test func aRotationStillRunningWhenThePairingIsForgottenOrReplacedWritesNothing() async throws {
        let certificate = try StubCertificate.hub.get()
        let successor = #"{"device_id":"0b8f7d52-6a3c-4e19-b7d4-2c5e8f1a9b30","token":"trkx_fixturetokenNOTREAL_222222222222222","#
            + #""expires_at":"2026-08-15T10:00:00Z"}"#
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); gate.signal() }
        let stub = try await pairingStub(certificate) { request in
            guard request.path == "/v1/device/rotate" else { return .json(200, #"{"deleted":0}"#) }
            gate.wait()
            return .json(200, successor)
        }
        let store = InMemorySecureItemStore()
        let records = HubCredentialStore(secureStore: store)
        let client = try await pairedClient(stub, certificate, store: store)

        let forgotten = Task { try await client.rotate() }
        try await eventually("the rotation reached the hub") { stub.requests.last?.path == "/v1/device/rotate" }
        try await client.forgetPairing()
        gate.signal()
        await #expect(throws: HubError.notPaired) { try await forgotten.value }
        #expect(try records.load() == nil, "Pair again stays done")

        _ = try await client.pair(invitation(stub, pin: certificate.pin), deviceName: "G iPhone")
        let replaced = Task { try await client.rotate() }
        try await eventually("the second rotation reached the hub") {
            stub.requests.count { $0.path == "/v1/device/rotate" } == 2
        }
        let newPairing = HubDeviceCredential(hubURL: stub.url, tlsPin: certificate.pin, deviceID: UUID(),
                                             bearer: "trkx_fixturetokenNOTREAL_333333333333333",
                                             expiresAt: Date(timeIntervalSince1970: 1_790_000_000))
        try records.save(newPairing)
        gate.signal()
        await #expect(throws: HubError.notPaired) { try await replaced.value }
        #expect(try records.load() == newPairing, "the newer pairing is kept")
    }

    @Test func a401ForAReplacedPairingDoesNotFlagTheNewOne() async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stub = try await pairingStub(certificate) { _ in
            gate.wait()
            return .json(401, #"{"error":{"code":"unauthorized","message":"revoked"}}"#)
        }
        let store = InMemorySecureItemStore()
        let records = HubCredentialStore(secureStore: store)
        let client = try await pairedClient(stub, certificate, store: store)

        let refused = Task { try await client.deleteDay(day) }
        try await eventually("the request reached the hub") { stub.requests.count == 2 }
        let newPairing = HubDeviceCredential(hubURL: stub.url, tlsPin: certificate.pin, deviceID: UUID(),
                                             bearer: "trkx_fixturetokenNOTREAL_444444444444444",
                                             expiresAt: Date(timeIntervalSince1970: 1_790_000_000))
        try records.save(newPairing)
        gate.signal()
        await #expect(throws: HubError.unauthorized) { try await refused.value }
        #expect(try records.load()?.rePairRequired == false)
    }

    @Test func revokeKeepsAPairingMadeWhileItRan() async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stub = try await pairingStub(certificate) { _ in
            gate.wait()
            return StubResponse(status: 204, body: Data())
        }
        let store = InMemorySecureItemStore()
        let records = HubCredentialStore(secureStore: store)
        let client = try await pairedClient(stub, certificate, store: store)

        let revoking = Task { try await client.revoke() }
        try await eventually("the revoke reached the hub") { stub.requests.last?.path == "/v1/device/revoke" }
        let newPairing = HubDeviceCredential(hubURL: stub.url, tlsPin: certificate.pin, deviceID: UUID(),
                                             bearer: "trkx_fixturetokenNOTREAL_555555555555555",
                                             expiresAt: Date(timeIntervalSince1970: 1_790_000_000))
        try records.save(newPairing)
        gate.signal()
        try await revoking.value
        #expect(try records.load() == newPairing)
    }
}

func pairedCredential(_ client: HubClient) async -> HubCredential? {
    if case let .paired(credential) = await client.pairingState() { return credential }
    return nil
}

func samplePoint(source: PointSource = .phone) -> Point {
    Point(timestamp: Date(timeIntervalSince1970: 1_781_420_400), utcOffsetMinutes: 60, latitude: 50, longitude: 10,
          altitude: 200, horizontalAccuracy: 5, speed: 5, course: 90, source: source, keep: true)
}
