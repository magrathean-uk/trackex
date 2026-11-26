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
}
