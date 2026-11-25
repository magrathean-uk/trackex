import Foundation
import TrackexCore

/// The pairing as the app's settings show it. `rePairRequired` means the hub answered 401 on a bearer route
/// (the bearer is revoked or expired): every bearer call fails with `HubError.unauthorized` until G pairs again.
public enum HubConnectionState: Sendable, Hashable {
    case unpaired
    case paired(HubCredential)
    case rePairRequired(HubCredential)
}

/// `HubAPI` over HTTPS pinned to the invitation's certificate fingerprint (interfaces 2, 4, 5 and 6).
///
/// The bearer lives only in the `SecureItemStore` (the Keychain in the app). Every request opens a fresh
/// pinned connection; a certificate other than the pinned one is `HubError.pinMismatch` before any byte of
/// the request, the code or the bearer is sent.
public actor HubClient: HubAPI, HubTileFetching {
    private let store: HubCredentialStore
    private let requestTimeout: TimeInterval
    /// The last record read or written, shown in the pairing state when the store cannot be read at
    /// the moment. Never used to send a request or to write the store.
    private var lastKnown: HubDeviceCredential??
    /// Session events for pairing changes: fixed words and status codes only, never the bearer, code, pin,
    /// hub address or any coordinate.
    private let diagnostics: (any DiagnosticsLog)?
    /// Bumped by every `pair(_:deviceName:)` call. A reply is stored only while its call is still the latest,
    /// so a slow reply to an older pairing never replaces a newer one. UInt64, never Int (arm64_32 watch).
    private var pairingGeneration: UInt64 = 0

    public init(secureStore: any SecureItemStore = KeychainStore(), requestTimeout: TimeInterval = 30,
                diagnostics: (any DiagnosticsLog)? = nil) {
        self.store = HubCredentialStore(secureStore: secureStore)
        self.requestTimeout = requestTimeout
        self.diagnostics = diagnostics
    }

    private func record(_ event: String, _ fields: [String: DiagnosticsValue] = [:]) {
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

    // MARK: Interface 6

    /// Redeems `invitation` and stores the pairing. When another `pair` call started while this one waited for
    /// the hub, this reply is dropped before the Keychain write and `HubPairingSuperseded` is thrown.
    public func pair(_ invitation: HubInvitation, deviceName: String) async throws -> HubCredential {
        pairingGeneration &+= 1
        let generation = pairingGeneration
        let body = try JSONSerialization.data(withJSONObject: ["code": invitation.code, "device_name": deviceName],
                                              options: [.sortedKeys])
        let request = HubRequest(method: "POST", path: "/v1/pair", body: body)
        do {
            let response = try await send(request, to: invitation.hubURL, pin: invitation.tlsPin, bearer: nil)
            guard (200..<300).contains(response.status) else { throw failure(response, bearerRoute: false) }
            let reply = try decode { try HubWire.pairReply(response.body) }
            let credential = HubDeviceCredential(
                hubURL: invitation.hubURL, tlsPin: invitation.tlsPin, deviceID: reply.deviceID, bearer: reply.token,
                expiresAt: reply.expiresAt, atMaxLifetime: reply.atMaxLifetime)
            // Checked and written with no suspension in between, so no newer call can slip in.
            guard generation == pairingGeneration else { throw HubPairingSuperseded() }
            try persist(credential)
            record("paired")
            return credential.publicCredential
        } catch {
            record("pair_failed", Self.pairFailureFields(error))
            throw error
        }
    }

    private static func pairFailureFields(_ error: any Error) -> [String: DiagnosticsValue] {
        switch error {
        case let HubError.rejected(status, _, _): ["http_status": .int(status)]
        case let HubError.server(status, _): ["http_status": .int(status)]
        case HubError.pinMismatch: ["error_kind": .string("pin_mismatch")]
        case HubError.malformedReply: ["error_kind": .string("malformed_reply")]
        case is HubPairingSuperseded: ["error_kind": .string("superseded")]
        case HubError.unauthorized: ["http_status": .int(401)]
        default: ["error_kind": .string("transport")]
        }
    }

    /// Replaces the bearer and stores the new expiry, or with `reason: max_lifetime` the same bearer
    /// with `atMaxLifetime` set. Any failure (offline, 5xx, a malformed reply) leaves the stored
    /// pairing as it was; a 401 marks it as needing a re-pair. The replaced bearer stays valid on the
    /// hub for a day, and a retry with it inside that day returns the same successor. When the pairing
    /// was removed or replaced while the request ran, the reply is dropped and this throws
    /// `HubError.notPaired`, so an old rotation never brings back an old pairing.
    public func rotate() async throws -> HubCredential {
        let (stored, response) = try await authorised(HubRequest(method: "POST", path: "/v1/device/rotate"))
        let reply = try decode { try HubWire.pairReply(response.body) }
        let rotated = HubDeviceCredential(
            hubURL: stored.hubURL, tlsPin: stored.tlsPin, deviceID: reply.deviceID, bearer: reply.token,
            expiresAt: reply.expiresAt, atMaxLifetime: reply.atMaxLifetime)
        guard try persist(ifStill: stored, { _ in rotated }) else { throw HubError.notPaired }
        return rotated.publicCredential
    }

    public func revoke() async throws {
        guard let stored = try credential() else { return }
        if !stored.rePairRequired {
            let response = try await send(HubRequest(method: "POST", path: "/v1/device/revoke"),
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
        let body: Data
        do {
            body = try OverlandCodec.encodeUpload(points, identity: identity)
        } catch OverlandCodecError.tooManyFeatures(let count) {
            throw HubError.rejected(status: 400, code: "too_many_features", message: "\(count) features")
        } catch {
            throw HubError.rejected(status: 400, code: "invalid_body", message: "\(error)")
        }
        let (_, response) = try await authorised(HubRequest(method: "POST", path: "/v1/ingest/overland", body: body))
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
        return try await history(HubRequest(method: "GET", path: "/v1/tracks", query: query), ifNoneMatch, HubWire.tracksPage)
    }

    // MARK: v1.1 route tiles

    /// `GET /v1/tiles/{z}/{x}/{y}?v=2` with the device bearer over the pinned connection; a 304 for a
    /// matching `ifNoneMatch`. The payload is binary (`RouteTilePayload`, v2, or v1 from an older hub),
    /// returned undecoded. A partial tile (the hub still warming a day: no `ETag`, `Cache-Control:
    /// no-store`) comes back with a nil tag, so it is never kept as final.
    public func tile(_ key: RouteTileKey, ifNoneMatch: String?) async throws -> HubResult<Data> {
        var request = HubRequest(
            method: "GET", path: "/v1/tiles/\(key.z)/\(key.x)/\(key.y)",
            query: [("v", String(RouteTilePayload.detailVersion))])
        request.ifNoneMatch = ifNoneMatch
        // A tile body is at most a few megabytes; a longer one is refused as it arrives, not buffered.
        request.maxBodyBytes = RouteTilePayload.maxPayloadBytes
        let (_, response) = try await authorised(request, accepting: ifNoneMatch == nil ? [] : [304])
        if response.status == 304 { return .notModified }
        return .fresh(response.body, etag: response.noStore ? nil : response.etag)
    }

    /// `GET /v1/tiles/summary` with the device bearer over the pinned connection; a 304 for a matching
    /// `ifNoneMatch`. The JSON body is returned undecoded (`RouteTileSummary.decode`), so it can be saved as sent.
    public func tileSummary(ifNoneMatch: String?) async throws -> HubResult<Data> {
        var request = HubRequest(method: "GET", path: "/v1/tiles/summary")
        request.ifNoneMatch = ifNoneMatch
        request.maxBodyBytes = RouteTileSummary.maxBytes
        let (_, response) = try await authorised(request, accepting: ifNoneMatch == nil ? [] : [304])
        if response.status == 304 { return .notModified }
        return .fresh(response.body, etag: response.etag)
    }

    // MARK: Interface 5

    public func deleteDay(_ date: LocalDay) async throws -> Int {
        let (_, response) = try await authorised(HubRequest(method: "DELETE", path: "/v1/days/\(date)"))
        return try decode { try HubWire.deleted(response.body) }
    }

    public func deleteArea(_ circle: ZoneCircle) async throws -> Int {
        let body = try JSONSerialization.data(
            withJSONObject: ["lat": circle.centre.latitude, "lon": circle.centre.longitude, "radius_m": circle.radiusMetres],
            options: [.sortedKeys])
        let (_, response) = try await authorised(HubRequest(method: "POST", path: "/v1/points/delete-area", body: body))
        return try decode { try HubWire.deleted(response.body) }
    }

    public func deleteKeys(source: PointSource, run: String, timestamps: [Date]) async throws -> DeleteKeysReply {
        guard source.isImport, OverlandCodec.isImportRunToken(run),
              (1...Contract.maxOverlandFeatures).contains(timestamps.count) else {
            throw HubError.rejected(status: 400, code: "invalid_body", message: "not an import undo")
        }
        let body = try JSONSerialization.data(
            withJSONObject: ["source": source.rawValue, "run": run, "timestamps": timestamps.map(\.utcTimestampText)],
            options: [.sortedKeys])
        let (_, response) = try await authorised(HubRequest(method: "POST", path: "/v1/points/delete-keys", body: body))
        return try decode { try HubWire.deleteKeysReply(response.body) }
    }

    // MARK: Plumbing

    private static func cursorItem(_ cursor: String?) -> [(String, String)] {
        cursor.map { [("cursor", $0)] } ?? []
    }

    private func history<Value: Sendable>(_ request: HubRequest, _ ifNoneMatch: String?,
                                          _ decoder: (Data) throws -> Value) async throws -> HubResult<Value> {
        var request = request
        request.ifNoneMatch = ifNoneMatch
        let (_, response) = try await authorised(request, accepting: ifNoneMatch == nil ? [] : [304])
        if response.status == 304 { return .notModified }
        let value = try decode { try decoder(response.body) }
        return .fresh(value, etag: response.etag)
    }

    /// Sends a bearer request and returns only a 2xx reply (or a status in `accepting`). A 401 marks the
    /// pairing as needing a re-pair; after that no bearer request is sent.
    private func authorised(_ request: HubRequest, accepting: Set<Int> = []) async throws
        -> (HubDeviceCredential, HubTransportResponse) {
        guard let stored = try credential() else { throw HubError.notPaired }
        guard !stored.rePairRequired else { throw HubError.unauthorized }
        let response = try await send(request, to: stored.hubURL, pin: stored.tlsPin, bearer: stored)
        if response.status == 401, try markRePairRequired(bearerOf: stored) {
            record("re_pair_required", ["endpoint": .string(Self.endpointName(request)), "status": .int(401)])
        }
        guard (200..<300).contains(response.status) || accepting.contains(response.status) else {
            throw failure(response, bearerRoute: true)
        }
        return (stored, response)
    }

    /// A fixed name for the route, never the path (it carries a date) or the query.
    private static func endpointName(_ request: HubRequest) -> String {
        switch request.path {
        case "/v1/days": "days"
        case "/v1/tracks": "tracks"
        case "/v1/device/rotate": "rotate"
        case "/v1/ingest/overland": "ingest"
        case "/v1/points/delete-area": "delete_area"
        case "/v1/points/delete-keys": "delete_keys"
        case let path where path.hasPrefix("/v1/tiles/"): "tiles"
        case let path where path.hasPrefix("/v1/days/"): request.method == "DELETE" ? "delete_day" : "day"
        default: "other"
        }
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

    private func send(_ request: HubRequest, to hubURL: URL, pin: String, bearer: HubDeviceCredential?) async throws
        -> HubTransportResponse {
        guard var urlRequest = request.urlRequest(base: hubURL) else { throw HubError.pinMismatch }
        if let bearer { urlRequest = bearer.authorising(urlRequest) }
        return try await HubTransport(tlsPin: pin, requestTimeout: requestTimeout)
            .send(urlRequest, maxBodyBytes: request.maxBodyBytes)
    }

    private func decode<Value>(_ body: () throws -> Value) throws -> Value {
        do { return try body() } catch { throw HubError.malformedReply }
    }

    private func failure(_ response: HubTransportResponse, bearerRoute: Bool) -> HubError {
        let envelope = try? HubWire.errorEnvelope(response.body)
        switch response.status {
        case 401 where bearerRoute:
            return .unauthorized
        case 400..<500:
            return .rejected(status: response.status, code: envelope?.code ?? "unknown", message: envelope?.message ?? "")
        default:
            return .server(status: response.status, code: envelope?.code)
        }
    }
}

/// A pairing reply that arrived after a newer pairing was started on this device; it was not stored.
public struct HubPairingSuperseded: Error, Equatable, Sendable {
    public init() {}
}

/// One hub request relative to the hub URL.
struct HubRequest: Sendable {
    var method: String
    var path: String
    var query: [(String, String)] = []
    var body: Data?
    var ifNoneMatch: String?
    /// The longest body accepted, or nil for any (`HubTransport.send`).
    var maxBodyBytes: Int?

    /// Query values are percent-encoded down to the unreserved characters, so an opaque cursor survives intact.
    static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    func urlRequest(base: URL) -> URLRequest? {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        let prefix = components.percentEncodedPath.hasSuffix("/") ? String(components.percentEncodedPath.dropLast())
            : components.percentEncodedPath
        components.percentEncodedPath = prefix + path
        components.percentEncodedQuery = query.isEmpty ? nil : query.map { name, value in
            "\(name)=\(value.addingPercentEncoding(withAllowedCharacters: Self.unreserved) ?? "")"
        }.joined(separator: "&")
        components.fragment = nil
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let ifNoneMatch { request.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match") }
        return request
    }
}

extension OverlandCodec {
    /// The interface 2 body of an upload: each point under `identity.deviceID(for:)`, so imports go out as `import`
    /// (DEC-054) and watch points under their watch install (DEC-059).
    static func encodeUpload(_ points: [Point], identity: UploadIdentity) throws -> Data {
        try encode(points.map { OverlandRecord(deviceID: identity.deviceID(for: $0), point: $0) })
    }

    /// `encodeUpload` from the phone install `install`, with no recorded watch installs.
    static func encodeUpload(_ points: [Point], install: String) throws -> Data {
        try encodeUpload(points, identity: UploadIdentity(install: install))
    }
}
