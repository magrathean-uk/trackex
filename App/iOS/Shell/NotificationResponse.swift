import Foundation
import TrackexCore
import TrackexHubClient
import TrackexTracking

/// Answers notification taps. The system's completion is called within `limit`, while the tap itself waits for the
/// model however long the store takes to open. Of several taps that wait, only the newest acts.
///
/// A waiting tap is held in memory only: it is lost if the process ends before the store opens.
@MainActor
final class NotificationResponses {
    nonisolated static let limit: Duration = .seconds(10)
    nonisolated static let shared = NotificationResponses()

    private var newest = 0

    nonisolated init() {}

    /// The system's tap, from whichever thread it comes on. `completion` runs on the main actor.
    nonisolated func tapped(reason: String?, completion: @escaping @MainActor @Sendable () -> Void) {
        // The limit starts now: a store that does not open must not hold the system's completion.
        let bounded = BoundedCompletion(limit: Self.limit, handler: { Task { @MainActor in completion() } })
        Task { @MainActor in
            await respond(
                bounded, ready: { await ShellLauncher.shared.modelForTap() },
                act: { model in
                    model.services.log.record(DiagnosticsEvent(kind: .alert, fields: [
                        "watchdog": .string("notification_tapped"), "reason": .string(reason ?? "unknown")
                    ]))
                    await model.handleNotificationTap(reason: reason)
                })
        }
    }

    /// Calls `completion` after `act`, or without it once `ready` answers nil; its own limit may have called it before.
    /// `act` runs at most once.
    func respond<Model>(
        _ completion: BoundedCompletion, ready: @MainActor () async -> Model?, act: @MainActor (Model) async -> Void
    ) async {
        defer { completion.call() }
        newest += 1
        let tap = newest
        guard let model = await ready(), tap == newest else { return }
        await act(model)
    }
}

extension ShellLauncher {
    /// The model for a tap, once there is one; nil when a reset is under way or has replaced it, as the alert was
    /// about the data being erased.
    func modelForTap() async -> AppModel? {
        let found = await ready()
        return reset == nil && found === model ? found : nil
    }
}
