import Foundation
import TrackexCore

/// One hub request relative to the hub URL.
struct HubRequest: Sendable {
    var method: String
    var path: String
    var query: [(String, String)] = []
    var body: Data?
    var ifNoneMatch: String?
    var recoveryAware = false
    var historyPosition: HubRecoveryPosition?
    var operationID: String?
    /// The longest body accepted, or nil for any (`HubTransport.send`).
    var maxBodyBytes: Int?

    static let rotation = HubRequest(method: "POST", path: "/v1/device/rotate", recoveryAware: true)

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
        if recoveryAware || historyPosition != nil { request.setValue("1", forHTTPHeaderField: "Trackex-Recovery") }
        if let historyPosition {
            request.setValue(historyPosition.identity, forHTTPHeaderField: "Trackex-Recovery-Id")
            request.setValue(String(historyPosition.generation), forHTTPHeaderField: "Trackex-Restore-Generation")
            request.setValue(String(historyPosition.revision), forHTTPHeaderField: "Trackex-History-Revision")
        }
        if let operationID { request.setValue(operationID, forHTTPHeaderField: "Trackex-Operation-Id") }
        return request
    }

    /// Includes Days pages, day detail, both map reads and the proved deletion receipt route.
    var isHistoryRead: Bool {
        method == "GET" && (path == "/v1/days" || path == "/v1/tracks" || path.hasPrefix("/v1/days/")
            || path.hasPrefix("/v1/tiles/") || path.hasPrefix("/v1/history/deletions/")
            || path.hasPrefix("/v1/history/inputs/"))
    }

    /// Reuses a cursor or a cache validator, which the hub admits only at the exact revision it was issued at.
    var isContinuation: Bool {
        ifNoneMatch != nil || query.contains { $0.0 == "cursor" }
    }

    var isHistoryMutation: Bool {
        if method == "DELETE" { return path.hasPrefix("/v1/days/") }
        let deletions = ["/v1/points/delete-area", "/v1/points/delete-keys"]
        return isPointIngest || (method == "POST" && deletions.contains(path))
    }

    var isPointIngest: Bool {
        method == "POST" && (path == "/v1/ingest/overland" || path == "/v1/ingest/watch-gaps")
    }

    /// The fixed route name for diagnostics, without the path or the query.
    var diagnosticEndpointName: String {
        switch path {
        case "/v1/days": "days"
        case "/v1/tracks": "tracks"
        case "/v1/history/status": "history_status"
        case "/v1/device/rotate": "rotate"
        case "/v1/ingest/overland", "/v1/ingest/watch-gaps": "ingest"
        case "/v1/points/delete-area": "delete_area"
        case "/v1/points/delete-keys": "delete_keys"
        case let path where path.hasPrefix("/v1/tiles/"): "tiles"
        case let path where path.hasPrefix("/v1/days/"): method == "DELETE" ? "delete_day" : "day"
        default: "other"
        }
    }
}

extension OverlandCodec {
    /// The interface 2 body of an upload: each point under `identity.deviceID(for:)`, so imports go out as `import`
    /// (DEC-054) and watch points under their watch install (DEC-059).
    static func encodeUpload(_ points: [Point], identity: UploadIdentity, watchPrivacyGaps: [WatchPrivacyGap] = []) throws -> Data {
        let records = points.map { OverlandRecord(deviceID: identity.deviceID(for: $0), point: $0) }
        return try encode(records, watchPrivacyGaps: watchPrivacyGaps)
    }

    /// `encodeUpload` from the phone install `install`, with no recorded watch installs.
    static func encodeUpload(_ points: [Point], install: String) throws -> Data {
        try encodeUpload(points, identity: UploadIdentity(install: install))
    }
}
