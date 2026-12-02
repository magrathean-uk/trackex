import Foundation
import TrackexCore

/// Revoking the pairing a new one replaced (`pair(_:deviceName:)`).
extension HubClient {
    /// A pairing replaced on the same hub (same certificate or same address) is revoked there, so the hub
    /// does not keep honouring a bearer this phone no longer holds ("Back to pairing", or a Keychain item
    /// that outlived a reinstall). One already refused (re-pair required) or the same device is left alone.
    static func revokesOnReplace(_ replaced: HubDeviceCredential, with new: HubDeviceCredential) -> Bool {
        guard !replaced.rePairRequired, replaced.deviceID != new.deviceID, replaced.bearer != new.bearer else {
            return false
        }
        let sameAddress = replaced.hubURL.host()?.lowercased() == new.hubURL.host()?.lowercased()
            && replaced.hubURL.port == new.hubURL.port
        return replaced.tlsPin == new.tlsPin || sameAddress
    }

    /// `POST /v1/device/revoke` with the replaced bearer, to the address and pin it was paired with. Runs
    /// after the new pairing is stored and changes nothing on this phone; a failure is only logged (the
    /// owner can still remove the device with `trackex-hub revoke`).
    func revokeReplaced(_ replaced: HubDeviceCredential) async {
        do {
            let response = try await send(HubRequest(method: "POST", path: "/v1/device/revoke", recoveryAware: true),
                                          to: replaced.hubURL, pin: replaced.tlsPin, bearer: replaced)
            // 401: the hub already treats that bearer as revoked.
            guard (200..<300).contains(response.status) || response.status == 401 else {
                throw failure(response, bearerRoute: true)
            }
            record("replaced_pairing_revoked")
        } catch {
            record("replaced_pairing_revoke_failed", Self.pairFailureFields(error))
        }
    }
}
