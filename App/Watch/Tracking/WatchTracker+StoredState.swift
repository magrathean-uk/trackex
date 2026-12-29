import Foundation
import TrackexDiagnostics
import TrackexWatchSync

/// A state file that could not be read at launch, and a tracking stretch the last process could not end.
extension WatchTracker {
    /// Reads a state file that could not be read at launch (before the first unlock); once read, it replaces
    /// the fresh state, the launch steps run again and what waited for it is applied.
    func retryStateLoad() {
        guard stateLoadPending, !erasing, eraseCheckpoint?.isPending != true else { return }
        switch stateFile.load() {
        case .unreadable:
            return
        case let .loaded(stored):
            stateLoadPending = false
            snapshot = stored
            record(.session, ["event": .string("state_loaded_after_retry")])
            resume(reason: "state_loaded")
        case .missing, .setAside:
            stateLoadPending = false
            save()
        }
        applyDeferred(deferred.take())
    }

    /// Whether `control` has to wait because the stored state still cannot be read; it is then kept for it.
    func waitsForState(_ control: DeferredTrackerInput.Control) -> Bool {
        retryStateLoad()
        guard stateLoadPending else { return false }
        deferred.add(control)
        return true
    }

    /// The zones and the heartbeat of the newest context first, so an arming records under the current zones.
    private func applyDeferred(_ input: DeferredTrackerInput) {
        if let context = input.context { receivedContext(context.body, atLaunch: context.atLaunch) }
        for control in input.controls {
            switch control {
            case .press: onePress()
            case .stop: stopPressed()
            case let .reArmNotice(episodeID): reArmNoticeTapped(episodeID)
            case let .complication(url): WatchStatusModel.shared.pressFromComplication(url)
            }
        }
    }

    /// Stop is saved before the queued end of the stretch runs. When the process ended between the two, the filter
    /// still holds the stretch's last point and owes no break: end the stretch now, before another can start.
    func finishInterruptedStretch() {
        guard snapshot.hasUnfinishedStretch else { return }
        record(.session, ["event": .string("stretch_finished_at_launch")])
        enqueue { tracker in
            await tracker.finishStretch()
            await tracker.flush(reason: "interrupted_stop")
        }
    }
}
