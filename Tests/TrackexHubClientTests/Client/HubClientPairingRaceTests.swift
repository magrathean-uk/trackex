import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient

private let pairReply = """
{"device_id":"0b8f7d52-6a3c-4e19-b7d4-2c5e8f1a9b30","token":"trkx_fixturetokenNOTREAL_000000000000000",\
"expires_at":"2026-07-16T10:00:00Z"}
"""

private func invitation(_ stub: TLSStub, pin: String) -> HubInvitation {
    HubInvitation(hubURL: stub.url, tlsPin: pin, code: "Q2hhbmdlTWVJbkFUZXN0MDE", expiresAt: Date(timeIntervalSinceNow: 600))
}

@Suite("HubClient: concurrent pairings")
struct HubClientPairingRaceTests {
    /// B6 review blocker 2: the first hub answers only after a second pairing was stored; its reply is dropped
    /// before the Keychain write and the newer pairing stays.
    @Test func anOlderPairingReplyNeverReplacesANewerPairing() async throws {
        let certificate = try StubCertificate.hub.get()
        let release = DispatchSemaphore(value: 0)
        let slow = try await TLSStub(certificate: certificate) { _ in
            _ = release.wait(timeout: .now() + 10)
            return .json(200, pairReply)
        }
        let newerReply = pairReply.replacingOccurrences(of: "fixturetokenNOTREAL", with: "newertokenNOTREAL00")
        let fast = try await TLSStub(certificate: certificate) { _ in .json(200, newerReply) }
        let store = InMemorySecureItemStore()
        let client = HubClient(secureStore: store, requestTimeout: 15)

        let older = Task { try await client.pair(invitation(slow, pin: certificate.pin), deviceName: "G iPhone") }
        let deadline = Date(timeIntervalSinceNow: 10)
        while slow.requests.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(slow.requests.count == 1, "the older pairing reached its hub")

        let newer = try await client.pair(invitation(fast, pin: certificate.pin), deviceName: "G iPhone")
        release.signal()
        await #expect(throws: HubPairingSuperseded.self) { _ = try await older.value }

        #expect(await client.pairingState() == .paired(newer))
        #expect(await HubClient(secureStore: store).pairingState() == .paired(newer))
        let record = try #require(try store.load(account: HubCredentialStore.account))
        #expect(String(bytes: record, encoding: .utf8)?.contains("newertokenNOTREAL00") == true)
    }

    /// A recovery flow that forgets the pairing while a pairing reply is still out: the late reply is dropped.
    @Test func aLatePairingReplyNeverRestoresAForgottenPairing() async throws {
        let certificate = try StubCertificate.hub.get()
        let release = DispatchSemaphore(value: 0)
        let slow = try await TLSStub(certificate: certificate) { _ in
            _ = release.wait(timeout: .now() + 10)
            return .json(200, pairReply)
        }
        let store = InMemorySecureItemStore()
        let client = HubClient(secureStore: store, requestTimeout: 15)

        let pairing = Task { try await client.pair(invitation(slow, pin: certificate.pin), deviceName: "G iPhone") }
        let deadline = Date(timeIntervalSinceNow: 10)
        while slow.requests.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(slow.requests.count == 1, "the pairing reached its hub")

        try await client.forgetPairing(source: "test")
        release.signal()
        await #expect(throws: HubPairingSuperseded.self) { _ = try await pairing.value }
        #expect(await client.pairingState() == .unpaired)
        #expect(try store.load(account: HubCredentialStore.account) == nil)
    }

    /// Revoking while a rotation stores its successor: the hub has revoked the device, so the successor is not kept.
    @Test func aRotationDuringARevokeLeavesNoSuccessorOfTheRevokedDevice() async throws {
        let certificate = try StubCertificate.hub.get()
        let store = InMemorySecureItemStore()
        let credentials = HubCredentialStore(secureStore: store)
        let stub = try await TLSStub(certificate: certificate) { request in
            guard request.path == "/v1/device/revoke" else { return .json(200, pairReply) }
            // While the hub answers the revoke, a rotation of the same device stores its successor.
            if let current = try? credentials.load() {
                let successor = HubDeviceCredential(
                    hubURL: current.hubURL, tlsPin: current.tlsPin, deviceID: current.deviceID, bearer: "trkx_successorNOTREAL",
                    expiresAt: current.expiresAt)
                _ = try? credentials.update(ifStill: current) { _ in successor }
            }
            return .json(200, #"{"revoked":true}"#)
        }
        let client = HubClient(secureStore: store, requestTimeout: 15)
        _ = try await client.pair(invitation(stub, pin: certificate.pin), deviceName: "G iPhone")

        try await client.revoke()
        #expect(stub.requests.contains { $0.path == "/v1/device/revoke" })
        #expect(await client.pairingState() == .unpaired)
        #expect(try store.load(account: HubCredentialStore.account) == nil)
    }
}
