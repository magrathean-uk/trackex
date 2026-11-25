import Foundation
import Observation
import TrackexCore
import TrackexHistory

/// Sample data (item 12G, docs/design/DESIGN.md "First run"): a persisted flag that makes the map, Days and a
/// Day read a fictional history (`DemoHistory`). It exists only on a fresh phone: `enter()` is refused unless
/// the phone is unpaired, the engine is not running and the store never recorded anything (`isFresh`). While it
/// is on the engine never starts (its zone gate stays shut), the outbox sends nothing, Health and GPX imports
/// and GPX export are off, and every store, zone and deletion write the features could make is refused.
/// Leaving clears the flag and hands over to onboarding page 4 (`returnToHubSetup`); the sample lived in memory
/// only, so nothing is left behind. A relaunch with the flag saved shows the sample again under the same rules.
///
/// The onboarding's "Try with sample data" (page 1, and the App Review path) runs
/// `if await model.services.demo.enter() { model.finishOnboarding() }`; a false result means this phone already
/// holds data or a pairing, and onboarding carries on. Settings' "Connect your own hub" calls `leave()`.
@MainActor @Observable
final class DemoMode {
    static let key = "shell.sampleData"
    /// `-trackexUITestSampleData on` starts this launch in sample data without saving the flag (Debug builds
    /// only), so a failed demo UI test leaves nothing behind for the next launch.
    static let uiTestArgument = "-trackexUITestSampleData"

    private(set) var isOn: Bool
    @ObservationIgnored let sampleData: SampleDataSwitch
    /// Set once by the shell: show onboarding page 4, "Hub setup". Called after the flag is cleared.
    @ObservationIgnored var returnToHubSetup: (@MainActor () -> Void)?
    @ObservationIgnored nonisolated(unsafe) private let defaults: UserDefaults
    @ObservationIgnored private let isFresh: @MainActor () async -> Bool
    @ObservationIgnored private let changed: @MainActor () -> Void
    @ObservationIgnored private var entering = false

    /// `isFresh` answers whether this phone may show the sample (`AppServices.sampleEntryAllowed`); `changed`
    /// tells every mounted history reader to read again (`HistoryChanges`).
    init(
        defaults: UserDefaults, sampleData: SampleDataSwitch = SampleDataSwitch(),
        isFresh: @escaping @MainActor () async -> Bool,
        changed: @escaping @MainActor () -> Void = { HistoryChanges.post() },
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) {
        self.defaults = defaults
        self.sampleData = sampleData
        self.isFresh = isFresh
        self.changed = changed
        isOn = defaults.bool(forKey: Self.key) || UITestArguments.value(of: Self.uiTestArgument, in: arguments) == "on"
        sampleData.set(isOn)
    }

    /// "Try with sample data": true once sample data is on. Refused (false) when the phone is paired, records
    /// or holds anything. Nothing is stopped: on a fresh phone nothing runs.
    @discardableResult
    func enter() async -> Bool {
        guard !isOn else { return true }
        guard !entering else { return false }
        entering = true
        defer { entering = false }
        let fresh = await isFresh()
        // Read again after the await: a second tap may not enter twice.
        guard fresh, !isOn else { return isOn }
        defaults.set(true, forKey: Self.key)
        sampleData.set(true)
        isOn = true
        changed()
        return true
    }

    /// "Connect your own hub": the sample goes, the owner's empty history comes back, then onboarding page 4.
    /// Returns false when no shell hand-over is set, so the caller shows Hub itself.
    @discardableResult
    func leave() -> Bool {
        if isOn {
            defaults.removeObject(forKey: Self.key)
            sampleData.set(false)
            isOn = false
            changed()
        }
        guard let returnToHubSetup else { return false }
        returnToHubSetup()
        return true
    }

    /// Whether sample data is on in this process, for screens without the model at hand.
    static var isOnNow: Bool { ShellLauncher.shared.model?.services.demo.isOn == true }
}

/// The zones the history screens (map, Days) draw and clip with: none while sample data is on, so a real zone
/// never clips the sample (`SampleSwitchedZones.forReaders`).
enum SampleReaderZones {
    static func of(_ environment: AppEnvironment) -> any ZoneStoring {
        (environment.zones as? SampleSwitchedZones)?.forReaders ?? environment.zones
    }
}

/// The words of sample mode (docs/design/mockups/tabs.js, "sample" states).
enum DemoText {
    static let chip = "Sample data"
    static let title = "Sample data"
    static let detail = "Explore fictional routes. Recording and uploads are off."
    static let connect = "Connect your own hub"
}
