import Foundation
import TrackexCore
import TrackexHubClient
import UIKit

/// Pairing with the hub, pairing again and unpairing from Settings.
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

    /// "Unpair": asks the hub to revoke this phone's token, then removes the pairing from this phone whatever the
    /// hub answered. Nil when both worked, else the message to show.
    func unpair() async -> String? {
        changingPairing = true
        defer { changingPairing = false }
        await rotation?.value
        let hub = services.hub
        return await Self.unpair(revoke: { try await hub.revoke() }, forget: { await self.forgetPairing() })
    }

    /// Revokes, for at most `limit`, then forgets in any case. The limit does not wait for `revoke` to stop: a late
    /// reply finds the pairing gone and changes nothing.
    static func unpair(
        within limit: Duration = .seconds(5), revoke: @escaping @Sendable () async throws -> Void,
        forget: @MainActor () async -> String?
    ) async -> String? {
        let (answers, answer) = AsyncStream.makeStream(of: Bool.self)
        let attempt = Task {
            do {
                try await revoke()
                answer.yield(true)
            } catch {
                answer.yield(false)
            }
        }
        let timer = Task {
            try? await Task.sleep(for: limit)
            answer.yield(false)
        }
        var revoked = false
        for await answered in answers {
            revoked = answered
            break
        }
        attempt.cancel()
        timer.cancel()
        if let failure = await forget() { return failure }
        return revoked ? nil : hubNotTold
    }

    static let hubNotTold = "This iPhone is unpaired, but the hub did not confirm it, so the old pairing may still work "
        + "there. On the hub computer, find this iPhone with trackex-hub devices and remove it with trackex-hub revoke."

    /// Removes the pairing from this phone only, without contacting the hub. The app stays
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
