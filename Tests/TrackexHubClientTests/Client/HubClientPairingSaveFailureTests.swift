import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient

/// A secure store whose writes fail while `failing` is set, like a Keychain refusing a write.
private final class RefusingSecureItemStore: SecureItemStore, @unchecked Sendable {
    private let inner = InMemorySecureItemStore()
    private let lock = NSLock()
    private var refusing = false
    var failing: Bool {
        get { lock.withLock { refusing } }
        set { lock.withLock { refusing = newValue } }
    }

    func save(_ data: Data, account: String) throws {
        if failing { throw KeychainStoreError.status(-25_308) }
        try inner.save(data, account: account)
    }

    func load(account: String) throws -> Data? { try inner.load(account: account) }
    func delete(account: String) throws { try inner.delete(account: account) }
}

private let pairReply = """
{"device_id":"0b8f7d52-6a3c-4e19-b7d4-2c5e8f1a9b30","token":"trkx_fixturetokenNOTREAL_000000000000000",\
"expires_at":"2026-07-16T10:00:00Z"}
"""

private func pairRequests(_ stub: TLSStub) -> Int { stub.requests.filter { $0.path == "/v1/pair" }.count }

@Suite("HubClient: pairing granted but not saved")
struct HubClientPairingSaveFailureTests {
    /// #95: the hub spends the invitation, then the Keychain write fails. The previous pairing stays, the error
    /// says the pairing was not saved, and a retry with the same invitation stores the grant without a second
    /// redemption (which the hub would refuse as already used).
    @Test func aFailedSaveAfterRedemptionKeepsTheGrantForARetry() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, pairReply) }
        let store = RefusingSecureItemStore()
        let previous = HubDeviceCredential(
            hubURL: stub.url, tlsPin: certificate.pin, deviceID: UUID(), bearer: "trkx_previousNOTREAL",
            expiresAt: Date(timeIntervalSinceNow: 86_400), atMaxLifetime: false)
        try HubCredentialStore(secureStore: store).save(previous)
        let client = HubClient(secureStore: store, requestTimeout: 15)
        let invitation = HubInvitation(hubURL: stub.url, tlsPin: certificate.pin, code: "Q2hhbmdlTWVJbkFUZXN0MDE",
                                       expiresAt: Date(timeIntervalSinceNow: 600))

        store.failing = true
        await #expect(throws: HubPairingNotSaved.self) {
            _ = try await client.pair(invitation, deviceName: "G iPhone")
        }
        #expect(pairRequests(stub) == 1)
        let kept = try #require(try HubCredentialStore(secureStore: store).load())
        #expect(kept.deviceID == previous.deviceID && kept.bearer == previous.bearer, "the previous pairing is intact")
        #expect(HubClient.pairFailureFields(HubPairingNotSaved()) == ["error_kind": .string("not_saved")])

        store.failing = false
        let paired = try await client.pair(invitation, deviceName: "G iPhone")
        #expect(pairRequests(stub) == 1, "the spent invitation is not redeemed again")
        #expect(paired.deviceID == UUID(uuidString: "0b8f7d52-6a3c-4e19-b7d4-2c5e8f1a9b30"))
        #expect(await HubClient(secureStore: store).pairingState() == .paired(paired))
    }

    /// Review rv-r3 medium 8: Retry save stores the held grant without the invitation, so an invitation that
    /// expired meanwhile does not matter, and nothing is redeemed again; with no grant held it fails.
    @Test func retrySaveStoresTheHeldGrantWithoutTheInvitation() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, pairReply) }
        let store = RefusingSecureItemStore()
        let client = HubClient(secureStore: store, requestTimeout: 15)
        let invitation = HubInvitation(hubURL: stub.url, tlsPin: certificate.pin, code: "Q2hhbmdlTWVJbkFUZXN0MDE",
                                       expiresAt: Date(timeIntervalSinceNow: 1))
        store.failing = true
        await #expect(throws: HubPairingNotSaved.self) { _ = try await client.pair(invitation, deviceName: "G iPhone") }

        await #expect(throws: HubPairingNotSaved.self) { _ = try await client.retryUnsavedPairing() }
        store.failing = false
        let paired = try await client.retryUnsavedPairing()
        #expect(paired.deviceID == UUID(uuidString: "0b8f7d52-6a3c-4e19-b7d4-2c5e8f1a9b30"))
        #expect(pairRequests(stub) == 1, "nothing is redeemed again")
        #expect(await HubClient(secureStore: store).pairingState() == .paired(paired))
        await #expect(throws: HubError.notPaired) { _ = try await client.retryUnsavedPairing() }
    }
}
