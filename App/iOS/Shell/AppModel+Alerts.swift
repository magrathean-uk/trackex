import Foundation
import TrackexCore
import TrackexHubClient

extension AppModel {
    /// Every read of the pairing: the alerts about it follow, and the setup statistic that waited for it goes.
    func pairingRead(_ connection: HubConnectionState) {
        guard !resetting else { return }
        hubAlerts.notePairing(connection)
        ShellLauncher.shared.recordSetupIfDue()
    }

    /// An activation: an alert the system did not accept before is tried again.
    func reconcileAlerts() {
        guard !resetting else { return }
        hubAlerts.reconcile()
    }

    func recordSetup() {
        TrackexTelemetry.recordSetup(
            hubPaired: router.isPaired, demo: services.demo.isOn, history: environment.history)
    }

    /// The outbox changed. Its own record of an unreachable hub outlives the pairing, so it counts only while paired.
    func noteUploads(unreachableSince: Date?) {
        guard !resetting else { return }
        hubAlerts.noteUploads(outboxStatus, unreachableSince: router.isPaired ? unreachableSince : nil)
    }

    /// The day a pairing that can no longer renew itself ends, while that is near; nil in sample data.
    var pairingEndsSoon: Date? {
        services.demo.isOn ? nil : PairingEnd.near(router.pairing)
    }
}
