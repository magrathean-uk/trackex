import Foundation
import Observation
import TrackexCore
import TrackexHistory

/// Sample data (item 12G, docs/design/DESIGN.md "First run"): a persisted flag that makes the map, Days and a
/// Day read a fictional history (`DemoHistory`) and refuses every write. Tracking, uploads, imports, deletions
/// and zone changes are off while it is on, and leaving restores the owner's own history with nothing left
/// behind, because nothing was ever written: the sample lives in memory only.
///
/// The onboarding's "Try with sample data" (page 1) calls `model.services.demo.enter()` and then shows the
/// map (`model.finishOnboarding()`). Settings' "Connect your own hub" calls `leave()`, which hands over to
/// `returnToHubSetup` for onboarding page 4; until the shell sets it, Settings opens Hub instead.
@MainActor @Observable
final class DemoMode {
    static let key = "shell.sampleData"
    /// `-trackexUITestSampleData on` starts this launch in sample data without saving the flag (Debug builds
    /// only), so a failed demo UI test leaves nothing behind for the next launch.
    static let uiTestArgument = "-trackexUITestSampleData"

    private(set) var isOn: Bool
    @ObservationIgnored let sampleData: SampleDataSwitch
    /// Set once by the shell (B6.0): show onboarding page 4, "Hub setup". Called after the flag is cleared.
    @ObservationIgnored var returnToHubSetup: (@MainActor () -> Void)?
    @ObservationIgnored nonisolated(unsafe) private let defaults: UserDefaults
    @ObservationIgnored private let stopTracking: @MainActor () -> Void
    @ObservationIgnored private let resumeTracking: @MainActor () -> Void
    @ObservationIgnored private let changed: @MainActor () -> Void

    /// `stopTracking` and `resumeTracking` drive the engine; `changed` tells every mounted history reader
    /// to read again (`HistoryChanges`).
    init(
        defaults: UserDefaults, sampleData: SampleDataSwitch = SampleDataSwitch(),
        stopTracking: @escaping @MainActor () -> Void = {}, resumeTracking: @escaping @MainActor () -> Void = {},
        changed: @escaping @MainActor () -> Void = { HistoryChanges.post() },
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) {
        self.defaults = defaults
        self.sampleData = sampleData
        self.stopTracking = stopTracking
        self.resumeTracking = resumeTracking
        self.changed = changed
        isOn = defaults.bool(forKey: Self.key) || UITestArguments.value(of: Self.uiTestArgument, in: arguments) == "on"
        sampleData.set(isOn)
    }

    /// "Try with sample data": the flag first, so no write slips in, then tracking stops and the readers
    /// read the sample.
    func enter() {
        guard !isOn else { return }
        defaults.set(true, forKey: Self.key)
        sampleData.set(true)
        isOn = true
        stopTracking()
        changed()
    }

    /// "Connect your own hub": back to the owner's own (empty or real) history, then onboarding page 4.
    /// Returns false when no shell hand-over is set, so the caller shows Hub itself.
    @discardableResult
    func leave() -> Bool {
        guard isOn else { return returnToHubSetup != nil }
        defaults.removeObject(forKey: Self.key)
        sampleData.set(false)
        isOn = false
        resumeTracking()
        changed()
        guard let returnToHubSetup else { return false }
        returnToHubSetup()
        return true
    }
}

/// The words of sample mode (docs/design/mockups/tabs.js, "sample" states).
enum DemoText {
    static let chip = "Sample data"
    static let title = "Sample data"
    static let detail = "Explore fictional routes. Recording and uploads are off."
    static let connect = "Connect your own hub"
}
