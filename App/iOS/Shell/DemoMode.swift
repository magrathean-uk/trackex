import Foundation
import Observation
import os
import TrackexCore
import TrackexHistory
import TrackexWatchSync

/// Sample data (item 12G, docs/design/DESIGN.md "First run"): a persisted flag that makes the map, Days and a
/// Day read a fictional history (`DemoHistory`). It exists only on a fresh phone: `enter()` is refused unless
/// the phone is unpaired, the engine is not running and the store never recorded anything (`isFresh`). While it
/// is on the engine never starts (its zone gate stays shut), the outbox sends nothing, Health and GPX imports
/// and GPX export are off, and every store, zone and deletion write the features could make is refused.
/// Leaving clears the flag and hands over to onboarding page 4 (`returnToHubSetup`); the sample lived in memory
/// only, so nothing is left behind. A relaunch with the flag saved shows the sample again under the same rules.
///
/// The Watch is gated too (#159): sample data never starts while the watch's last context says it is armed, since
/// an armed watch can record a real outing that would commit once sample data ends. The owner stops tracking on
/// the watch first; its earlier history is untouched.
///
/// The onboarding's "Try with Sample Data" (page 1, and the App Review path) runs
/// `if await model.services.demo.enter() { model.finishOnboarding() }`; a false result means this phone already
/// holds data or a pairing, or the watch is armed (`refusal` says which), and onboarding carries on. Settings'
/// "Connect your own hub" calls `leave()`.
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
    @ObservationIgnored private let watchMayRecord: @MainActor () -> Bool
    @ObservationIgnored private let changed: @MainActor () -> Void
    @ObservationIgnored private let resolveRoutes: @MainActor () -> Void
    @ObservationIgnored private var entering = false
    /// Why the last `enter()` was refused; nil after an entry.
    private(set) var refusal: Refusal?

    enum Refusal: Equatable {
        /// Paired, recording or holding history.
        case notFresh
        /// The watch's last context says it is armed.
        case watchArmed
    }

    /// `isFresh` answers whether this phone may show the sample (`AppServices.sampleEntryAllowed`); `changed`
    /// tells every mounted history reader to read again (`HistoryChanges`); `watchMayRecord` whether the watch's
    /// last context says it is armed (`watchArmed(_:)`); `resolveRoutes` starts routing the sample's trips with
    /// Apple Maps (`routing(_:)`), at launch with the flag on and on every entry.
    init(
        defaults: UserDefaults, sampleData: SampleDataSwitch = SampleDataSwitch(),
        isFresh: @escaping @MainActor () async -> Bool,
        watchMayRecord: @escaping @MainActor () -> Bool = { false },
        changed: @escaping @MainActor () -> Void = { HistoryChanges.post() },
        resolveRoutes: @escaping @MainActor () -> Void = {},
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) {
        self.defaults = defaults
        self.sampleData = sampleData
        self.isFresh = isFresh
        self.watchMayRecord = watchMayRecord
        self.changed = changed
        self.resolveRoutes = resolveRoutes
        isOn = defaults.bool(forKey: Self.key) || UITestArguments.value(of: Self.uiTestArgument, in: arguments) == "on"
        sampleData.set(isOn)
        if isOn { resolveRoutes() }
    }

    /// "Try with Sample Data": true once sample data is on. Refused (false) when the phone is paired, records
    /// or holds anything. Nothing is stopped: on a fresh phone nothing runs.
    @discardableResult
    func enter() async -> Bool {
        guard !isOn else { return true }
        guard !entering else { return false }
        entering = true
        defer { entering = false }
        let fresh = await isFresh()
        // Read again after the await: a second tap may not enter twice.
        guard !isOn else { return true }
        guard fresh else {
            refusal = .notFresh
            return false
        }
        // Checked after the await, with no suspension before the flag is set, so a context saying the watch was
        // armed while the store was read still refuses.
        guard !watchMayRecord() else {
            refusal = .watchArmed
            return false
        }
        refusal = nil
        defaults.set(true, forKey: Self.key)
        sampleData.set(true)
        isOn = true
        changed()
        resolveRoutes()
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

    /// The shell's sample data, gated on the watch's last context as well (`watchArmed()`).
    static func shell(
        defaults: UserDefaults, sampleData: SampleDataSwitch, routes: DemoRouteBook = AppServices.demoRoutes,
        isFresh: @escaping @MainActor () async -> Bool
    ) -> DemoMode {
        DemoMode(defaults: defaults, sampleData: sampleData, isFresh: isFresh, watchMayRecord: watchArmed(),
                 resolveRoutes: routing(routes))
    }

    /// The shell's `resolveRoutes`: routes the sample's trips with Apple Maps in the background (at most 8 s) and,
    /// when a line changed, tells every reader to read the sample again. A trip it cannot route keeps its baked
    /// line, so a phone without network still shows the full sample.
    static func routing(
        _ routes: DemoRouteBook, resolver: some DemoRouteResolving = MapKitDemoRouteResolver(),
        changed: @escaping @MainActor () -> Void = { HistoryChanges.post() }
    ) -> @MainActor () -> Void {
        {
            Task {
                let swapped = await routes.resolve(with: resolver)
                // Names only: which trips the screenshots and App Review see along Apple Maps routes.
                let names = routes.resolvedNames.joined(separator: ",")
                sampleLog.notice("sample routes: \(swapped) swapped; from Apple Maps: \(names, privacy: .public)")
                if swapped > 0 { changed() }
            }
        }
    }

    /// The shell's `watchMayRecord`: the last context the watch sent says it is armed.
    static func watchArmed(_ store: ReceivedWatchContextStore = ReceivedWatchContextStore()) -> @MainActor () -> Bool {
        { store.load()?.state.mayRecord == true }
    }

    /// Whether sample data is on in this process, for screens without the model at hand.
    static var isOnNow: Bool { ShellLauncher.shared.model?.services.demo.isOn == true }
}

private let sampleLog = Logger(subsystem: "com.magrathean.trackex", category: "sample")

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
    static let detail = "Fictional routes. Recording and uploads are off."
    static let connect = "Connect your own hub"
    /// Under Connect: the way out of the sample, and that it removes nothing.
    static let connectExplanation = "Starts setup with your own hub. The sample data goes away; nothing of yours is erased."
}
