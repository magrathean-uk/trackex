// Source: teslatlas-service (app/Teslatlas/Core/Security/HubDeviceCredential.swift), AGPL-3.0-only, lifted and
// reduced to one active record: hub URL, certificate pin, device id, bearer and expiry.
// Copied on 12 November 2026, when the donor file stood at commit 1a206797c of magrathean-uk/tesatlas.
import Foundation
import TrackexCore

/// The pairing as the app's settings show it. `rePairRequired` means the hub answered 401 on a bearer route
/// (the bearer is revoked or expired): every bearer call fails with `HubError.unauthorized` until G pairs again.
public enum HubConnectionState: Sendable, Hashable {
    case unpaired
    case paired(HubCredential)
    case rePairRequired(HubCredential)
    /// The last request met a certificate other than the pinned one, so nothing was sent. The pairing is kept: the
    /// next request that reaches the paired hub's own certificate ends this.
    case certificateChanged(HubCredential)
}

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
    /// Set when the last request met another certificate, cleared by the next one that met the pinned one.
    var certificateChanged: Bool
    let bearer: String

    init(hubURL: URL, tlsPin: String, deviceID: UUID, bearer: String, expiresAt: Date,
         atMaxLifetime: Bool = false, rePairRequired: Bool = false, certificateChanged: Bool = false) {
        self.hubURL = hubURL
        self.tlsPin = tlsPin
        self.deviceID = deviceID
        self.bearer = bearer
        self.expiresAt = expiresAt
        self.atMaxLifetime = atMaxLifetime
        self.rePairRequired = rePairRequired
        self.certificateChanged = certificateChanged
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
        /// Missing in a record an earlier build wrote.
        let certificateChanged: Bool?
    }

    func keychainData() throws -> Data {
        let millis = Int64((expiresAt.timeIntervalSince1970 * 1000).rounded())
        return try JSONEncoder().encode(Payload(
            hubURL: hubURL, tlsPin: tlsPin, deviceID: deviceID, bearer: bearer, expiresAtMilliseconds: millis,
            atMaxLifetime: atMaxLifetime, rePairRequired: rePairRequired, certificateChanged: certificateChanged))
    }

    init(keychainData: Data) throws {
        let payload = try JSONDecoder().decode(Payload.self, from: keychainData)
        guard HubWire.isPin(payload.tlsPin), payload.hubURL.scheme == "https" else {
            throw HubCredentialStoreError.invalidRecord
        }
        self.init(hubURL: payload.hubURL, tlsPin: payload.tlsPin, deviceID: payload.deviceID, bearer: payload.bearer,
                  expiresAt: Date(timeIntervalSince1970: Double(payload.expiresAtMilliseconds) / 1000),
                  atMaxLifetime: payload.atMaxLifetime, rePairRequired: payload.rePairRequired,
                  certificateChanged: payload.certificateChanged ?? false)
    }
}

enum HubCredentialStoreError: Error, Equatable, Sendable {
    case invalidRecord
}

/// The one active hub credential in a `SecureItemStore` (the Keychain in the app).
///
/// Every write in the process goes through one lock, so `update(ifStill:_:)` compares and writes
/// without another write (a new pairing, "Pair again", a rotation, a 401) landing in between.
struct HubCredentialStore: Sendable {
    static let account = "device.v1"
    private static let recoveryAccount = "history.recovery.v1"
    let secureStore: any SecureItemStore
    private static let writes = NSLock()

    func load() throws -> HubDeviceCredential? {
        guard let data = try secureStore.load(account: Self.account) else { return nil }
        return try HubDeviceCredential(keychainData: data)
    }

    func save(_ credential: HubDeviceCredential) throws {
        try Self.writes.withLock { try write(credential) }
    }

    func delete() throws {
        try Self.writes.withLock { try write(nil) }
    }

    /// A full app reset also clears the recovery boundaries retained across ordinary unpairing.
    func erase() throws {
        try Self.writes.withLock {
            var failure: (any Error)?
            for account in [Self.account, Self.recoveryAccount] {
                do { try secureStore.delete(account: account) } catch { failure = error }
            }
            if let failure { throw failure }
        }
    }

    /// Replaces the record with `change(current)` (nil removes it), but only while the stored record
    /// is still the pairing `expected` was read from: the same hub URL, pin, device and bearer. Returns
    /// false, writing nothing, when the pairing was removed or replaced meanwhile.
    @discardableResult
    func update(ifStill expected: HubDeviceCredential,
                _ change: (HubDeviceCredential) -> HubDeviceCredential?) throws -> Bool {
        try Self.writes.withLock {
            guard let current = try load(), current.isSamePairing(as: expected) else { return false }
            try write(change(current))
            return true
        }
    }

    /// Keep verified boundaries independent of disk caches and of rotating or clearing the bearer.
    func recordHistoryStatus(
        _ status: HubHistoryStatus, ifStill expected: HubDeviceCredential, observedAt: Date = Date()
    ) throws -> HubInputAcceptance? {
        try Self.writes.withLock {
            guard let current = try load(), current.isSamePairing(as: expected), !current.rePairRequired else {
                throw HubError.unauthorized
            }
            var record = try recoveryRecord()
            let held = HubError.rejected(status: 409, code: "history_recovery_changed", message: "history recovery changed")
            guard case let .managed(position) = status else {
                if record.managedPins.contains(current.tlsPin) { throw held }
                return nil
            }
            if let saved = record.positions[position.identity] {
                guard position.generation >= saved.generation, position.revision >= saved.revision,
                      position.generation == saved.generation || position.revision > saved.revision else { throw held }
            }
            var inputBoundaries = record.inputBoundaries ?? [:]
            let previous = inputBoundaries[position.identity]
            let inputBoundary = if let previous, previous.generation == position.generation {
                previous
            } else {
                InputBoundary(generation: position.generation, firstObservedAt: observedAt)
            }
            let pinChanged = record.pinIdentities?[current.tlsPin] != position.identity
            let changed = pinChanged || record.managedPins.insert(current.tlsPin).inserted
                || record.positions[position.identity] != position || previous != inputBoundary
            if changed {
                record.managedPins.insert(current.tlsPin)
                var pinIdentities = record.pinIdentities ?? [:]
                pinIdentities[current.tlsPin] = position.identity
                record.pinIdentities = pinIdentities
                record.positions[position.identity] = position
                inputBoundaries[position.identity] = inputBoundary
                record.inputBoundaries = inputBoundaries
                try secureStore.save(JSONEncoder().encode(record), account: Self.recoveryAccount)
            }
            return HubInputAcceptance(position: position, recordedAtOrAfter: inputBoundary.firstObservedAt)
        }
    }

    func markHistoryHeld(ifStill expected: HubDeviceCredential) throws {
        try Self.writes.withLock {
            guard let current = try load(), current.isSamePairing(as: expected) else { throw HubError.unauthorized }
            var record = try recoveryRecord()
            if record.managedPins.insert(current.tlsPin).inserted {
                try secureStore.save(JSONEncoder().encode(record), account: Self.recoveryAccount)
            }
        }
    }

    func managedHistoryKnown() -> Bool {
        do {
            return try Self.writes.withLock {
                let record = try recoveryRecord()
                guard let current = try load() else { return !record.managedPins.isEmpty }
                return record.managedPins.contains(current.tlsPin)
            }
        } catch {
            return true
        }
    }

    func savedDeletionPosition(for expected: HubDeviceCredential) -> HubRecoveryPosition? {
        try? Self.writes.withLock {
            guard let current = try load(), current.isSamePairing(as: expected) else { return nil }
            let record = try recoveryRecord()
            let legacyIdentity = record.managedPins == [current.tlsPin] && record.positions.count == 1
                ? record.positions.keys.first : nil
            guard let identity = record.pinIdentities?[current.tlsPin] ?? legacyIdentity else { return nil }
            return record.positions[identity]
        }
    }

    func provisionalInputAcceptance(for expected: HubDeviceCredential) -> HubInputAcceptance? {
        try? Self.writes.withLock {
            guard let current = try load(), current.isSamePairing(as: expected) else { return nil }
            let record = try recoveryRecord()
            let legacyIdentity = record.managedPins == [current.tlsPin] && record.positions.count == 1
                ? record.positions.keys.first : nil
            guard let identity = record.pinIdentities?[current.tlsPin] ?? legacyIdentity,
                  let position = record.positions[identity], let boundary = record.inputBoundaries?[identity],
                  boundary.generation == position.generation else { return nil }
            return HubInputAcceptance(position: position, recordedAtOrAfter: boundary.firstObservedAt)
        }
    }

    private func recoveryRecord() throws -> RecoveryRecord {
        try secureStore.load(account: Self.recoveryAccount)
            .map { try JSONDecoder().decode(RecoveryRecord.self, from: $0) } ?? RecoveryRecord()
    }

    private struct RecoveryRecord: Codable {
        var positions: [String: HubRecoveryPosition] = [:]
        var managedPins: Set<String> = []
        var inputBoundaries: [String: InputBoundary]?
        var pinIdentities: [String: String]?
    }

    private struct InputBoundary: Codable, Equatable {
        let generation: UInt64
        let firstObservedAt: Date
    }

    private func write(_ credential: HubDeviceCredential?) throws {
        if let credential {
            try secureStore.save(credential.keychainData(), account: Self.account)
        } else {
            try secureStore.delete(account: Self.account)
        }
    }
}

extension HubDeviceCredential {
    /// The same pairing: hub address (host and port), pin, device and bearer. Expiry, the re-pair flag and the
    /// certificate flag may differ.
    func isSamePairing(as other: HubDeviceCredential) -> Bool {
        hubURL == other.hubURL && tlsPin == other.tlsPin && deviceID == other.deviceID && bearer == other.bearer
    }
}
