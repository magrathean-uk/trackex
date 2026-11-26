import Foundation
import TrackexCore

/// v1.1 route tiles: the tile and summary endpoints over the pinned connection with the device bearer.
extension HubClient: HubTileFetching {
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
}
