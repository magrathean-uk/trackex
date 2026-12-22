import Foundation
import TrackexCore
import TrackexHubClient
import UIKit

/// Pairing with the hub and pairing again from Settings.
extension AppModel {
    /// Redeems the invitation; nil on success, else the message to show. Waits for a bearer refresh in
    /// flight, so its reply cannot replace the new pairing.
    func pair(_ invitation: HubInvitation) async -> String? {
        await pairFailure(invitation).map(Self.message(for:))
    }

    /// `pair(_:)` with the error itself (nil on success), for a page that words some failures on its own.
    func pairFailure(_ invitation: HubInvitation) async -> (any Error)? {
        changingPairing = true
        defer { changingPairing = false }
        await rotation?.value
        do {
            _ = try await services.hub.pair(invitation, deviceName: UIDevice.current.name)
        } catch {
            return error
        }
        await didPair()
        return nil
    }

    /// "Retry save" after `HubPairingNotSaved`: stores the pairing the hub already granted, whatever the
    /// invitation's expiry, since the grant no longer needs it. Nil on success, else the error.
    func retryPairingSave() async -> (any Error)? {
        changingPairing = true
        defer { changingPairing = false }
        await rotation?.value
        do {
            _ = try await services.hub.retryUnsavedPairing()
        } catch {
            return error
        }
        await didPair()
        return nil
    }

    /// "Pair again": removes the pairing from this phone only, without contacting the hub. The app stays
    /// on the map with `router.pairingLoss == .notPaired`. Nil on success, else the message to show.
    func forgetPairing() async -> String? {
        changingPairing = true
        defer { changingPairing = false }
        await rotation?.value
        do {
            let source: String = if case .rePairRequired? = router.connection { "re_pair_required" } else { "settings" }
            try await services.hub.forgetPairing(source: source)
        } catch {
            return "The pairing could not be removed from this iPhone. Try again."
        }
        BearerRotation(defaults: .standard).forget()
        router.clearCertificateChanged()
        await router.refresh()
        return nil
    }

    static func message(for error: any Error) -> String {
        PairingMessage.text(for: error)
    }
}
