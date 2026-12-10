import Foundation
import TrackexCore
import TrackexDiagnostics
import TrackexHubClient

extension AppModel {
    /// Refreshes the hub bearer while paired when `BearerRotation` says it is due, inside a background-time
    /// grant so a suspension does not cut the reply off, then the router. Never while unpaired or while the
    /// pairing is being changed. A refused bearer shows as `.expiredOrRevoked` and another certificate as
    /// `.certificateChanged`. The attempt is marked unconfirmed before the request is sent and the mark is
    /// cleared only by a definite answer, so a process that ends mid-call, or a call that got no usable
    /// reply, is retried soon. Called at launch, at activation, after a background-session wake and after a
    /// flush that changed something, so a process that stays alive retries too.
    func rotateBearerIfDue() async {
        guard !resetting, rotation == nil, !changingPairing, case let .paired(credential)? = router.pairing,
              BearerRotation(defaults: .standard).isDue(now: Date()) else { return }
        let task = Task { await rotateBearer(pin: credential.tlsPin) }
        rotation = task
        await task.value
        rotation = nil
    }

    private func rotateBearer(pin: String) async {
        guard !resetting else { return }
        let schedule = BearerRotation(defaults: .standard)
        schedule.noteAttempt(at: Date())
        schedule.noteUnconfirmed()
        let hub = services.hub
        let outcome: String
        do {
            try await BackgroundTimeGrant.run(named: "trackex.rotate") { _ = try await hub.rotate() }
            schedule.noteSuccess(at: Date())
            router.clearCertificateChanged()
            outcome = "rotated"
        } catch HubError.pinMismatch {
            schedule.noteDefiniteAnswer()
            router.noteCertificateChanged(pin: pin)
            outcome = "certificate_changed"
        } catch HubError.unauthorized {
            schedule.noteDefiniteAnswer()
            outcome = "refused"
        } catch HubError.notPaired {
            schedule.noteDefiniteAnswer()
            outcome = "not_paired"
        } catch HubError.rejected(_, _, _) {
            schedule.noteDefiniteAnswer()
            outcome = "rejected"
        } catch {
            outcome = "unconfirmed"
        }
        services.log.record(DiagnosticsEvent(kind: .session, fields: [
            "event": .string("pairing_refresh"), "outcome": .string(outcome)
        ]))
        await router.refresh()
    }
}
