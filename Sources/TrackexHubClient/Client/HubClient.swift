import Foundation
import TrackexCore

/// `HubAPI` over HTTPS pinned to the invitation's certificate fingerprint (interfaces 2, 4, 5 and 6).
///
/// The bearer lives only in the `SecureItemStore` (the Keychain in the app). Every request opens a fresh
/// pinned connection; a certificate other than the pinned one is `HubError.pinMismatch` before any byte of
/// the request, the code or the bearer is sent.
public actor HubClient: HubAPI {
    private let store: HubCredentialStore
    private let requestTimeout: TimeInterval
    /// The last record read or written, shown in the pairing state when the store cannot be read at
    /// the moment. Never used to send a request or to write the store.
    private var lastKnown: HubDeviceCredential??
    /// Proof obtained by this process for the active pairing. Sending requires this proof.
    private var inputAdmission: (credential: HubDeviceCredential, acceptance: HubInputAcceptance?)?
    /// Session events for pairing changes: fixed words and status codes only, never the bearer, code, pin,
    /// hub address or any coordinate.
    private let diagnostics: (any DiagnosticsLog)?
    /// Bumped by every `pair(_:deviceName:)` call. A reply is stored only while its call is still the latest,
    /// so a slow reply to an older pairing never replaces a newer one. UInt64, never Int (arm64_32 watch).
    private var pairingGeneration: UInt64 = 0
    /// A pairing the hub granted whose Keychain write failed, under the invitation code it spent. The code is
    /// single use, so pairing again with the same invitation retries the write instead of redeeming it again.
    /// Memory only: after a relaunch the hub answers "already used" and the owner creates a new invitation.
    private var unsaved: (code: String, credential: HubDeviceCredential)?

    public init(secureStore: any SecureItemStore = KeychainStore(), requestTimeout: TimeInterval = 30,
                diagnostics: (any DiagnosticsLog)? = nil) {
        self.store = HubCredentialStore(secureStore: secureStore)
        self.requestTimeout = requestTimeout
        self.diagnostics = diagnostics
    }

    func record(_ event: String, _ fields: [String: DiagnosticsValue] = [:]) {
        var fields = fields
        fields["event"] = .string(event)
        diagnostics?.record(DiagnosticsEvent(kind: .session, fields: fields))
    }

    // MARK: Pairing state

    /// Read from the store every time: the background uploader writes the same record (it flags a
    /// re-pair after a 401), so a copy kept here would go stale.
    private func credential() throws -> HubDeviceCredential? {
        let loaded = try store.load()
        lastKnown = .some(loaded)
        return loaded
    }

    /// For display only: the stored record, or the last one known when the store cannot be read.
    private func displayedCredential() throws -> HubDeviceCredential? {
        do {
            return try credential()
        } catch {
            if let lastKnown { return lastKnown }
            throw error
        }
    }

    private func persist(_ credential: HubDeviceCredential?) throws {
        if let credential { try store.save(credential) } else { try store.delete() }
        lastKnown = .some(credential)
    }

    func recordHistoryStatus(_ status: HubHistoryStatus, ifStill credential: HubDeviceCredential) throws {
        let acceptance = try store.recordHistoryStatus(status, ifStill: credential)
        inputAdmission = (credential, acceptance)
    }

    /// A provisional persisted boundary for live input; sending still requires proof in this process.
    public func inputAcceptance() async -> HubInputAcceptance? {
        guard let current = try? credential() else { return nil }
        return verifiedInputAcceptance(for: current) ?? store.provisionalInputAcceptance(for: current)
    }
    func savedDeletionPosition() -> HubRecoveryPosition? {
        guard let current = try? credential() else { return nil }
        return store.savedDeletionPosition(for: current)
    }

    private func verifiedInputAcceptance(for current: HubDeviceCredential) -> HubInputAcceptance? {
        guard let inputAdmission, current.isSamePairing(as: inputAdmission.credential) else { return nil }
        return inputAdmission.acceptance
    }

    func invalidateInputPosition(ifStill credential: HubDeviceCredential) {
        if let inputAdmission, credential.isSamePairing(as: inputAdmission.credential) { self.inputAdmission = nil }
    }

    public func inputUploadsUseManagedRecovery() async throws -> Bool {
        if store.managedHistoryKnown() { return true }
        if let current = try credential(), !current.rePairRequired,
           let inputAdmission, current.isSamePairing(as: inputAdmission.credential) { return inputAdmission.acceptance != nil }
        return try await historyStatus() != .legacy
    }

    /// Writes `change(current)` only while the store still holds the pairing a request started with
    /// (see `HubCredentialStore.update(ifStill:_:)`); false when it was removed or replaced meanwhile.
    private func persist(ifStill expected: HubDeviceCredential,
                         _ change: (HubDeviceCredential) -> HubDeviceCredential?) throws -> Bool {
        let written = try store.update(ifStill: expected, change)
        _ = try? credential()
        return written
    }

    public func connectionState() -> HubConnectionState {
        guard let stored = try? displayedCredential() else { return .unpaired }
        return stored.rePairRequired ? .rePairRequired(stored.publicCredential) : .paired(stored.publicCredential)
    }

    /// `.unpaired` also while a re-pair is required, so the app offers pairing again.
    public func pairingState() -> PairingState {
        if case let .paired(credential) = connectionState() { return .paired(credential) }
        return .unpaired
    }

    /// Removes the pairing from this device only, without contacting the hub (for "Pair again" when the
    /// hub has changed or cannot be reached). The hub keeps the device until it is revoked there or
    /// its bearer expires. Succeeds when there is no pairing.
    /// `source` names the caller for the diagnostics line (for example `settings` or `re_pair_required`).
    public func forgetPairing(source: String = "unspecified") throws {
        try persist(nil)
        record("pairing_forgotten", ["source": .string(source)])
    }

    // MARK: Interface 6

    /// Redeems `invitation` and stores the pairing. When another `pair` call started while this one waited for
    /// the hub, this reply is dropped before the Keychain write and `HubPairingSuperseded` is thrown. When the hub
    /// granted the pairing but the Keychain write failed, this throws `HubPairingNotSaved` and keeps the grant, so
    /// a retry with the same invitation stores it without contacting the hub; any previous pairing stays.
    public func pair(_ invitation: HubInvitation, deviceName: String) async throws -> HubCredential {
        pairingGeneration &+= 1
        let generation = pairingGeneration
        do {
            let credential: HubDeviceCredential
            if let held = unsaved, held.code == invitation.code {
                credential = held.credential
            } else {
                let body = try JSONSerialization.data(withJSONObject: ["code": invitation.code, "device_name": deviceName],
                                                      options: [.sortedKeys])
                let request = HubRequest(method: "POST", path: "/v1/pair", body: body, recoveryAware: true)
                let response = try await send(request, to: invitation.hubURL, pin: invitation.tlsPin, bearer: nil)
                guard (200..<300).contains(response.status) else { throw failure(response, bearerRoute: false) }
                let reply = try decode { try HubWire.pairReply(response.body) }
                credential = HubDeviceCredential(
                    hubURL: invitation.hubURL, tlsPin: invitation.tlsPin, deviceID: reply.deviceID, bearer: reply.token,
                    expiresAt: reply.expiresAt, atMaxLifetime: reply.atMaxLifetime)
            }
            // Checked and written with no suspension in between, so no newer call can slip in.
            guard generation == pairingGeneration else { throw HubPairingSuperseded() }
            return try storePairing(credential, code: invitation.code)
        } catch {
            record("pair_failed", Self.pairFailureFields(error))
            throw error
        }
    }

    /// "Retry save" after `HubPairingNotSaved`: stores the held grant without the invitation, so its expiry no
    /// longer matters and nothing is redeemed again. `HubError.notPaired` when no grant is held.
    public func retryUnsavedPairing() throws -> HubCredential {
        guard let held = unsaved else { throw HubError.notPaired }
        // A pair call still waiting for its hub must not replace the pairing stored here.
        pairingGeneration &+= 1
        do {
            return try storePairing(held.credential, code: held.code)
        } catch {
            record("pair_failed", Self.pairFailureFields(error))
            throw error
        }
    }

    /// Writes a granted pairing; on a failed write it is held under its invitation code (`HubPairingNotSaved`). The
    /// pairing it replaces is read in the same synchronous stretch, so it is exactly the one this write overwrites.
    private func storePairing(_ credential: HubDeviceCredential, code: String) throws -> HubCredential {
        let replaced = try? store.load()
        do {
            try persist(credential)
        } catch {
            unsaved = (code, credential)
            throw HubPairingNotSaved()
        }
        unsaved = nil
        record("paired")
        if let replaced, Self.revokesOnReplace(replaced, with: credential) {
            Task { await self.revokeReplaced(replaced) }
        }
        return credential.publicCredential
    }

    /// Replaces the bearer and stores the new expiry, or with `reason: max_lifetime` the same bearer
    /// with `atMaxLifetime` set. Any failure (offline, 5xx, a malformed reply) leaves the stored
    /// pairing as it was; a 401 marks it as needing a re-pair. The replaced bearer stays valid on the
    /// hub for a day, and a retry with it inside that day returns the same successor. When the pairing
    /// was removed or replaced while the request ran, the reply is dropped and this throws
    /// `HubError.notPaired`, so an old rotation never brings back an old pairing.
    public func rotate() async throws -> HubCredential {
        let (stored, response) = try await authorised(HubRequest(method: "POST", path: "/v1/device/rotate", recoveryAware: true))
        let reply = try decode { try HubWire.pairReply(response.body) }
        let rotated = HubDeviceCredential(
            hubURL: stored.hubURL, tlsPin: stored.tlsPin, deviceID: reply.deviceID, bearer: reply.token,
            expiresAt: reply.expiresAt, atMaxLifetime: reply.atMaxLifetime)
        guard try persist(ifStill: stored, { _ in rotated }) else { throw HubError.notPaired }
        if rotated.deviceID == stored.deviceID, let inputAdmission, stored.isSamePairing(as: inputAdmission.credential) {
            self.inputAdmission = (rotated, inputAdmission.acceptance)
        }
        return rotated.publicCredential
    }

    public func revoke() async throws {
        guard let stored = try credential() else { return }
        if !stored.rePairRequired {
            let response = try await send(HubRequest(method: "POST", path: "/v1/device/revoke", recoveryAware: true),
                                          to: stored.hubURL, pin: stored.tlsPin, bearer: stored)
            // 401 means the hub already treats this bearer as revoked.
            guard (200..<300).contains(response.status) || response.status == 401 else {
                throw failure(response, bearerRoute: true)
            }
        }
        // A pairing made while the request ran is not the one revoked, so it stays.
        _ = try persist(ifStill: stored) { _ in nil }
    }

    // MARK: Interface 2

    /// Uploads `points`, each under `identity.deviceID(for:)` (`Contract.uploadDeviceID`).
    public func ingest(_ points: [Point], identity: UploadIdentity) async throws {
        try await ingest(points, identity: identity, watchPrivacyGaps: [])
    }

    public func ingest(_ points: [Point], identity: UploadIdentity, watchPrivacyGaps: [WatchPrivacyGap]) async throws {
        let body: Data
        do {
            body = try OverlandCodec.encodeUpload(points, identity: identity, watchPrivacyGaps: watchPrivacyGaps)
        } catch OverlandCodecError.tooManyFeatures(let count) {
            throw HubError.rejected(status: 400, code: "too_many_features", message: "\(count) features")
        } catch {
            throw HubError.rejected(status: 400, code: "invalid_body", message: "\(error)")
        }
        let path = watchPrivacyGaps.isEmpty ? "/v1/ingest/overland" : "/v1/ingest/watch-gaps"
        let response: HubTransportResponse
        do {
            response = try await authorised(HubRequest(method: "POST", path: path, body: body)).1
        } catch HubError.rejected(status: 404, code: "not_found", message: _) where !watchPrivacyGaps.isEmpty {
            // A Hub without gap support must leave this upload queued with its original boundary.
            throw HubError.server(status: 503, code: "watch_privacy_gap_unavailable")
        }
        if let managed = response.managedMutation {
            guard managed.result == "ok", managed.received == points.count else { throw HubError.malformedReply }
            return
        }
        try decode { try HubWire.ingestOK(response.body) }
    }

    // MARK: Interface 4

    public func days(from start: LocalDay, to end: LocalDay, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<DaysPage> {
        let query = [("from", start.description), ("to", end.description)] + Self.cursorItem(cursor)
        return try await history(HubRequest(method: "GET", path: "/v1/days", query: query), ifNoneMatch, HubWire.daysPage)
    }

    public func day(_ date: LocalDay, cursor: String?, ifNoneMatch: String?) async throws -> HubResult<DayDetailPage> {
        let request = HubRequest(method: "GET", path: "/v1/days/\(date)", query: Self.cursorItem(cursor))
        return try await history(request, ifNoneMatch, HubWire.dayDetailPage)
    }

    public func tracks(period: TrackPeriod, level: Int, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<TracksPage> {
        let values = period.query
        let query = [("period", values.period)] + (values.at.map { [("at", $0)] } ?? []) + [("level", String(level))]
            + Self.cursorItem(cursor)
        let request = HubRequest(method: "GET", path: "/v1/tracks", query: query)
        return try await history(request, ifNoneMatch, HubWire.tracksPage) { page, response in page.partial = response.noStore }
    }

}

extension HubClient {
    // MARK: Plumbing
    func markHistoryHeld(ifStill credential: HubDeviceCredential) throws {
        invalidateInputPosition(ifStill: credential)
        try store.markHistoryHeld(ifStill: credential)
    }

    public func managedHistoryKnown() async -> Bool { store.managedHistoryKnown() }

    private static func cursorItem(_ cursor: String?) -> [(String, String)] {
        cursor.map { [("cursor", $0)] } ?? []
    }

    private func history<Value: Sendable>(
        _ request: HubRequest, _ ifNoneMatch: String?, _ decoder: (Data) throws -> Value,
        marking: (inout Value, HubTransportResponse) -> Void = { _, _ in }
    ) async throws -> HubResult<Value> {
        var request = request
        request.ifNoneMatch = ifNoneMatch
        let (_, response) = try await authorised(request, accepting: ifNoneMatch == nil ? [] : [304])
        if response.status == 304 { return .notModified }
        var value = try decode { try decoder(response.body) }
        marking(&value, response)
        return .fresh(value, etag: response.etag)
    }

    /// Sends a bearer request and returns only a 2xx reply (or a status in `accepting`). A 401 marks the
    /// pairing as needing a re-pair; after that no bearer request is sent.
    /// Internal, not private: the route tile endpoints (`HubClient+Tiles.swift`) send through it too.
    func authorised(_ request: HubRequest, accepting: Set<Int> = []) async throws
        -> (HubDeviceCredential, HubTransportResponse) {
        let request = try await recoveryRequest(request)
        guard let stored = try credential() else { throw HubError.notPaired }
        guard !stored.rePairRequired else { throw HubError.unauthorized }
        if request.isPointIngest, let expected = request.historyPosition {
            guard let verified = verifiedInputAcceptance(for: stored)?.position, verified.identity == expected.identity,
                  verified.generation == expected.generation, verified.revision >= expected.revision else {
                throw HubError.rejected(status: 409, code: "history_recovery_changed", message: "history recovery changed")
            }
        }
        var response = try await send(request, to: stored.hubURL, pin: stored.tlsPin, bearer: stored)
        if response.status == 401, try markRePairRequired(bearerOf: stored) {
            record("re_pair_required", ["endpoint": .string(request.diagnosticEndpointName), "status": .int(401)])
        }
        guard (200..<300).contains(response.status) || accepting.contains(response.status) else {
            throw recordRecoveryFailure(response, from: stored)
        }
        if request.historyPosition != nil, (200..<300).contains(response.status) || response.status == 304 {
            guard let current = try credential(), !current.rePairRequired, current.isSamePairing(as: stored) else {
                throw HubError.rejected(status: 409, code: "history_recovery_changed", message: "history recovery changed")
            }
            response.managedMutation = try response.verifyRecovery(of: request)
            if request.isHistoryRead, let served = try response.recoveryPosition() { HubRecoveryRead.served?.record(served) }
        }
        return (stored, response)
    }

    /// True when the flag was written: the pairing that was refused, still stored and not flagged yet.
    private func markRePairRequired(bearerOf used: HubDeviceCredential) throws -> Bool {
        // Only the pairing that was refused: one that replaced it meanwhile stays valid.
        try persist(ifStill: used) { current in
            var current = current
            current.rePairRequired = true
            return current
        }
    }

    func send(_ request: HubRequest, to hubURL: URL, pin: String, bearer: HubDeviceCredential?) async throws
        -> HubTransportResponse {
        guard var urlRequest = request.urlRequest(base: hubURL) else { throw HubError.pinMismatch }
        if let bearer { urlRequest = bearer.authorising(urlRequest) }
        return try await HubTransport(tlsPin: pin, requestTimeout: requestTimeout)
            .send(urlRequest, maxBodyBytes: request.maxBodyBytes)
    }

    func decode<Value>(_ body: () throws -> Value) throws -> Value {
        do { return try body() } catch { throw HubError.malformedReply }
    }

}

extension HubClient {
    /// Points the pairing at a new hub address (for example a changed WireGuard address or port). The pin and
    /// the bearer stay: a hub at the new address must present the same certificate.
    public func updateHubURL(_ url: URL) throws -> HubCredential {
        guard url.scheme == "https", url.host() != nil else { throw HubError.pinMismatch }
        guard let stored = try credential() else { throw HubError.notPaired }
        var moved = stored
        let written = try persist(ifStill: stored) { current in
            var current = current
            current.hubURL = url
            moved = current
            return current
        }
        guard written else { throw HubError.notPaired }
        return moved.publicCredential
    }

    static func pairFailureFields(_ error: any Error) -> [String: DiagnosticsValue] {
        switch error {
        case let HubError.rejected(status, _, _): ["http_status": .int(status)]
        case let HubError.server(status, _): ["http_status": .int(status)]
        case HubError.pinMismatch: ["error_kind": .string("pin_mismatch")]
        case HubError.malformedReply: ["error_kind": .string("malformed_reply")]
        case is HubPairingSuperseded: ["error_kind": .string("superseded")]
        case is HubPairingNotSaved: ["error_kind": .string("not_saved")]
        case HubError.unauthorized: ["http_status": .int(401)]
        default: ["error_kind": .string("transport")]
        }
    }
}

/// A pairing reply that arrived after a newer pairing was started on this device; it was not stored.
public struct HubPairingSuperseded: Error, Equatable, Sendable {
    public init() {}
}

/// The hub granted a pairing but this device could not store it. The invitation is spent on the hub; pairing
/// again with the same invitation in this app session stores the held grant without redeeming it.
public struct HubPairingNotSaved: Error, Equatable, Sendable {
    public init() {}
}
