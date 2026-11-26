import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient

/// After a wipe and a fresh pairing the pilot hub still accepted the previous install's bearer.
@Suite("HubClient revokes the pairing a new one replaces")
struct HubClientReplacedPairingTests {
    private static let firstToken = "trkx_fixturetokenNOTREAL_aaaaaaaaaaaaaaa"
    private static let secondToken = "trkx_fixturetokenNOTREAL_bbbbbbbbbbbbbbb"

    private static func reply(_ token: String, device: String) -> String {
        #"{"device_id":"\#(device)","token":"\#(token)","expires_at":"2026-07-16T10:00:00Z"}"#
    }

    /// Pairs first as one device, then as another; `revoke` answers the revoke route.
    private static func stub(_ certificate: StubCertificate, revoke: @escaping @Sendable () -> StubResponse)
        async throws -> TLSStub {
        let pairs = Mutex(0)
        return try await TLSStub(certificate: certificate) { request in
            switch request.path {
            case "/v1/pair":
                let count = pairs.withLock { count in
                    count += 1
                    return count
                }
                return count == 1
                    ? .json(200, reply(firstToken, device: "0b8f7d52-6a3c-4e19-b7d4-2c5e8f1a9b30"))
                    : .json(200, reply(secondToken, device: "5d2a9c71-3e4b-4f80-a1c6-7b9e0d2f4a18"))
            case "/v1/device/revoke": return revoke()
            default: return .json(200, #"{"deleted":0}"#)
            }
        }
    }

    private static func invitation(_ stub: TLSStub, pin: String) -> HubInvitation {
        HubInvitation(hubURL: stub.url, tlsPin: pin, code: "Q2hhbmdlTWVJbkFUZXN0MDE", expiresAt: Date(timeIntervalSinceNow: 600))
    }

    @Test func aNewPairingRevokesTheReplacedBearerOnTheHubAfterItIsSaved() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await Self.stub(certificate) { .json(204, "") }
        let store = InMemorySecureItemStore()
        let log = SessionLog()
        // A Keychain item left by an earlier install: a new client over the same store.
        _ = try await HubClient(secureStore: store, requestTimeout: 5).pair(
            Self.invitation(stub, pin: certificate.pin), deviceName: "G iPhone")
        let client = HubClient(secureStore: store, requestTimeout: 5, diagnostics: log)
        let second = try await client.pair(Self.invitation(stub, pin: certificate.pin), deviceName: "G iPhone")

        try await eventually("the old bearer was revoked") { stub.requests.contains { $0.path == "/v1/device/revoke" } }
        let revoke = try #require(stub.requests.first { $0.path == "/v1/device/revoke" })
        #expect(revoke.method == "POST")
        #expect(revoke.header("Authorization") == "Bearer \(Self.firstToken)")
        #expect(stub.requests.map(\.path) == ["/v1/pair", "/v1/pair", "/v1/device/revoke"])
        #expect(await client.pairingState() == .paired(second))
        _ = try await client.deleteDay(LocalDay(year: 2026, month: 6, day: 14)!)
        #expect(stub.requests.last?.header("Authorization") == "Bearer \(Self.secondToken)")
        try await eventually("logged") { log.names.contains("replaced_pairing_revoked") }
        #expect(!String(describing: log.events).contains("trkx_"))
    }

    @Test func aFailedRevokeLeavesTheNewPairingAsItIs() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await Self.stub(certificate) { .json(503, #"{"error":{"code":"not_ready","message":"db"}}"#) }
        let store = InMemorySecureItemStore()
        let log = SessionLog()
        let client = HubClient(secureStore: store, requestTimeout: 5, diagnostics: log)
        _ = try await client.pair(Self.invitation(stub, pin: certificate.pin), deviceName: "G iPhone")
        let second = try await client.pair(Self.invitation(stub, pin: certificate.pin), deviceName: "G iPhone")

        try await eventually("the failure was logged") { log.names.contains("replaced_pairing_revoke_failed") }
        #expect(log.events.contains { $0.fields["http_status"] == .int(503) })
        #expect(await client.pairingState() == .paired(second))
        #expect(await HubClient(secureStore: store).pairingState() == .paired(second))
    }

    @Test func onlyAUsablePairingOfTheSameHubIsRevoked() throws {
        let hub = URL(string: "https://192.0.2.10:8443")!
        let pin = String(repeating: "ab", count: 32)
        func credential(_ url: URL = hub, pin: String = pin, bearer: String, rePair: Bool = false) -> HubDeviceCredential {
            HubDeviceCredential(hubURL: url, tlsPin: pin, deviceID: UUID(), bearer: bearer, expiresAt: .distantFuture,
                                rePairRequired: rePair)
        }
        let new = credential(bearer: "new")
        #expect(HubClient.revokesOnReplace(credential(bearer: "old"), with: new))
        #expect(HubClient.revokesOnReplace(credential(pin: String(repeating: "cd", count: 32), bearer: "old"), with: new),
                "same address, a new certificate")
        #expect(HubClient.revokesOnReplace(credential(URL(string: "https://hub.example:8443")!, bearer: "old"), with: new),
                "same certificate, a new address")
        #expect(!HubClient.revokesOnReplace(
            credential(URL(string: "https://198.51.100.7:8443")!, pin: String(repeating: "cd", count: 32), bearer: "old"),
            with: new), "another hub")
        #expect(!HubClient.revokesOnReplace(credential(bearer: "old", rePair: true), with: new), "already refused")
        #expect(!HubClient.revokesOnReplace(new, with: new), "the same pairing")
    }
}

/// Session events from `HubClient`.
final class SessionLog: DiagnosticsLog {
    private let storage = Mutex<[DiagnosticsEvent]>([])
    func record(_ event: DiagnosticsEvent) { storage.withLock { $0.append(event) } }
    var events: [DiagnosticsEvent] { storage.withLock { $0 } }
    var names: [String] {
        events.compactMap { if case .string(let name) = $0.fields["event"] { name } else { nil } }
    }
}
