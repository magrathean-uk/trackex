import Foundation
import Observation
import TrackexCore
import TrackexDiagnostics
import TrackexHubClient

/// Decides the root: onboarding until its last page (Loading, or "Set Up Later") was finished, then always the
/// main stack; the page reached is saved meanwhile (`savedOnboarding`). A pairing lost after that does not
/// send G back to onboarding: `pairingLoss` says why, for a card or sheet over the cached map.
@MainActor @Observable
final class ShellRouter {
    nonisolated static let finishedKey = "shell.onboardingFinished"
    nonisolated static let resetRecordingHoldKey = "shell.holdRecordingAfterReset"

    nonisolated static func recordingHeld(_ defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: resetRecordingHoldKey) && !defaults.bool(forKey: finishedKey)
    }

    var recordingHeld: Bool { Self.recordingHeld(defaults) }
    /// Set once the app has opened on the Map tab after first run. Build 13 finished first run without it, so an
    /// upgrade from it opens on Map once, whatever tab build 13 last showed.
    static let mapLandingKey = "shell.mapLandingDone"
    /// Set once this phone was told about the crash reports and usage counts, by `ReportsNotice` or by first run.
    static let reportsNoticeKey = "shell.reportsNoticeSettled"

    @ObservationIgnored private let readConnection: @Sendable () async -> HubConnectionState
    @ObservationIgnored nonisolated(unsafe) let defaults: UserDefaults
    private(set) var connection: HubConnectionState?
    private(set) var onboardingFinished: Bool
    /// True for a phone that finished first run before the app could tell it about the reports and counts.
    private(set) var reportsNoticeDue: Bool
    @ObservationIgnored private let log: (any DiagnosticsLog)?
    /// Told every finished read of the pairing, a changed one or not.
    @ObservationIgnored var onConnection: (@MainActor (HubConnectionState) -> Void)?

    /// `connection` reads the pairing with its re-pair and certificate flags (`HubClient.connectionState`), which
    /// every bearer request keeps up to date; without it the router knows only paired or unpaired from `hub`.
    init(hub: any HubAPI, defaults: UserDefaults, connection: (@Sendable () async -> HubConnectionState)? = nil,
         log: (any DiagnosticsLog)? = nil) {
        self.log = log
        if let connection {
            readConnection = connection
        } else {
            readConnection = {
                switch await hub.pairingState() {
                case .unpaired: return .unpaired
                case let .paired(credential): return .paired(credential)
                }
            }
        }
        self.defaults = defaults
        let finished = defaults.bool(forKey: Self.finishedKey)
        onboardingFinished = finished
        reportsNoticeDue = finished && !defaults.bool(forKey: Self.reportsNoticeKey)
        if onboardingFinished, !defaults.bool(forKey: Self.mapLandingKey) { landOnMap() }
    }

    /// The Map tab next time the tabs show, and the mark that this was done.
    private func landOnMap() {
        defaults.set(AppTab.map.rawValue, forKey: AppTab.storageKey)
        defaults.set(true, forKey: Self.mapLandingKey)
    }

    func settleReportsNotice() {
        defaults.set(true, forKey: Self.reportsNoticeKey)
        reportsNoticeDue = false
    }

    var route: ShellRoute {
        guard connection != nil else { return .loading }
        return onboardingFinished ? .main : .onboarding
    }

    /// `.unpaired` also while a re-pair is required, as `HubClient.pairingState` reports it.
    var pairing: PairingState? {
        switch connection {
        case nil: nil
        case let .paired(credential)?, let .certificateChanged(credential)?: .paired(credential)
        case .unpaired?, .rePairRequired?: .unpaired
        }
    }

    var isPaired: Bool {
        if case .paired? = pairing { return true }
        return false
    }

    /// Nil while the pairing works (or before the first refresh).
    var pairingLoss: PairingLoss? {
        switch connection {
        case nil: nil
        case .unpaired?: .notPaired
        case .rePairRequired?: .expiredOrRevoked
        case .certificateChanged?: .certificateChanged
        case .paired?: nil
        }
    }

    func refresh() async {
        let previous = connection
        let next = await readConnection()
        connection = next
        defer { onConnection?(next) }
        guard Self.stateName(previous) != Self.stateName(next) else { return }
        log?.record(DiagnosticsEvent(kind: .session, fields: [
            "event": .string("pairing_state"), "state": .string(Self.stateName(next)),
            "previous": .string(Self.stateName(previous))
        ]))
    }

    /// Short fixed words only: no credential field reaches the log.
    private static func stateName(_ connection: HubConnectionState?) -> String {
        switch connection {
        case nil: "unknown"
        case .unpaired?: "unpaired"
        case .paired?: "paired"
        case .rePairRequired?: "re_pair_required"
        case .certificateChanged?: "certificate_changed"
        }
    }

    func finishOnboarding() {
        defaults.set(true, forKey: Self.finishedKey)
        defaults.removeObject(forKey: Self.resetRecordingHoldKey)
        clearSavedOnboarding()
        settleReportsNotice()
        landOnMap()
        onboardingFinished = true
    }

    /// Onboarding again from `page` (leaving sample data: Hub setup). The page is saved first, so the flow
    /// resumes there, reconciled with the live facts as on any relaunch (Privacy, when Tracking was never passed).
    func reopenOnboarding(at page: OnboardingPageID) {
        saveOnboarding(OnboardingFlowState.Saved(
            page: page, hubDeferred: false, trackingPassed: defaults.bool(forKey: Self.onboardingTrackingPassedKey)))
        defaults.set(false, forKey: Self.finishedKey)
        onboardingFinished = false
    }
}
