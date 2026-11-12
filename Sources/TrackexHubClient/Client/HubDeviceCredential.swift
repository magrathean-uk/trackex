// Source: teslatlas-service (app/Teslatlas/Core/Security/HubDeviceCredential.swift), AGPL-3.0-only, lifted and
// reduced to one active record: hub URL, certificate pin, device id, bearer and expiry.
import Foundation
import TrackexCore

/// The Keychain record of a pairing. Deliberately not Codable and redacted in every description:
/// only the private payload below serialises the bearer, and only into the `SecureItemStore`.
struct HubDeviceCredential: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var hubURL: URL
    var tlsPin: String
    var deviceID: UUID
    var expiresAt: Date
    var atMaxLifetime: Bool
    /// Set when the hub answered 401 on a bearer route: the bearer is revoked or expired and G must pair again.
    var rePairRequired: Bool
    let bearer: String

    init(hubURL: URL, tlsPin: String, deviceID: UUID, bearer: String, expiresAt: Date,
         atMaxLifetime: Bool = false, rePairRequired: Bool = false) {
        self.hubURL = hubURL
        self.tlsPin = tlsPin
        self.deviceID = deviceID
        self.bearer = bearer
        self.expiresAt = expiresAt
        self.atMaxLifetime = atMaxLifetime
        self.rePairRequired = rePairRequired
    }

    var publicCredential: HubCredential {
        HubCredential(hubURL: hubURL, tlsPin: tlsPin, deviceID: deviceID, expiresAt: expiresAt,
                      atMaxLifetime: atMaxLifetime)
    }

    func authorising(_ request: URLRequest) -> URLRequest {
        var request = request
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        return request
    }

    var description: String { "HubDeviceCredential([redacted])" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["credential": "[redacted]"]) }

    private struct Payload: Codable {
        let hubURL: URL
        let tlsPin: String
        let deviceID: UUID
        let bearer: String
        let expiresAtMilliseconds: Int64
        let atMaxLifetime: Bool
        let rePairRequired: Bool
    }

    func keychainData() throws -> Data {
        let millis = Int64((expiresAt.timeIntervalSince1970 * 1000).rounded())
        return try JSONEncoder().encode(Payload(
            hubURL: hubURL, tlsPin: tlsPin, deviceID: deviceID, bearer: bearer, expiresAtMilliseconds: millis,
            atMaxLifetime: atMaxLifetime, rePairRequired: rePairRequired))
    }

    init(keychainData: Data) throws {
        let payload = try JSONDecoder().decode(Payload.self, from: keychainData)
        guard HubWire.isPin(payload.tlsPin), payload.hubURL.scheme == "https" else {
            throw HubCredentialStoreError.invalidRecord
        }
        self.init(hubURL: payload.hubURL, tlsPin: payload.tlsPin, deviceID: payload.deviceID, bearer: payload.bearer,
                  expiresAt: Date(timeIntervalSince1970: Double(payload.expiresAtMilliseconds) / 1000),
                  atMaxLifetime: payload.atMaxLifetime, rePairRequired: payload.rePairRequired)
    }
}

enum HubCredentialStoreError: Error, Equatable, Sendable {
    case invalidRecord
}

/// The one active hub credential in a `SecureItemStore` (the Keychain in the app).
struct HubCredentialStore: Sendable {
    static let account = "device.v1"
    let secureStore: any SecureItemStore

    func load() throws -> HubDeviceCredential? {
        guard let data = try secureStore.load(account: Self.account) else { return nil }
        return try HubDeviceCredential(keychainData: data)
    }

    func save(_ credential: HubDeviceCredential) throws {
        try secureStore.save(credential.keychainData(), account: Self.account)
    }

    func delete() throws {
        try secureStore.delete(account: Self.account)
    }
}
