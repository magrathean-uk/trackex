import Foundation
import TrackexCore

/// The pairing a server-trust challenge matched: hub host and port, certificate pin and the bearer
/// the request carried.
struct PinnedPairing: Equatable {
    let host: String
    let port: Int
    let pin: String
    let authorization: String

    init?(_ credential: HubDeviceCredential) {
        guard let host = credential.hubURL.host()?.lowercased(),
              let authorization = credential.authorising(URLRequest(url: credential.hubURL))
                .value(forHTTPHeaderField: "Authorization") else { return nil }
        self.host = host
        port = credential.hubURL.port ?? 443
        pin = credential.tlsPin
        self.authorization = authorization
    }

    /// True when `request` went to this host and port with this bearer.
    func matches(_ request: URLRequest?) -> Bool {
        guard let url = request?.url, url.host()?.lowercased() == host, (url.port ?? 443) == port else { return false }
        return request?.value(forHTTPHeaderField: "Authorization") == authorization
    }
}
